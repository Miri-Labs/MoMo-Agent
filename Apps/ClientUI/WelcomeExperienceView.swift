import SwiftUI

// MARK: - Story Model

/// Four quiet, connected chapters of one real-life scenario:
/// Watch captures a coffee talk & plan change -> local transcription, Today & audio-cited Memory ->
/// back at desk, MoMo proactively prepares the follow-up for one-tap approval -> calm brand lockup.
private enum WelcomeChapter: Int, CaseIterable, Identifiable, Sendable {
    case capture = 0
    case memory = 1
    case proactive = 2
    case ready = 3

    var id: Int { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .capture: "抬手录下日常，听懂临场改口"
        case .memory: "本地转写，沉淀成待办与记忆"
        case .proactive: "回到工位，不用开口就已备好"
        case .ready: "让生活成为你的上下文"
        }
    }

    var subtitle: LocalizedStringKey {
        switch self {
        case .capture: "手表或耳机随手记录，记住最终拍板的细节。"
        case .memory: "在 Mac 本地转写，待办与记忆皆可回听原音。"
        case .proactive: "MoMo 提前备好邮件与日程，确认后一键推进。"
        case .ready: "手表记录，Mac 本地运行，行动由你确认。"
        }
    }

    var accessibilityName: String {
        switch self {
        case .capture: String(localized: "无感捕捉")
        case .memory: String(localized: "转写与记忆")
        case .proactive: String(localized: "主动推进")
        case .ready: String(localized: "开始使用")
        }
    }

    var loopDuration: Double {
        switch self {
        case .capture: 6.2
        case .memory: 6.0
        case .proactive: 6.8
        case .ready: 0
        }
    }

    /// Cleanest fully legible pose shown when Reduce Motion is enabled.
    var staticRestTime: Double {
        switch self {
        case .capture: 4.0
        case .memory: 3.6
        case .proactive: 4.9
        case .ready: 0
        }
    }

    var next: Self? { Self(rawValue: rawValue + 1) }
    var previous: Self? { Self(rawValue: rawValue - 1) }
}

// MARK: - Cinetic Motion Primitives

private enum WelcomeMotion {
    static func clamp01(_ x: Double) -> Double {
        min(1, max(0, x))
    }

    /// Exponential ease-out: crisp arrival with a long, calm settling tail.
    static func expoOut(_ u: Double) -> Double {
        let x = clamp01(u)
        guard x < 1 else { return 1 }
        let k = 6.8
        return (1 - exp(-k * x)) / (1 - exp(-k))
    }

    /// Exponential ease-in: clean accelerating exit.
    static func expoIn(_ u: Double) -> Double {
        let x = clamp01(u)
        guard x > 0 else { return 0 }
        let k = 5.4
        return (exp(k * x) - 1) / (exp(k) - 1)
    }

    static func inOutCubic(_ u: Double) -> Double {
        let x = clamp01(u)
        return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }

    /// Subtle tactile settle that reaches exact 1.0 with zero velocity at u = 1.
    static func popOut(_ u: Double, overshoot: Double = 0.62) -> Double {
        let v = clamp01(u) - 1
        return 1 + (overshoot + 1) * v * v * v + overshoot * v * v
    }

    static func at(_ t: Double, start: Double, dur: Double, curve: (Double) -> Double = expoOut) -> Double {
        guard dur > 0 else { return t >= start ? 1 : 0 }
        return curve(clamp01((t - start) / dur))
    }

    static func mix(_ p: Double, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
        a + (b - a) * CGFloat(p)
    }

    static func cubicBezier(_ u: Double, _ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint) -> CGPoint {
        let t = CGFloat(clamp01(u))
        let mt = 1 - t
        let a = mt * mt * mt
        let b = 3 * mt * mt * t
        let c = 3 * mt * t * t
        let d = t * t * t
        return CGPoint(
            x: a * p0.x + b * p1.x + c * p2.x + d * p3.x,
            y: a * p0.y + b * p1.y + c * p2.y + d * p3.y
        )
    }

    static func loopTime(since origin: Date, now: Date, duration: Double, reduceMotion: Bool, staticRest: Double) -> Double {
        if reduceMotion || duration <= 0 { return staticRest }
        let elapsed = max(0, now.timeIntervalSince(origin))
        return elapsed.truncatingRemainder(dividingBy: duration)
    }
}

// MARK: - Native Watch Scheme S ("满屏探头") Tokens

private enum WelcomeWatchSchemeS {
    static let toolbarPill = Color(.sRGB, red: 48.0 / 255, green: 44.0 / 255, blue: 38.0 / 255)
    static let toolbarInk = Color(.sRGB, red: 243.0 / 255, green: 238.0 / 255, blue: 229.0 / 255)
    static let charcoal = Color(.sRGB, red: 28.0 / 255, green: 25.0 / 255, blue: 22.0 / 255)
    static let frosted = Color(.sRGB, red: 145.0 / 255, green: 140.0 / 255, blue: 132.0 / 255)

    static let haloGradient = Gradient(colors: [Color.white.opacity(0.11), .clear])
    static let snowBodyGradient = Gradient(stops: [
        .init(color: .white, location: 0.0),
        .init(color: Color(.sRGB, red: 250 / 255, green: 248 / 255, blue: 243 / 255), location: 0.56),
        .init(color: Color(.sRGB, red: 235 / 255, green: 230 / 255, blue: 220 / 255), location: 0.86),
        .init(color: Color(.sRGB, red: 218 / 255, green: 212 / 255, blue: 200 / 255), location: 1.0),
    ])
    static let eyeGlossGradient = Gradient(stops: [
        .init(color: Color(.sRGB, red: 41 / 255, green: 38 / 255, blue: 35 / 255), location: 0.0),
        .init(color: Color(.sRGB, red: 20 / 255, green: 19 / 255, blue: 17 / 255), location: 0.45),
        .init(color: Color(.sRGB, red: 9 / 255, green: 8 / 255, blue: 7 / 255), location: 1.0),
    ])

    static let headWidth: CGFloat = 188.22
    static let leftEarPivot = CGPoint(x: -39, y: -67)
    static let rightEarPivot = CGPoint(x: 30, y: -61)
    static let eyeBaseY: CGFloat = -4.0
    static let eyeHalfSpacingX: CGFloat = 30.5

    static let baseSkirt: Path = {
        var path = Path(roundedRect: CGRect(x: -94, y: 6, width: 188, height: 160), cornerRadius: 32)
        path.addRoundedRect(in: CGRect(x: -112, y: 20, width: 224, height: 162), cornerSize: CGSize(width: 16, height: 16))
        return path
    }()
    static let leftEar = rotatedCapsule(center: CGPoint(x: -38.95, y: -66.91), size: CGSize(width: 53.94, height: 95.87), degrees: -7.0)
    static let rightEar = rotatedCapsule(center: CGPoint(x: 29.96, y: -60.93), size: CGSize(width: 53.94, height: 71.91), degrees: 8.0)
    static let head = superellipse(rx: 94.11, ry: 78.08, exponent: 3.36, samples: 64)

    static func eyePath(center: CGPoint, width: Double, height: Double, bend: Double, tilt: Double) -> Path {
        let h = max(4.2, height), hw = width / 2, hh = h / 2, r = min(hw, hh)
        if abs(bend) < 0.01 && abs(tilt) < 0.01 {
            return Path(roundedRect: CGRect(x: Double(center.x) - hw, y: Double(center.y) - hh, width: width, height: h), cornerRadius: r)
        }
        let rad = tilt * .pi / 180.0, cosA = cos(rad), sinA = sin(rad), safeHW = max(1.0, hw)
        let ix = hw - r, iy = hh - r
        let steps = 6
        var path = Path()
        for i in 0..<(8 * steps) {
            let seg = i / steps, u = Double(i % steps) / Double(steps)
            let x: Double
            var y: Double
            if seg % 2 == 0 {
                let c = seg / 2, theta = (Double(c) + u) * .pi / 2.0
                x = (c == 0 || c == 3 ? ix : -ix) + r * cos(theta)
                y = (c < 2 ? iy : -iy) + r * sin(theta)
            } else if seg == 1 { x = ix * (1 - 2 * u); y = hh }
            else if seg == 3 { x = -hw; y = iy * (1 - 2 * u) }
            else if seg == 5 { x = ix * (2 * u - 1); y = -hh }
            else { x = hw; y = iy * (2 * u - 1) }
            let nx = x / safeHW
            y += bend * (1 - nx * nx)
            let pt = CGPoint(x: Double(center.x) + x * cosA - y * sinA, y: Double(center.y) + x * sinA + y * cosA)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }

    private static func rotatedCapsule(center: CGPoint, size: CGSize, degrees: Double) -> Path {
        let local = Path(roundedRect: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height),
                         cornerRadius: min(size.width, size.height) / 2)
        return local.applying(CGAffineTransform(translationX: center.x, y: center.y).rotated(by: degrees * .pi / 180.0))
    }

    private static func superellipse(rx: Double, ry: Double, exponent n: Double, samples: Int) -> Path {
        let inv = 2.0 / n
        var path = Path()
        for i in 0..<samples {
            let theta = Double(i) * (2.0 * .pi / Double(samples))
            let c = cos(theta), s = sin(theta)
            let pt = CGPoint(x: copysign(pow(abs(c), inv) * rx, c), y: copysign(pow(abs(s), inv) * ry, s))
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Main Onboarding View

struct WelcomeExperienceView: View {
    var finishTitle: LocalizedStringKey = "开始设置"
    let finish: () -> Void
    var greet: () -> Void = {}
    var closePreview: (() -> Void)? = nil
    var secondaryTitle: LocalizedStringKey? = nil
    var secondaryAction: (() -> Void)? = nil

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var chapter: WelcomeChapter = .capture
    @State private var transitionDirection: Int = 1
    @State private var chapterStartedAt = Date.now
    @GestureState private var dragOffsetX: CGFloat = 0
    @State private var showingSafetyPolicy = false
    @State private var proactiveExpression: PersonalAgentExpression = .present
    @State private var proactiveAwakened = false
    #if os(macOS)
    @FocusState private var stageFocused: Bool
    #endif

    private let largeAvatarSize: CGFloat = 112

    private var showsLiveAvatar: Bool {
        chapter == .proactive || chapter == .ready
    }

    private var activeExpression: PersonalAgentExpression {
        chapter == .ready ? .greeting : proactiveExpression
    }

    var body: some View {
        GeometryReader { viewport in
            let wide = viewport.size.width >= 680
            let minStageHeight: CGFloat = wide ? 270 : 284
            let idealStageHeight = min(wide ? 356 : 368, max(minStageHeight, viewport.size.height - (wide ? 320 : 304)))

            VStack(spacing: 0) {
                welcomeHeader

                GeometryReader { contentArea in
                    ScrollView(.vertical, showsIndicators: false) {
                        stageDeck(wide: wide, stageHeight: idealStageHeight)
                            .frame(maxWidth: wide ? 780 : 440)
                            .padding(.horizontal, wide ? 40 : 24)
                            .padding(.vertical, wide ? 12 : 8)
                            .frame(maxWidth: .infinity, minHeight: contentArea.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .overlayPreferenceValue(WelcomeAvatarBoundsKey.self) { entry in
                        avatarOverlay(entry: entry)
                    }
                }

                footer(wide: wide)
                    .frame(maxWidth: wide ? 340 : 440)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
                    .padding(.bottom, wide ? 24 : 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.plain)
        .foregroundStyle(MoMoPalette.ink)
        .phonePageSurface()
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        #if os(macOS)
        .focusable()
        .focusEffectDisabled()
        .focused($stageFocused)
        .onAppear { stageFocused = true }
        .onKeyPress(.rightArrow) {
            goNext()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            goPrevious()
            return .handled
        }
        #endif
    }

    @ViewBuilder
    private func avatarOverlay(entry: WelcomeAvatarAnchor?) -> some View {
        GeometryReader { overlay in
            let matched = entry?.chapter == chapter ? entry?.bounds : nil
            let bounds = matched.map { overlay[$0] } ?? .zero
            let hasBounds = matched != nil && bounds.width > 1
            #if os(macOS)
            // macOS pools the warm WKWebView via WarmAvatarWebPool; unmounting on Acts 1-2 avoids AppKit layer bleed.
            if showsLiveAvatar, hasBounds {
                PersonalAgentSlot(
                    size: largeAvatarSize,
                    active: scenePhase == .active,
                    expression: activeExpression,
                    action: greet
                )
                .scaleEffect(max(0.25, bounds.width / largeAvatarSize))
                .position(x: bounds.midX, y: bounds.midY)
                .allowsHitTesting(chapter == .ready)
                .accessibilityHidden(chapter != .ready)
                .animation(reduceMotion ? nil : .spring(duration: 0.44, bounce: 0.05), value: proactiveAwakened)
                .animation(reduceMotion ? nil : .spring(duration: 0.46, bounce: 0.05), value: chapter)
            }
            #else
            // Keep one live WKWebView mounted on iOS (`active: false` halts JS loop) to avoid cold-mount flashes.
            PersonalAgentSlot(
                size: largeAvatarSize,
                active: scenePhase == .active && showsLiveAvatar,
                expression: activeExpression,
                action: greet
            )
            .scaleEffect(hasBounds ? max(0.25, bounds.width / largeAvatarSize) : 0.6)
            .position(
                x: hasBounds ? bounds.midX : overlay.size.width / 2,
                y: hasBounds ? bounds.midY : overlay.size.height / 2
            )
            .opacity(showsLiveAvatar && hasBounds ? 1 : 0)
            .allowsHitTesting(chapter == .ready && hasBounds)
            .accessibilityHidden(chapter != .ready)
            .animation(reduceMotion ? nil : .spring(duration: 0.44, bounce: 0.05), value: proactiveAwakened)
            .animation(reduceMotion ? nil : .spring(duration: 0.46, bounce: 0.05), value: chapter)
            #endif
        }
    }

    // MARK: Header

    private var welcomeHeader: some View {
        HStack(spacing: 10) {
            PhoneBrandIcon(size: 24)
            PhoneBrandWordmark(.momoAgent, size: 16)
            Spacer(minLength: 8)
            if chapter != .ready {
                Button("跳过") {
                    selectChapter(.ready)
                }
                .phoneText(.metadata)
                .foregroundStyle(MoMoPalette.muted)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityIdentifier("welcome.skip")
            }
            if let closePreview {
                Button(action: closePreview) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("关闭引导预览")
                .accessibilityIdentifier("welcome.preview.close")
            }
        }
        #if os(macOS)
        .padding(.leading, 100)
        .padding(.trailing, 28)
        .frame(height: 60)
        .background(DesktopWindowDragRegion())
        #else
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 8)
        #endif
    }

    // MARK: Open Paper Stage Deck

    private func stageDeck(wide: Bool, stageHeight: CGFloat) -> some View {
        VStack(spacing: wide ? 24 : 20) {
            ZStack {
                chapterStage(wide: wide)
                    .id(chapter)
                    .transition(stageTransition)
            }
            .frame(maxWidth: .infinity, minHeight: stageHeight)
            .offset(x: dragOffsetX * 0.25)

            if chapter != .ready {
                VStack(spacing: 8) {
                    Text(chapter.title)
                        .font(.system(size: wide ? 24 : 21, weight: .medium))
                        .tracking(-0.35)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("welcome.title")
                    Text(chapter.subtitle)
                        .font(.system(size: wide ? 14.5 : 14))
                        .foregroundStyle(MoMoPalette.muted)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .frame(maxWidth: wide ? 500 : 340)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .id("copy-\(chapter.rawValue)")
                .transition(.opacity.combined(with: .offset(y: reduceMotion ? 0 : 8)))
            }
        }
        .contentShape(Rectangle())
        .gesture(chapterSwipeGesture)
    }

    private var stageTransition: AnyTransition {
        if reduceMotion { return .opacity }
        let edge: CGFloat = transitionDirection >= 0 ? 26 : -26
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: edge)),
            removal: .opacity.combined(with: .offset(x: -edge * 0.65))
        )
    }

    private var chapterSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .updating($dragOffsetX) { value, state, _ in
                guard abs(value.translation.width) > abs(value.translation.height) * 1.2 else { return }
                let boundary = (chapter == .capture && value.translation.width > 0)
                    || (chapter == .ready && value.translation.width < 0)
                state = boundary ? value.translation.width * 0.22 : value.translation.width
            }
            .onEnded { value in
                let dx = value.translation.width
                let predicted = value.predictedEndTranslation.width
                guard abs(dx) > abs(value.translation.height) else { return }
                if dx < -48 || predicted < -120 {
                    goNext()
                } else if dx > 48 || predicted > 120 {
                    goPrevious()
                }
            }
    }

    @ViewBuilder
    private func chapterStage(wide: Bool) -> some View {
        let animating = scenePhase == .active && !reduceMotion
        switch chapter {
        case .capture:
            WelcomeCaptureStage(
                wide: wide,
                startedAt: chapterStartedAt,
                animating: animating,
                reduceMotion: reduceMotion
            )
        case .memory:
            WelcomeMemoryStage(
                wide: wide,
                startedAt: chapterStartedAt,
                animating: animating,
                reduceMotion: reduceMotion
            )
        case .proactive:
            WelcomeProactiveStage(
                wide: wide,
                startedAt: chapterStartedAt,
                animating: animating,
                reduceMotion: reduceMotion,
                awakened: $proactiveAwakened,
                expression: $proactiveExpression
            )
        case .ready:
            WelcomeReadyStage(
                wide: wide,
                startedAt: chapterStartedAt,
                animating: animating,
                reduceMotion: reduceMotion,
                avatarSize: largeAvatarSize
            )
        }
    }

    // MARK: Footer

    private func footer(wide: Bool) -> some View {
        VStack(spacing: 10) {
            chapterIndicator

            if chapter == .ready {
                Button(action: finish) {
                    Text(finishTitle)
                        .font(.system(size: wide ? 15 : 16, weight: .medium))
                        .frame(maxWidth: wide ? 240 : .infinity, minHeight: wide ? 46 : 52)
                        .foregroundStyle(MoMoPalette.canvas)
                        .background(MoMoPalette.ink, in: Capsule())
                }
                .buttonStyle(MoMoPressableButtonStyle(scale: 0.98))
                #if os(macOS)
                .keyboardShortcut(.defaultAction)
                #endif
                .accessibilityIdentifier("welcome.start")

                if let secondaryTitle, let secondaryAction {
                    Button(action: secondaryAction) {
                        Text(secondaryTitle)
                            .font(.system(size: 13.5))
                            .foregroundStyle(MoMoPalette.muted)
                            .frame(minHeight: 36)
                            .padding(.horizontal, 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("welcome.secondary")
                }

                Button {
                    showingSafetyPolicy = true
                } label: {
                    Text("继续即表示同意《隐私政策》与《使用条款》（严禁不当内容）")
                        .font(.caption2)
                        .foregroundStyle(MoMoPalette.muted)
                        .multilineTextAlignment(.center)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("welcome.terms")
                .sheet(isPresented: $showingSafetyPolicy) {
                    NavigationStack {
                        ContentSafetyPolicyView(dismissButtonTitle: "完成")
                    }
                }
            } else {
                HStack(spacing: 10) {
                    if chapter != .capture {
                        Button(action: goPrevious) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 14, weight: .medium))
                                .frame(width: wide ? 46 : 52, height: wide ? 46 : 52)
                                .foregroundStyle(MoMoPalette.ink)
                                .background(MoMoPalette.paper, in: Circle())
                                .overlay(Circle().strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.5))
                        }
                        .buttonStyle(MoMoPressableButtonStyle(scale: 0.96))
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        .accessibilityLabel("上一步")
                        .accessibilityIdentifier("welcome.previous")
                    }

                    Button(action: goNext) {
                        HStack(spacing: 6) {
                            Text("下一步")
                                .font(.system(size: wide ? 15 : 16, weight: .medium))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .frame(maxWidth: wide ? 220 : .infinity, minHeight: wide ? 46 : 52)
                        .foregroundStyle(MoMoPalette.canvas)
                        .background(MoMoPalette.ink, in: Capsule())
                    }
                    .buttonStyle(MoMoPressableButtonStyle(scale: 0.98))
                    #if os(macOS)
                    .keyboardShortcut(.defaultAction)
                    #endif
                    .accessibilityIdentifier("welcome.next")
                }
            }
        }
    }

    private var chapterIndicator: some View {
        HStack(spacing: 0) {
            ForEach(WelcomeChapter.allCases) { item in
                let isCurrent = item == chapter
                Button {
                    selectChapter(item)
                } label: {
                    Capsule()
                        .fill(isCurrent ? MoMoPalette.ink : MoMoPalette.ink.opacity(0.18))
                        .frame(width: isCurrent ? 22 : 6, height: 5)
                        .frame(minWidth: 32, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "\(item.accessibilityName)（\(item.rawValue + 1)/\(WelcomeChapter.allCases.count)）"))
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                .accessibilityIdentifier("welcome.chapter.\(item.rawValue)")
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.06), value: chapter)
    }

    private func goNext() {
        guard let next = chapter.next else { return }
        selectChapter(next)
    }

    private func goPrevious() {
        guard let previous = chapter.previous else { return }
        selectChapter(previous)
    }

    private func selectChapter(_ target: WelcomeChapter) {
        guard target != chapter else { return }
        transitionDirection = target.rawValue > chapter.rawValue ? 1 : -1
        chapterStartedAt = .now
        if target == .proactive {
            proactiveAwakened = reduceMotion
            proactiveExpression = reduceMotion ? .settled : .present
        }
        withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.40, bounce: 0.04)) {
            chapter = target
        }
    }
}

// MARK: - Transcript Dot-Matrix Scrub Bar

private struct WelcomeDotMatrixCanvas: View {
    let columns: Int
    let rows: Int
    let color: Color
    let sampleAtColumn: (Int) -> (amplitude: Double, baseAlpha: Double, peakAlpha: Double)

    var body: some View {
        Canvas { ctx, size in
            guard columns > 0, rows > 0, size.width > 0, size.height > 0 else { return }
            let colStep = size.width / CGFloat(columns)
            let rowStep = size.height / CGFloat(rows)
            let pitch = min(colStep, rowStep)
            let midRow = Double(rows - 1) * 0.5

            for c in 0..<columns {
                let s = sampleAtColumn(c)
                let cx = colStep * (CGFloat(c) + 0.5)
                for r in 0..<rows {
                    let dist = abs(Double(r) - midRow)
                    let intensity = s.amplitude > 0.02
                        ? max(0, 1 - dist / (0.60 + s.amplitude * midRow * 1.2))
                        : 0
                    let radius = pitch * CGFloat(0.12 + intensity * 0.26)
                    let cy = rowStep * (CGFloat(r) + 0.5)
                    let rect = CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
                    ctx.fill(
                        Path(ellipseIn: rect),
                        with: .color(color.opacity(s.baseAlpha + intensity * (s.peakAlpha - s.baseAlpha)))
                    )
                }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Act 1: Native Scheme S Apple Watch Quietly Captures a Plan Change

private struct WelcomeCaptureStage: View {
    let wide: Bool
    let startedAt: Date
    let animating: Bool
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animating)) { context in
            let t = WelcomeMotion.loopTime(
                since: startedAt,
                now: context.date,
                duration: WelcomeChapter.capture.loopDuration,
                reduceMotion: reduceMotion,
                staticRest: WelcomeChapter.capture.staticRestTime
            )
            let elapsed = reduceMotion
                ? WelcomeChapter.capture.staticRestTime
                : max(0, context.date.timeIntervalSince(startedAt))
            content(t: t, elapsed: elapsed)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("演示：Apple Watch 在咖啡谈话中静静录音，并捕捉到会议从周二临时改到周四上午十点、抄送林总监的最终决定。")
    }

    private func speechEnergy(at t: Double) -> Double {
        let wave = 0.55 + 0.45 * abs(sin(t * 7.8 + 0.4))
        if (0.05...0.95).contains(t) {
            let env = sin(WelcomeMotion.clamp01((t - 0.05) / 0.90) * .pi)
            return 0.52 * env * wave
        }
        if (1.10...2.40).contains(t) {
            let env = sin(WelcomeMotion.clamp01((t - 1.10) / 1.30) * .pi)
            return 0.85 * env * wave
        }
        return 0.0
    }

    private func content(t: Double, elapsed: Double) -> some View {
        let resetFade = 1.0 - WelcomeMotion.at(t, start: 5.75, dur: 0.38, curve: WelcomeMotion.expoIn)
        let line2P = WelcomeMotion.at(t, start: 1.05, dur: 0.52) * resetFade
        let dimOld = WelcomeMotion.at(t, start: 2.15, dur: 0.40) * resetFade
        let decisionPop = WelcomeMotion.at(t, start: 2.45, dur: 0.50, curve: { WelcomeMotion.popOut($0, overshoot: 0.60) }) * resetFade
        let decisionAlpha = WelcomeMotion.at(t, start: 2.45, dur: 0.28) * resetFade
        let energy = reduceMotion ? 0.42 : speechEnergy(at: t)
        let confirmSquint = reduceMotion ? 0.0 : sin(WelcomeMotion.clamp01((t - 2.50) / 0.72) * .pi)

        return Group {
            if wide {
                HStack(spacing: 52) {
                    nativeWatch(elapsed: elapsed, energy: energy, confirmSquint: confirmSquint, scale: 1.0)
                    speechLines(line2P: line2P, dimOld: dimOld, decisionPop: decisionPop, decisionAlpha: decisionAlpha)
                        .frame(maxWidth: 420, alignment: .leading)
                }
            } else {
                VStack(spacing: 18) {
                    nativeWatch(elapsed: elapsed, energy: energy, confirmSquint: confirmSquint, scale: 0.80)
                    speechLines(line2P: line2P, dimOld: dimOld, decisionPop: decisionPop, decisionAlpha: decisionAlpha)
                        .frame(maxWidth: 340, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Pixel-faithful native Watch Scheme S ("满屏探头") UI inside a clean Watch silhouette.
    private func nativeWatch(elapsed: Double, energy: Double, confirmSquint: Double, scale: CGFloat) -> some View {
        let screenW: CGFloat = 148 * scale
        let screenH: CGFloat = 181 * scale
        let bezel: CGFloat = 7 * scale
        let outerR: CGFloat = 39 * scale
        let innerR: CGFloat = 32 * scale
        let cheekSize: CGFloat = max(21, screenW * 0.178)
        let cheekEdge: CGFloat = screenW * 0.068
        let cheekBottom: CGFloat = screenH * 0.056
        let chinInset = cheekEdge + cheekSize + screenW * 0.024
        let isVoice = energy > 0.06

        return ZStack(alignment: .trailing) {
            // Digital Crown & Side Button
            VStack(spacing: 11 * scale) {
                RoundedRectangle(cornerRadius: 2.5 * scale, style: .continuous)
                    .fill(LinearGradient(colors: [Color(white: 0.42), Color(white: 0.22)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 5.5 * scale, height: 27 * scale)
                RoundedRectangle(cornerRadius: 1.5 * scale, style: .continuous)
                    .fill(Color(white: 0.26))
                    .frame(width: 3.5 * scale, height: 22 * scale)
            }
            .offset(x: 3.5 * scale, y: -12 * scale)

            RoundedRectangle(cornerRadius: outerR, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.28), Color(white: 0.12), Color(white: 0.17)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: screenW + bezel * 2, height: screenH + bezel * 2)
                .overlay {
                    RoundedRectangle(cornerRadius: outerR, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                }
                .overlay {
                    ZStack(alignment: .bottom) {
                        Color.black

                        // Full-bleed snow-white peeking MoMo (exact Scheme S analytic geometry)
                        Canvas { ctx, size in
                            let w = size.width, h = size.height
                            guard w > 1, h > 1 else { return }
                            let unitScale = min(w * 1.075, h * 0.90) / WelcomeWatchSchemeS.headWidth
                            let headCenterY = h * 0.630
                            let voiceW = min(1.0, max(0.0, (energy - 0.03) / 0.35))
                            let squint = confirmSquint

                            let headTilt = -1.8 + (sin(elapsed * 1.05) * 2.2 - energy * 1.8) * voiceW - squint * 2.6
                            let liftUnits = (sin(elapsed * 1.9) * 1.6 + energy * 4.4) * voiceW + squint * 3.2
                            let scaleY = 1.0 + energy * 0.026 * voiceW + squint * 0.02
                            let scaleX = 1.0 + (1.0 - scaleY) * 0.62
                            let leftEarAngle = -energy * 5.8 - squint * 5.5
                            let rightEarAngle = energy * 5.0 + squint * 5.5
                            let gazeX = sin(elapsed * 0.9) * 3.0 * voiceW
                            let gazeY = -energy * 2.0 - squint * 1.0

                            let blinkPhase = reduceMotion ? 1.0 : elapsed.truncatingRemainder(dividingBy: 4.2)
                            let blinkScale: Double = if squint > 0.05 {
                                1.0
                            } else if blinkPhase < 0.09 {
                                1.0 - (blinkPhase / 0.09) * 0.86
                            } else if blinkPhase < 0.19 {
                                0.14 + ((blinkPhase - 0.09) / 0.10) * 0.86
                            } else {
                                1.0
                            }

                            let applyTransform: (inout GraphicsContext) -> Void = { target in
                                target.translateBy(x: w * 0.5, y: headCenterY)
                                target.scaleBy(x: unitScale, y: unitScale)
                                target.translateBy(x: 0, y: -liftUnits)
                                target.rotate(by: .degrees(headTilt))
                                target.scaleBy(x: scaleX, y: scaleY)
                            }

                            var haloCtx = ctx
                            applyTransform(&haloCtx)
                            haloCtx.fill(
                                Path(ellipseIn: CGRect(x: -112, y: -124, width: 224, height: 150)),
                                with: .radialGradient(WelcomeWatchSchemeS.haloGradient, center: CGPoint(x: 0, y: -62), startRadius: 36, endRadius: 112)
                            )

                            let bodyShading: GraphicsContext.Shading = .radialGradient(
                                WelcomeWatchSchemeS.snowBodyGradient,
                                center: CGPoint(x: -10, y: -42),
                                startRadius: 6,
                                endRadius: 176
                            )
                            var bodyCtx = ctx
                            applyTransform(&bodyCtx)
                            bodyCtx.fill(WelcomeWatchSchemeS.baseSkirt, with: bodyShading)

                            for (earPath, pivot, angle) in [
                                (WelcomeWatchSchemeS.leftEar, WelcomeWatchSchemeS.leftEarPivot, leftEarAngle),
                                (WelcomeWatchSchemeS.rightEar, WelcomeWatchSchemeS.rightEarPivot, rightEarAngle),
                            ] {
                                var earCtx = bodyCtx
                                earCtx.translateBy(x: pivot.x, y: pivot.y)
                                earCtx.rotate(by: .degrees(angle))
                                earCtx.translateBy(x: -pivot.x, y: -pivot.y)
                                earCtx.fill(earPath, with: bodyShading)
                            }
                            bodyCtx.fill(WelcomeWatchSchemeS.head, with: bodyShading)

                            let eyeW = 18.5 + voiceW * 2.0 + squint * 8.0
                            let eyeH = ((31.0 + voiceW * 3.0) * (1.0 - squint) + 6.4 * squint) * blinkScale
                            let eyeBend = -1.0 - voiceW * 0.5 - squint * 9.0
                            let eyeTilt = 2.5 + voiceW * 1.5 + squint * 1.5
                            let eyeShiftY = -1.0 - voiceW * 1.2

                            let leftCenter = CGPoint(x: -WelcomeWatchSchemeS.eyeHalfSpacingX + gazeX, y: WelcomeWatchSchemeS.eyeBaseY + gazeY + eyeShiftY)
                            let rightCenter = CGPoint(x: WelcomeWatchSchemeS.eyeHalfSpacingX + gazeX, y: WelcomeWatchSchemeS.eyeBaseY + gazeY + eyeShiftY)
                            for (center, tilt) in [(leftCenter, -eyeTilt), (rightCenter, eyeTilt)] {
                                let eyePath = WelcomeWatchSchemeS.eyePath(center: center, width: eyeW, height: eyeH, bend: eyeBend, tilt: tilt)
                                bodyCtx.fill(
                                    eyePath,
                                    with: .radialGradient(WelcomeWatchSchemeS.eyeGlossGradient, center: CGPoint(x: center.x - 3.5, y: center.y - 7.0), startRadius: 1, endRadius: 24)
                                )
                            }
                        }
                        .accessibilityHidden(true)

                        // Native watchOS top chrome: centered system clock + top-right `•••` pill
                        ZStack {
                            Text(verbatim: "12:18")
                                .font(.system(size: 13.5 * scale, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                            HStack {
                                Spacer()
                                Circle()
                                    .fill(WelcomeWatchSchemeS.toolbarPill)
                                    .frame(width: 21 * scale, height: 21 * scale)
                                    .overlay {
                                        Image(systemName: "ellipsis")
                                            .font(.system(size: 9 * scale, weight: .bold))
                                            .foregroundStyle(WelcomeWatchSchemeS.toolbarInk)
                                    }
                            }
                            .padding(.trailing, 9 * scale)
                        }
                        .padding(.top, 9 * scale)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                        // Compact charcoal chin waveform + real listening caption between frosted cheek buttons
                        VStack(spacing: 2 * scale) {
                            Canvas { ctx, size in
                                let count = 9
                                let barW = max(1.8, min(2.4, size.width * 0.034))
                                let targetW = size.width * 0.88
                                let gap = max(1.8, min(4.8, (targetW - CGFloat(count) * barW) / CGFloat(count - 1)))
                                let totalW = CGFloat(count) * barW + CGFloat(count - 1) * gap
                                let startX = (size.width - totalW) / 2
                                let midY = size.height / 2
                                let midIdx = Double(count - 1) / 2
                                let idleH = barW + 0.4
                                let activeSpan = max(2.0, Double(size.height - idleH))

                                for i in 0..<count {
                                    let dist = abs(Double(i) - midIdx) / midIdx
                                    let bell = 1.0 - dist * dist * 0.72
                                    let phase = reduceMotion ? 0.65 : (sin(elapsed * 8.4 + Double(i) * 0.78) * 0.5 + 0.5)
                                    let barH: CGFloat = isVoice
                                        ? CGFloat(min(Double(size.height), Double(idleH) + energy * bell * activeSpan * (0.35 + phase * 0.65)))
                                        : idleH
                                    let opacity = isVoice ? min(1.0, 0.45 + energy * bell * 0.55) : 0.42
                                    let rect = CGRect(x: startX + CGFloat(i) * (barW + gap), y: midY - barH / 2, width: barW, height: barH)
                                    ctx.fill(Path(roundedRect: rect, cornerRadius: barW / 2), with: .color(WelcomeWatchSchemeS.charcoal.opacity(opacity)))
                                }
                            }
                            .frame(height: max(11, screenH * 0.072))
                            .accessibilityHidden(true)

                            Text(isVoice ? "听见你在说" : "一直在听")
                                .font(.system(size: max(7.5, 8.8 * scale), weight: .semibold))
                                .foregroundStyle(WelcomeWatchSchemeS.charcoal.opacity(isVoice ? 0.72 : 0.48))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .padding(.horizontal, chinInset)
                        .padding(.bottom, cheekBottom)

                        // Frosted cheek circular controls (`clock` left, `mic` right)
                        HStack {
                            watchCheekButton(systemImage: "clock", size: cheekSize)
                            Spacer(minLength: 0)
                            watchCheekButton(systemImage: "mic", size: cheekSize)
                        }
                        .padding(.horizontal, cheekEdge)
                        .padding(.bottom, cheekBottom)
                    }
                    .frame(width: screenW, height: screenH)
                    .clipShape(RoundedRectangle(cornerRadius: innerR, style: .continuous))
                }
        }
        .shadow(color: Color.black.opacity(0.16), radius: 20, x: 0, y: 12)
    }

    private func watchCheekButton(systemImage: String, size: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(WelcomeWatchSchemeS.frosted.opacity(0.44))
                .overlay { Circle().strokeBorder(Color.white.opacity(0.45), lineWidth: 0.75) }
                .shadow(color: WelcomeWatchSchemeS.charcoal.opacity(0.08), radius: 3, x: 0, y: 1.5)
            Image(systemName: systemImage)
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func speechLines(line2P: Double, dimOld: Double, decisionPop: Double, decisionAlpha: Double) -> some View {
        VStack(alignment: .leading, spacing: wide ? 14 : 11) {
            HStack(spacing: 6) {
                Text(verbatim: "12:18")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                Text(verbatim: "·")
                Text("和陈总喝咖啡")
                    .font(.system(size: 12.5))
            }
            .foregroundStyle(MoMoPalette.muted)

            // Line 1: Initial plan — visible from Frame 0, gently recedes when plan changes
            Text("「秋季报价单发我一版，约周二过一下？」")
                .font(.system(size: wide ? 15 : 14))
                .foregroundStyle(MoMoPalette.ink.opacity(0.88 - dimOld * 0.44))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            // Line 2: Last-minute change
            Text("「周二出差，改周四上午十点，顺便抄送林总监。」")
                .font(.system(size: wide ? 15 : 14, weight: .medium))
                .foregroundStyle(MoMoPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .momoElevatedCard(cornerRadius: 14, shadowStrength: 0.7)
                .opacity(min(1, line2P * 1.4))
                .offset(y: WelcomeMotion.mix(line2P, 12, 0))

            // Quiet monochrome captured-decision anchor
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MoMoPalette.ink)
                Text("周二")
                    .strikethrough(true, color: MoMoPalette.muted)
                    .foregroundStyle(MoMoPalette.muted)
                Image(systemName: "arrow.right")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(MoMoPalette.muted)
                Text("周四 10:00 · 抄送林总监")
                    .fontWeight(.medium)
                    .foregroundStyle(MoMoPalette.ink)
            }
            .font(.system(size: wide ? 13 : 12.5))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(MoMoPalette.paper, in: Capsule())
            .overlay(Capsule().strokeBorder(MoMoPalette.borderStrong, lineWidth: 0.6))
            .opacity(decisionAlpha)
            .scaleEffect(WelcomeMotion.mix(decisionPop, 0.94, 1.0), anchor: .leading)
            .offset(y: WelcomeMotion.mix(decisionAlpha, 8, 0))
        }
    }
}

// MARK: - Act 2: Local Transcription -> Today Todo & Audio-Cited Memory

private struct WelcomeMemoryStage: View {
    let wide: Bool
    let startedAt: Date
    let animating: Bool
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animating)) { context in
            let t = WelcomeMotion.loopTime(
                since: startedAt,
                now: context.date,
                duration: WelcomeChapter.memory.loopDuration,
                reduceMotion: reduceMotion,
                staticRest: WelcomeChapter.memory.staticRestTime
            )
            content(t: t)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("演示：12:18 录音在 Mac 本地转写为原音波形，自动生成今日待办并沉淀入秋季合作记忆，可随时回听 12:18 原音。")
    }

    private func content(t: Double) -> some View {
        let resetFade = 1.0 - WelcomeMotion.at(t, start: 5.52, dur: 0.38, curve: WelcomeMotion.expoIn)
        let playhead = WelcomeMotion.at(t, start: 0.0, dur: 5.2, curve: { $0 })
        let todoP = WelcomeMotion.at(t, start: 0.85, dur: 0.52) * resetFade
        let memoryP = WelcomeMotion.at(t, start: 1.65, dur: 0.52) * resetFade
        let citeFocus = WelcomeMotion.at(t, start: 2.85, dur: 0.42) * resetFade
        let cols = wide ? 54 : 36
        let playCol = Int(playhead * Double(cols))

        return VStack(spacing: wide ? 22 : 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(verbatim: "12:18")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                    Text("和陈总喝咖啡")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Label("Mac 本地转写", systemImage: "lock.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                }

                WelcomeDotMatrixCanvas(columns: cols, rows: 5, color: MoMoPalette.ink) { c in
                    let phase = Double(c) / Double(cols)
                    let amp = 0.22 + 0.74 * pow(abs(sin(phase * 13.5 + 0.6) * cos(phase * 5.2)), 0.75)
                    let isCited = (0.58...0.80).contains(phase) && citeFocus > 0.15
                    if isCited { return (amp, 0.45, 1.0) }
                    if c <= playCol { return (amp, 0.22, 0.82) }
                    return (amp, 0.08, 0.22)
                }
                .frame(height: 24)

                Text("「报价单发一版，改到周四上午十点，抄送林总监。」")
                    .font(.system(size: wide ? 14 : 13))
                    .foregroundStyle(MoMoPalette.ink.opacity(0.86))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, wide ? 20 : 16)
            .padding(.vertical, wide ? 16 : 13)
            .momoElevatedCard(cornerRadius: 16, shadowStrength: 0.6)

            if wide {
                HStack(alignment: .top, spacing: 16) {
                    todayCard(progress: todoP)
                        .frame(maxHeight: .infinity, alignment: .top)
                    memoryCard(progress: memoryP, citeFocus: citeFocus)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
                .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 12) {
                    todayCard(progress: todoP)
                    memoryCard(progress: memoryP, citeFocus: citeFocus)
                }
            }
        }
        .frame(maxWidth: wide ? 680 : .infinity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func todayCard(progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("今日待办", systemImage: "sun.horizon")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(MoMoPalette.muted)

            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .strokeBorder(MoMoPalette.ink.opacity(0.45), lineWidth: 1.3)
                    .frame(width: 15, height: 15)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 5) {
                    Text("发秋季合作报价单并约会议")
                        .font(.system(size: wide ? 14.5 : 13.5, weight: .medium))
                        .foregroundStyle(MoMoPalette.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Text("周二")
                            .strikethrough(true, color: MoMoPalette.muted)
                            .foregroundStyle(MoMoPalette.muted)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(MoMoPalette.muted)
                        Text("周四 10:00")
                            .fontWeight(.medium)
                            .foregroundStyle(MoMoPalette.ink)
                        Text("· 抄送林总监")
                            .foregroundStyle(MoMoPalette.muted)
                            .lineLimit(1)
                    }
                    .font(.system(size: 12))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(wide ? 18 : 14)
        .momoElevatedCard(cornerRadius: 16, shadowStrength: 0.6)
        .opacity(min(1, progress * 1.4))
        .offset(y: WelcomeMotion.mix(progress, 16, 0))
    }

    private func memoryCard(progress: Double, citeFocus: Double) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("记忆 · 秋季合作项目", systemImage: "doc.text")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(MoMoPalette.muted)
                .lineLimit(1)

            VStack(alignment: .leading, spacing: 6) {
                Text("报价单发陈总，抄送林总监")
                    .font(.system(size: wide ? 13.5 : 13))
                    .foregroundStyle(MoMoPalette.ink.opacity(0.88))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Text("评审改至周四 10:00")
                        .font(.system(size: wide ? 13.5 : 13))
                        .foregroundStyle(MoMoPalette.ink.opacity(0.88))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 3) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("12:18 原音")
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                    }
                    .foregroundStyle(citeFocus > 0.2 ? MoMoPalette.canvas : MoMoPalette.ink)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(citeFocus > 0.2 ? MoMoPalette.ink : MoMoPalette.surface, in: Capsule())
                    .fixedSize()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(wide ? 18 : 14)
        .momoElevatedCard(cornerRadius: 16, shadowStrength: 0.6)
        .opacity(min(1, progress * 1.4))
        .offset(y: WelcomeMotion.mix(progress, 16, 0))
    }
}

// MARK: - Act 3: Back at Desk -> MoMo Wakes Up & Proactively Prepares Approval Card

private struct WelcomeProactiveStage: View {
    let wide: Bool
    let startedAt: Date
    let animating: Bool
    let reduceMotion: Bool
    @Binding var awakened: Bool
    @Binding var expression: PersonalAgentExpression

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animating)) { context in
            let t = WelcomeMotion.loopTime(
                since: startedAt,
                now: context.date,
                duration: WelcomeChapter.proactive.loopDuration,
                reduceMotion: reduceMotion,
                staticRest: WelcomeChapter.proactive.staticRestTime
            )
            stageBody(t: t)
                .onChange(of: phaseKey(for: t)) { _, phase in
                    syncActor(for: phase)
                }
                .onAppear {
                    syncActor(for: phaseKey(for: t))
                }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("演示：下午 14:48 回到工位，MoMo 在空白聊天里主动备好已附报价单、抄送林总监并改至周四十点的邮件与日程确认卡，点击发送并预约后完成。")
    }

    private enum ActorPhase: Equatable {
        case empty, proactive, approved
    }

    /// Flip back to `.empty` strictly after `resetFade` (`6.08...6.46`) finishes so the card never snaps out.
    private func phaseKey(for t: Double) -> ActorPhase {
        if t < 1.05 || t >= 6.48 { return .empty }
        if t < 3.85 { return .proactive }
        return .approved
    }

    private func syncActor(for phase: ActorPhase) {
        let shouldAwaken = phase != .empty
        if awakened != shouldAwaken { awakened = shouldAwaken }
        let target: PersonalAgentExpression = switch phase {
        case .empty: .present
        case .proactive: .speaking
        case .approved: .settled
        }
        if expression != target { expression = target }
    }

    private func stageBody(t: Double) -> some View {
        let resetFade = 1.0 - WelcomeMotion.at(t, start: 6.08, dur: 0.38, curve: WelcomeMotion.expoIn)
        let clockP = WelcomeMotion.at(t, start: 0.08, dur: 0.78, curve: WelcomeMotion.inOutCubic)
        let totalMinutes = Int((Double(12 * 60 + 18) + Double(150) * clockP).rounded())
        let clockText = String(format: "%02d:%02d", totalMinutes / 60, totalMinutes % 60)
        let clockLocked = t >= 0.86 && t < 6.48

        let cardPop = WelcomeMotion.at(t, start: 1.15, dur: 0.54, curve: { WelcomeMotion.popOut($0, overshoot: 0.62) }) * resetFade
        let cardAlpha = WelcomeMotion.at(t, start: 1.15, dur: 0.28) * resetFade

        let approvedP = WelcomeMotion.at(t, start: 3.85, dur: 0.24)
        let pressing = t >= 3.62 && t < 3.85

        return VStack(spacing: wide ? 14 : 12) {
            HStack(spacing: 6) {
                Text(clockText)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(clockLocked ? MoMoPalette.ink : MoMoPalette.muted)
                Text(verbatim: "·")
                    .foregroundStyle(MoMoPalette.muted)
                Text(clockLocked ? "回到工位 · 无需重新交代背景" : "午后回到 Mac")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MoMoPalette.muted)
            }

            if !awakened {
                Spacer(minLength: 0)
                VStack(spacing: 8) {
                    avatarAnchor(size: wide ? 80 : 72)
                    PhoneBrandWordmark(.momo, size: 15)
                        .opacity(0.85)
                }
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 4) {
                    avatarAnchor(size: wide ? 46 : 42)
                    Text(verbatim: "MoMo")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MoMoPalette.muted)
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("中午答应陈总的报价单与周四会议，都已备好。")
                        .font(.system(size: wide ? 15 : 14))
                        .foregroundStyle(MoMoPalette.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("要发送邮件并约好周四会议吗？")
                            .font(.system(size: wide ? 14 : 13.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.ink)

                        Text("报价单.pdf · 抄送林总监 · 日历：周四 10:00")
                            .font(.system(size: 12))
                            .foregroundStyle(MoMoPalette.muted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)

                        // Stable ZStack keeps pointer coordinates anchored directly to the approve button across resizes.
                        ZStack(alignment: .leading) {
                            HStack(spacing: 8) {
                                Text("发送并预约")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(MoMoPalette.canvas)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(MoMoPalette.ink, in: Capsule())
                                    .scaleEffect(pressing ? 0.93 : 1.0)
                                    .opacity(1 - approvedP)
                                    .overlay {
                                        if !reduceMotion {
                                            pointerOverlay(t: t, pressing: pressing)
                                        }
                                    }

                                Text("稍后")
                                    .font(.system(size: 13))
                                    .foregroundStyle(MoMoPalette.muted)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(MoMoPalette.paper, in: Capsule())
                                    .overlay(Capsule().strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.6))
                                    .opacity(1 - approvedP)
                            }

                            Label("已发出并加入日历", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(MoMoPalette.success)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(MoMoPalette.successBackground, in: Capsule())
                                .opacity(approvedP)
                                .scaleEffect(WelcomeMotion.mix(approvedP, 0.94, 1.0), anchor: .leading)
                        }
                    }
                    .padding(wide ? 16 : 13)
                    .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.5)
                    }
                }
                .padding(wide ? 18 : 14)
                .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .frame(maxWidth: wide ? 480 : .infinity, alignment: .leading)
                .opacity(cardAlpha)
                .scaleEffect(WelcomeMotion.mix(cardPop, 0.95, 1.0), anchor: .top)
                .offset(y: WelcomeMotion.mix(cardAlpha, 16, 0))

                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func avatarAnchor(size: CGFloat) -> some View {
        Color.clear
            .frame(width: size, height: size)
            .anchorPreference(key: WelcomeAvatarBoundsKey.self, value: .bounds) {
                WelcomeAvatarAnchor(chapter: .proactive, bounds: $0)
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func pointerOverlay(t: Double, pressing: Bool) -> some View {
        let visible = t >= 2.85 && t <= 4.55
        if visible {
            let enter = WelcomeMotion.at(t, start: 2.85, dur: 0.72, curve: WelcomeMotion.inOutCubic)
            let exit = WelcomeMotion.at(t, start: 4.10, dur: 0.42, curve: WelcomeMotion.expoIn)
            let delta = WelcomeMotion.cubicBezier(
                enter,
                CGPoint(x: 108, y: 66),
                CGPoint(x: 86, y: 8),
                CGPoint(x: 24, y: 22),
                .zero
            )
            let ripple = WelcomeMotion.at(t, start: 3.65, dur: 0.42)
            let alpha = WelcomeMotion.at(t, start: 2.85, dur: 0.20) * (1 - exit)

            ZStack {
                if ripple > 0.01 && ripple < 0.99 {
                    Circle()
                        .stroke(MoMoPalette.ink.opacity(0.28 * (1 - ripple)), lineWidth: 1.5)
                        .frame(
                            width: WelcomeMotion.mix(ripple, 12, 42),
                            height: WelcomeMotion.mix(ripple, 12, 42)
                        )
                }

                #if os(macOS)
                WelcomePointerShape()
                    .fill(Color.black)
                    .overlay(WelcomePointerShape().stroke(Color.white, lineWidth: 1.4))
                    .frame(width: 17, height: 22)
                    .shadow(color: .black.opacity(0.22), radius: 4, x: 0, y: 2)
                    .scaleEffect(pressing ? 0.88 : 1.0, anchor: .topLeading)
                    .offset(x: delta.x + 7, y: delta.y + 9)
                    .opacity(alpha)
                #else
                Circle()
                    .fill(MoMoPalette.ink.opacity(pressing ? 0.22 : 0.12))
                    .overlay(Circle().strokeBorder(MoMoPalette.ink.opacity(0.42), lineWidth: 1.4))
                    .frame(width: pressing ? 22 : 28, height: pressing ? 22 : 28)
                    .offset(x: delta.x, y: delta.y)
                    .opacity(alpha)
                #endif
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

#if os(macOS)
private struct WelcomePointerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var p = Path()
        p.move(to: CGPoint(x: 0.08 * w, y: 0.05 * h))
        p.addLine(to: CGPoint(x: 0.08 * w, y: 0.84 * h))
        p.addLine(to: CGPoint(x: 0.34 * w, y: 0.65 * h))
        p.addLine(to: CGPoint(x: 0.54 * w, y: 0.95 * h))
        p.addLine(to: CGPoint(x: 0.70 * w, y: 0.88 * h))
        p.addLine(to: CGPoint(x: 0.50 * w, y: 0.58 * h))
        p.addLine(to: CGPoint(x: 0.88 * w, y: 0.56 * h))
        p.closeSubpath()
        return p
    }
}
#endif

// MARK: - Act 4: Pure Paper Brand Lockup

private struct WelcomeReadyStage: View {
    let wide: Bool
    let startedAt: Date
    let animating: Bool
    let reduceMotion: Bool
    let avatarSize: CGFloat

    var body: some View {
        VStack(spacing: wide ? 22 : 18) {
            ZStack {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animating)) { context in
                    let elapsed = reduceMotion ? 0 : max(0, context.date.timeIntervalSince(startedAt))
                    dotHalo(elapsed: elapsed)
                }
                .frame(width: avatarSize + 84, height: avatarSize + 84)

                Color.clear
                    .frame(width: avatarSize, height: avatarSize)
                    .anchorPreference(key: WelcomeAvatarBoundsKey.self, value: .bounds) {
                        WelcomeAvatarAnchor(chapter: .ready, bounds: $0)
                    }
                    .accessibilityHidden(true)
            }

            VStack(spacing: 10) {
                PhoneBrandWordmark(.momoAgent, size: wide ? 22 : 20)
                Text(WelcomeChapter.ready.title)
                    .font(.system(size: wide ? 28 : 24, weight: .medium))
                    .tracking(-0.4)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("welcome.ready")
                Text(WelcomeChapter.ready.subtitle)
                    .font(.system(size: wide ? 15 : 14))
                    .foregroundStyle(MoMoPalette.muted)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func dotHalo(elapsed: Double) -> some View {
        Canvas { ctx, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) * 0.44
            let dotCount = 24
            let drift = reduceMotion ? 0 : elapsed * 0.18

            for i in 0..<dotCount {
                let angle = (Double(i) / Double(dotCount)) * .pi * 2 + drift
                let breath = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(elapsed * 1.4 + Double(i) * 0.52)
                let r = radius + CGFloat(breath * 2.5)
                let pt = CGPoint(x: center.x + cos(angle) * r, y: center.y + sin(angle) * r)
                let dotR = CGFloat(1.2 + breath * 0.9)
                ctx.fill(
                    Path(ellipseIn: CGRect(x: pt.x - dotR, y: pt.y - dotR, width: dotR * 2, height: dotR * 2)),
                    with: .color(MoMoPalette.ink.opacity(0.06 + breath * 0.12))
                )
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Anchor Preference Key

private struct WelcomeAvatarAnchor {
    let chapter: WelcomeChapter
    let bounds: Anchor<CGRect>
}

private nonisolated struct WelcomeAvatarBoundsKey: PreferenceKey {
    static var defaultValue: WelcomeAvatarAnchor? { nil }

    static func reduce(value: inout WelcomeAvatarAnchor?, nextValue: () -> WelcomeAvatarAnchor?) {
        value = nextValue() ?? value
    }
}

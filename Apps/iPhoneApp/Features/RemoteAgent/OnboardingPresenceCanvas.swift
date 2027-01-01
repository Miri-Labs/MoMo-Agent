import SwiftUI

/// Visual choreography stage shared between `PhoneConnectionFlow` and `OnboardingPresenceCanvas`.
enum OnboardingVisualStage: Equatable, Sendable {
    case welcome
    case connectLogin
    case connectLogging
    case connectScan
    case connectContact
    case connectCode
    case connectVerify
    case connectReady
    case voiceReady
    case voiceListen
    case voiceUploading
    case voiceDone
    case device

    var isSearchingMac: Bool {
        switch self {
        case .connectLogin, .connectLogging, .connectScan, .connectContact: true
        default: false
        }
    }

    var isBriskHandshake: Bool {
        switch self {
        case .connectLogging, .connectContact, .connectVerify, .voiceUploading: true
        default: false
        }
    }

    var isCodeStage: Bool {
        self == .connectCode || self == .connectVerify
    }

    var isVoiceDialActive: Bool {
        self == .voiceListen || self == .voiceUploading || self == .voiceDone
    }

    func momoAnchorYRatio(compactHeight: Bool) -> CGFloat {
        switch self {
        case .connectCode, .connectVerify:
            compactHeight ? 0.21 : 0.24
        case .device:
            0.22
        case .connectReady, .voiceReady, .voiceListen, .voiceUploading, .voiceDone:
            compactHeight ? 0.31 : 0.34
        default:
            compactHeight ? 0.31 : 0.35
        }
    }

    func momoScale(compactHeight: Bool) -> CGFloat {
        switch self {
        case .connectCode, .connectVerify:
            compactHeight ? 0.58 : 0.64
        case .connectReady:
            1.02
        case .voiceReady, .voiceListen, .voiceUploading:
            0.92
        case .voiceDone:
            0.96
        case .device:
            0.56
        default:
            1.0
        }
    }
}

/// Persists one-time post-onboarding UI cues without polluting core transport or archive state.
@MainActor
enum PhoneOnboardingState {
    static let homeBadgeGuidePendingKey = "onboarding.homeBadgeGuidePending"

    static func isHomeBadgeGuidePending(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: homeBadgeGuidePendingKey)
    }

    static func setHomeBadgeGuidePending(_ pending: Bool, defaults: UserDefaults = .standard) {
        if pending {
            defaults.set(true, forKey: homeBadgeGuidePendingKey)
        } else {
            defaults.removeObject(forKey: homeBadgeGuidePendingKey)
        }
    }
}

/// Continuous minimalist paper-ink presence canvas behind MoMo across Acts 1–4:
/// - Warm paper / deep ink adaptive radial backdrop
/// - Exactly 1 ultra-restrained hairline concentric breathing ring (yields smoothly during voice stages)
/// - 1 quiet expanding signal wave during Mac connection, turning pine-green on connect
/// - 60-tick liquid-smooth radial acoustic dial during voice listening & crystallized seal on completion
/// - Single crisp confirmation ripple & soft tap ripple
struct OnboardingPresenceCanvas: View {
    let stage: OnboardingVisualStage
    let voiceEnergy: Double
    let rippleToken: Int
    let rippleUsesLiveColor: Bool
    let tapRippleToken: Int
    let active: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var dynamics = CanvasDynamics()

    private var shouldAnimate: Bool {
        active && scenePhase == .active && !reduceMotion && stage != .device
    }

    var body: some View {
        ZStack {
            backdropGradient
            TimelineView(.animation(paused: !shouldAnimate)) { timeline in
                Canvas { context, size in
                    drawPresence(
                        in: &context,
                        size: size,
                        now: timeline.date.timeIntervalSinceReferenceDate,
                        isDark: colorScheme == .dark,
                        staticSnapshot: reduceMotion || !shouldAnimate
                    )
                }
            }
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
        .onChange(of: rippleToken) { _, _ in
            dynamics.triggerRipple(liveColor: rippleUsesLiveColor)
        }
        .onChange(of: tapRippleToken) { _, _ in
            dynamics.triggerTapRipple()
        }
    }

    private var backdropGradient: some View {
        let isDark = colorScheme == .dark
        let stops: [Gradient.Stop] = isDark
            ? [
                .init(color: Color(.sRGB, red: 24.0 / 255, green: 24.0 / 255, blue: 24.0 / 255), location: 0.0),
                .init(color: Color(.sRGB, red: 18.0 / 255, green: 18.0 / 255, blue: 18.0 / 255), location: 0.64),
                .init(color: Color(.sRGB, red: 14.0 / 255, green: 14.0 / 255, blue: 13.0 / 255), location: 1.0),
            ]
            : [
                .init(color: MoMoPalette.paper, location: 0.0),
                .init(color: MoMoPalette.canvas, location: 0.62),
                .init(color: Color(.sRGB, red: 246.0 / 255, green: 245.0 / 255, blue: 242.0 / 255), location: 1.0),
            ]
        return RadialGradient(
            gradient: Gradient(stops: stops),
            center: UnitPoint(x: 0.5, y: 0.34),
            startRadius: 20,
            endRadius: 560
        )
    }

    private func drawPresence(
        in context: inout GraphicsContext,
        size: CGSize,
        now: TimeInterval,
        isDark: Bool,
        staticSnapshot: Bool
    ) {
        let compact = size.height <= 740
        dynamics.step(
            now: now,
            stage: stage,
            compactHeight: compact,
            targetEnergy: stage == .voiceListen ? voiceEnergy : (stage.isBriskHandshake ? 0.14 : 0.02),
            staticSnapshot: staticSnapshot
        )

        guard dynamics.stageFade > 0.01 else { return }

        let t = staticSnapshot ? 2.4 : dynamics.elapsed
        let sc = dynamics.smoothScale * (compact ? 0.92 : 1.0)
        let cx = size.width * 0.5
        let cy = size.height * dynamics.smoothCyRatio
        let inkColor = isDark
            ? Color(.sRGB, red: 245.0 / 255, green: 245.0 / 255, blue: 245.0 / 255)
            : Color(.sRGB, red: 28.0 / 255, green: 28.0 / 255, blue: 28.0 / 255)
        let liveColor = isDark
            ? Color(.sRGB, red: 88.0 / 255, green: 184.0 / 255, blue: 126.0 / 255)
            : Color(.sRGB, red: 38.0 / 255, green: 122.0 / 255, blue: 75.0 / 255)

        // 1. Clean Atmospheric Luminance behind MoMo
        let auraR = (176 + dynamics.smoothEnergy * 30) * sc
        let auraPeak = isDark
            ? (0.046 + dynamics.smoothEnergy * 0.036 + dynamics.readyMode * 0.014) * dynamics.stageFade
            : min(1.0, (0.86 + dynamics.smoothEnergy * 0.12) * dynamics.stageFade)
        let auraStops: [Gradient.Stop] = [
            .init(color: .white.opacity(auraPeak), location: 0.0),
            .init(color: .white.opacity(auraPeak * (isDark ? 0.26 : 0.30)), location: isDark ? 0.54 : 0.58),
            .init(color: .white.opacity(0), location: 1.0),
        ]
        context.fill(
            Path(ellipseIn: CGRect(x: cx - auraR, y: cy - auraR, width: auraR * 2, height: auraR * 2)),
            with: .radialGradient(
                Gradient(stops: auraStops),
                center: CGPoint(x: cx, y: cy),
                startRadius: 18 * sc,
                endRadius: auraR
            )
        )

        // 2. Single Ultra-Restrained Concentric Breathing Ring (yields smoothly to acoustic ticks)
        let tickPresence = max(dynamics.voiceMode, dynamics.sealMode)
        let ringYield = 1.0 - tickPresence
        if ringYield > 0.01 {
            let breath = sin(t * 1.05) * 2.4
            let r = (90 + breath) * sc
            let codeAtten = 1.0 - dynamics.codeMode * 0.42
            let baseA = (isDark ? 0.155 : 0.132) + dynamics.readyMode * (isDark ? 0.105 : 0.088)
            let alpha = baseA * codeAtten * ringYield * dynamics.stageFade
            let ringColor = dynamics.readyMode > 0.35 ? liveColor : inkColor
            strokeFineRing(in: &context, cx: cx, cy: cy, r: r, color: ringColor, alpha: alpha, lineWidth: 0.85)
        }

        // 3. Quiet Single Expanding Signal Wave during Mac Connection
        if dynamics.connectMode > 0.02 {
            let p = dynamics.signalPhase
            let easeOut = 1.0 - pow(1.0 - p, 2.5)
            let sigR = (88 + easeOut * 66) * sc
            let envelope = sin(p * .pi) * (1.0 - p * 0.55)
            let sigA = envelope * (isDark ? 0.21 : 0.175) * dynamics.connectMode * dynamics.stageFade
            strokeFineRing(in: &context, cx: cx, cy: cy, r: sigR, color: inkColor, alpha: sigA, lineWidth: 0.9)
        }

        // 4. Precision 60-Tick Liquid-Smooth Radial Acoustic Dial (sole ring during voice stages)
        if tickPresence > 0.02 {
            let tickBaseR = 82.0 * sc
            let rot = t * (0.025 + dynamics.voiceMode * 0.035)
            let mixSum = dynamics.voiceMode + dynamics.sealMode + 1e-4
            for tk in CanvasDynamics.voiceTicks {
                let a = tk.angle + rot
                let w1 = 0.5 + 0.5 * sin(tk.angle * 3.0 + t * 2.5)
                let w2 = 0.5 + 0.5 * cos(tk.angle * 5.0 - t * 3.3 + 0.8)
                let w3 = 0.5 + 0.5 * sin(tk.angle * 2.0 - t * 1.4)
                let smoothWave = w1 * 0.48 + w2 * 0.32 + w3 * 0.20
                let liveLen = (2.4 + smoothWave * (3.2 + dynamics.smoothEnergy * 18.0)) * sc
                let sealLen = (2.2 + tk.sealShape * 9.2) * sc
                let len = ((liveLen * dynamics.voiceMode + sealLen * dynamics.sealMode) / mixSum) * tickPresence

                let r0 = tickBaseR + 2.5 * sc
                let r1 = r0 + len
                let peakNorm = min(1.0, len / max(1.0, 15.0 * sc))
                let baseA = isDark ? (0.12 + peakNorm * 0.38) : (0.11 + peakNorm * 0.34)
                let alpha = baseA * tickPresence * dynamics.stageFade

                var tickPath = Path()
                tickPath.move(to: CGPoint(x: cx + cos(a) * r0, y: cy + sin(a) * r0))
                tickPath.addLine(to: CGPoint(x: cx + cos(a) * r1, y: cy + sin(a) * r1))
                context.stroke(
                    tickPath,
                    with: .color(inkColor.opacity(alpha)),
                    style: StrokeStyle(lineWidth: 1.25, lineCap: .round)
                )
            }
        }

        // 5. Single Crisp Expansion Ripple on Mac Connected / Voiceprint Crystallized
        if dynamics.ripplePulse > 0 {
            let eo = 1.0 - pow(1.0 - dynamics.ripplePulse, 3.0)
            let rr = (86 + eo * 124) * sc
            let al = (1.0 - dynamics.ripplePulse) * (isDark ? 0.34 : 0.28) * dynamics.stageFade
            let color = dynamics.rippleLiveColor ? liveColor : inkColor
            context.stroke(
                Path(ellipseIn: CGRect(x: cx - rr, y: cy - rr, width: rr * 2, height: rr * 2)),
                with: .color(color.opacity(al)),
                lineWidth: 1.05
            )
        }

        // 6. Whisper-Soft Single Feedback Ripple when tapping MoMo
        if dynamics.tapRipple > 0 {
            let eo = 1.0 - pow(1.0 - dynamics.tapRipple, 2.6)
            let rr = (86 + eo * 54) * sc
            let al = (1.0 - dynamics.tapRipple) * (isDark ? 0.22 : 0.17) * dynamics.stageFade
            context.stroke(
                Path(ellipseIn: CGRect(x: cx - rr, y: cy - rr, width: rr * 2, height: rr * 2)),
                with: .color(inkColor.opacity(al)),
                lineWidth: 0.85
            )
        }
    }

    private func strokeFineRing(
        in context: inout GraphicsContext,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat,
        color: Color,
        alpha: Double,
        lineWidth: CGFloat
    ) {
        guard alpha > 0.002, r > 1 else { return }
        let rect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
        let grad = Gradient(stops: [
            .init(color: color.opacity(min(1, alpha * 1.18)), location: 0.0),
            .init(color: color.opacity(alpha * 0.58), location: 0.5),
            .init(color: color.opacity(alpha * 0.96), location: 1.0),
        ])
        context.stroke(
            Path(ellipseIn: rect),
            with: .linearGradient(grad, startPoint: CGPoint(x: cx - r, y: cy - r), endPoint: CGPoint(x: cx + r, y: cy + r)),
            lineWidth: lineWidth
        )
    }
}

/// Non-observable frame-interpolator owned by `OnboardingPresenceCanvas` so 60/120Hz drawing
/// never triggers SwiftUI view-body invalidation.
@MainActor
private final class CanvasDynamics {
    struct Tick {
        let angle: Double
        let sealShape: Double
    }

    static let voiceTicks: [Tick] = (0..<60).map { i in
        let a = (Double(i) / 60.0) * .pi * 2.0 - .pi / 2.0
        let sealShape =
            0.32
            + 0.34 * (0.5 + 0.5 * sin(a * 3.0 + 0.7))
            + 0.22 * (0.5 + 0.5 * cos(a * 5.0 - 1.1))
            + 0.12 * (0.5 + 0.5 * sin(a * 2.0 - 0.4))
        return Tick(angle: a, sealShape: sealShape)
    }

    private var originTime: TimeInterval?
    private var lastTime: TimeInterval?
    private(set) var elapsed: Double = 0
    private(set) var connectMode: Double = 0
    private(set) var codeMode: Double = 0
    private(set) var readyMode: Double = 0
    private(set) var voiceMode: Double = 0
    private(set) var sealMode: Double = 0
    private(set) var stageFade: Double = 1
    private(set) var smoothCyRatio: CGFloat = 0.35
    private(set) var smoothScale: CGFloat = 1.0
    private(set) var smoothEnergy: Double = 0
    private(set) var signalPhase: Double = 0
    private(set) var ripplePulse: Double = 0
    private(set) var rippleLiveColor: Bool = false
    private(set) var tapRipple: Double = 0

    func triggerRipple(liveColor: Bool) {
        rippleLiveColor = liveColor
        ripplePulse = 0.001
    }

    func triggerTapRipple() {
        tapRipple = 0.001
    }

    func step(
        now: TimeInterval,
        stage: OnboardingVisualStage,
        compactHeight: Bool,
        targetEnergy: Double,
        staticSnapshot: Bool
    ) {
        if originTime == nil { originTime = now }
        let dt: Double
        if let lastTime {
            dt = min(0.05, max(0.001, now - lastTime))
        } else {
            dt = 1.0 / 60.0
        }
        lastTime = now
        elapsed = now - (originTime ?? now)

        let targetConnect = stage.isSearchingMac ? 1.0 : 0.0
        let targetCode = stage.isCodeStage ? 1.0 : 0.0
        let targetReady = stage == .connectReady ? 1.0 : 0.0
        let targetVoice = (stage == .voiceListen || stage == .voiceUploading) ? 1.0 : 0.0
        let targetSeal = stage == .voiceDone ? 1.0 : 0.0
        let targetFade = stage == .device ? 0.12 : 1.0
        let targetCy = stage.momoAnchorYRatio(compactHeight: compactHeight)
        let targetScale = stage.momoScale(compactHeight: compactHeight)

        if staticSnapshot {
            connectMode = targetConnect
            codeMode = targetCode
            readyMode = targetReady
            voiceMode = targetVoice
            sealMode = targetSeal
            stageFade = targetFade
            smoothCyRatio = targetCy
            smoothScale = targetScale
            smoothEnergy = targetEnergy
            signalPhase = 0.42
            ripplePulse = 0
            tapRipple = 0
            return
        }

        // Frame-rate-independent exponential smoothing matching 60Hz prototype feel.
        let stepFactor = dt * 60.0
        let blend07 = 1.0 - pow(1.0 - 0.07, stepFactor)
        let blend08 = 1.0 - pow(1.0 - 0.08, stepFactor)
        let blend09 = 1.0 - pow(1.0 - 0.09, stepFactor)
        let blendEnergy = 1.0 - pow(1.0 - (stage == .voiceListen ? 0.18 : 0.08), stepFactor)

        connectMode += (targetConnect - connectMode) * blend07
        codeMode += (targetCode - codeMode) * blend08
        readyMode += (targetReady - readyMode) * blend08
        voiceMode += (targetVoice - voiceMode) * blend08
        sealMode += (targetSeal - sealMode) * blend07
        stageFade += (targetFade - stageFade) * blend08
        smoothCyRatio += (targetCy - smoothCyRatio) * CGFloat(blend09)
        smoothScale += (targetScale - smoothScale) * CGFloat(blend09)
        smoothEnergy += (targetEnergy - smoothEnergy) * blendEnergy

        let speed = stage.isBriskHandshake ? 0.62 : 0.38
        signalPhase = (signalPhase + dt * speed).truncatingRemainder(dividingBy: 1.0)

        if ripplePulse > 0 {
            ripplePulse += dt * 1.14
            if ripplePulse >= 1.0 { ripplePulse = 0 }
        }
        if tapRipple > 0 {
            tapRipple += dt * 1.68
            if tapRipple >= 1.0 { tapRipple = 0 }
        }
    }
}

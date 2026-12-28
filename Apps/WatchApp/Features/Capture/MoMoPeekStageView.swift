import SwiftUI
import MoMoContracts

/// Phase-only visual state for Scheme S ("满屏探头") on Apple Watch.
/// Live speech intensity smoothly modulates `.listening` inside `MoMoPeekCanvas` without mode churn.
/// Background chunk syncing stays quiet on the main stage; full queue state lives in Recording Details.
enum MoMoPeekMode: Equatable, Sendable {
    case idle, listening, muted, interrupted, aod

    var bodyOpacity: Double {
        switch self {
        case .aod: 0.45
        case .muted: 0.92
        default: 1.0
        }
    }

    var sinkFraction: Double {
        switch self {
        case .aod: 24.0 / 280.0
        case .muted: 16.0 / 280.0
        case .idle: 7.0 / 280.0
        case .listening, .interrupted: 0.0
        }
    }
}

enum MoMoTapReaction: CaseIterable, Equatable, Sendable {
    case wink
    case happySquint
    case earWiggle
    case curiousTilt
    case boing

    var duration: TimeInterval {
        switch self {
        case .wink: 0.78
        case .happySquint: 0.88
        case .earWiggle: 0.86
        case .curiousTilt: 0.94
        case .boing: 0.84
        }
    }

    var next: Self {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return .wink }
        return all[(index + 1) % all.count]
    }
}

struct MoMoReactionEvent: Equatable, Sendable {
    let kind: MoMoTapReaction
    let startedAt: TimeInterval
    let id: UInt64
    var normalizedTapPoint: CGPoint? = nil
    var duration: TimeInterval { kind.duration }
}

/// Proportional Scheme S layout metrics unified across every Apple Watch size
/// (40mm 162×197 pt through 49mm Ultra 211×257 pt).
struct MoMoPeekLayout: Equatable, Sendable {
    let screenSize: CGSize

    /// Accessible hit target (>=42pt) kept separate from visual circle margins via `cheekHitSlop`.
    static let cheekTouchSize: CGFloat = 42

    private static func halfPt(_ value: CGFloat) -> CGFloat { (value * 2).rounded() / 2 }

    /// Smooth 0...1 interpolation from 40mm (162pt) to 46mm+ (208pt).
    private var sizeFactor: CGFloat {
        min(1, max(0, (screenSize.width - 162) / (208 - 162)))
    }

    /// Head scale keeps edge-to-edge full-bleed cheeks while respecting height on compact/wide screens.
    var unitScale: CGFloat {
        let widthFactor = 1.06 + 0.03 * sizeFactor
        let targetHeadWidth = min(screenSize.width * widthFactor, screenSize.height * 0.90)
        return targetHeadWidth / MoMoPeekGeometry.headWidth
    }

    /// Slightly lower anchor on 40–42mm gives ears consistent clearance below the clock and `•••` pill.
    var headCenterY: CGFloat {
        screenSize.height * (0.635 - 0.010 * sizeFactor)
    }

    /// Visual cheek circle diameter (~17.8% of width: 29pt on 40mm -> 37pt on 46mm -> 37.5pt on 49mm).
    var cheekVisualSize: CGFloat {
        min(38, max(28.5, Self.halfPt(screenSize.width * 0.178)))
    }

    private var cheekHitSlop: CGFloat {
        max(0, (Self.cheekTouchSize - cheekVisualSize) / 2)
    }

    var cheekEdgeInset: CGFloat { Self.halfPt(screenSize.width * 0.068) }
    var cheekBottomInset: CGFloat { Self.halfPt(screenSize.height * 0.056) }
    var cheekTouchHorizontalPadding: CGFloat { max(0, cheekEdgeInset - cheekHitSlop) }
    var cheekTouchBottomPadding: CGFloat { max(0, cheekBottomInset - cheekHitSlop) }

    private var chinGapFromCheek: CGFloat { Self.halfPt(screenSize.width * 0.024) }

    /// Chin horizontal inset measured from visual cheek edges (~46% screen width on every watch size).
    var chinSideInset: CGFloat { cheekEdgeInset + cheekVisualSize + chinGapFromCheek }
    var chinWidth: CGFloat { max(0, screenSize.width - 2 * chinSideInset) }

    /// 9 bars on compact watches (<80pt chin, e.g. 40mm) and 11 bars on wider screens for uniform dot rhythm.
    var waveformBarCount: Int { chinWidth < 80 ? 9 : 11 }
    var waveformHeight: CGFloat { min(18, max(13.5, Self.halfPt(screenSize.height * 0.072))) }
    var waveformCaptionSpacing: CGFloat { sizeFactor < 0.35 ? 1.5 : 2.0 }

    /// Idle and recovery pill metrics scaled proportionally so 40mm preserves balanced eye-to-pill clearance.
    var pillMinHeight: CGFloat { min(34, max(28, (screenSize.height * 0.142).rounded())) }
    var pillHorizontalPadding: CGFloat { min(16, max(12, (screenSize.width * 0.078).rounded())) }
    var pillFontSize: CGFloat { min(13, max(11.5, Self.halfPt(screenSize.width * 0.064))) }
    var pillBottomInset: CGFloat { Self.halfPt(screenSize.height * 0.052) }
    var pillCaptionSpacing: CGFloat { sizeFactor < 0.35 ? 3 : 4 }

    func captionFontSize(scaledBase: CGFloat) -> CGFloat {
        let ratio = 0.85 + 0.15 * sizeFactor
        return min(11.5 * ratio, max(9.0, scaledBase * ratio))
    }

    var rippleBaseDiameter: CGFloat { screenSize.width * 0.56 }
    var rippleCenterY: CGFloat { headCenterY - 10 * unitScale }
}

struct MoMoChinWaveform {
    let caption: String
    let captionColor: Color
    let captionSize: CGFloat
}

/// Full-bleed peeking MoMo companion canvas with independent ear perk, expressive procedural eyes,
/// dynamic vertical sink on pause/idle/AOD, top-sky amber interruption aura, haptic tap ripple, and a
/// single unified `TimelineView` (native 60 Hz during bursts, 20 Hz for live voice waveform, 0 Hz when quiet).
struct MoMoPeekStageView: View {
    let mode: MoMoPeekMode
    let meter: CaptureMeter
    let isRecording: Bool
    let isPresented: Bool
    let reaction: MoMoReactionEvent?
    let chinWaveform: MoMoChinWaveform?
    let layout: MoMoPeekLayout

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var visible = false
    @State private var previousMode: MoMoPeekMode = .idle
    @State private var modeChangedAt: TimeInterval = 0
    @State private var modeTransitionToken: UInt64 = 0
    @State private var isTransitioning = false
    @State private var completedReactionID: UInt64 = 0
    @State private var isBlinking = false
    @State private var blinkStartedAt: TimeInterval = -10

    private var effectiveMode: MoMoPeekMode { isLuminanceReduced ? .aod : mode }
    private var showsSkyGlow: Bool { !isLuminanceReduced && effectiveMode == .interrupted }
    private var canAnimateTransitions: Bool {
        visible && isPresented && scenePhase == .active && !isLuminanceReduced && !reduceMotion
    }
    private var allowsBlink: Bool {
        canAnimateTransitions && effectiveMode == .listening
    }

    /// Synchronously active on the very first frame after a tap (zero `.task(id:)` startup stall)
    /// and guaranteed to clear when `.task(id:)` records `completedReactionID = reaction.id`.
    private var isReactionActive: Bool {
        guard let reaction, reaction.id != completedReactionID else { return false }
        let elapsed = Date.timeIntervalSinceReferenceDate - reaction.startedAt
        return elapsed >= -0.05 && elapsed < reaction.duration
    }

    /// Short burst animations (tap reactions, blinks, mode transitions) run at native 60 Hz;
    /// steady voice waveform metering drops back to battery-friendly 20 Hz.
    private var isBurstAnimating: Bool {
        isTransitioning || isReactionActive || isBlinking
    }

    private var shouldAnimate: Bool {
        guard canAnimateTransitions else { return false }
        if isBurstAnimating { return true }
        return isRecording && meter.hasSignal
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea().accessibilityHidden(true)

            if showsSkyGlow {
                Ellipse()
                    .fill(
                        RadialGradient(
                            stops: [
                                .init(color: MoMoPeekColors.amber.opacity(0.42), location: 0.0),
                                .init(color: MoMoPeekColors.amber.opacity(0.12), location: 0.48),
                                .init(color: .clear, location: 0.74),
                            ],
                            center: UnitPoint(x: 0.5, y: 0.65),
                            startRadius: 2,
                            endRadius: layout.screenSize.width * 0.48
                        )
                    )
                    .frame(width: layout.screenSize.width * 1.05, height: layout.screenSize.height * 0.42)
                    .offset(y: layout.screenSize.height * 0.045)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }

            TimelineView(.animation(minimumInterval: isBurstAnimating ? nil : (1.0 / 20.0), paused: !shouldAnimate)) { timeline in
                let now = timeline.date.timeIntervalSinceReferenceDate
                let history = (isRecording && !isLuminanceReduced)
                    ? ((meter.hasSignal && shouldAnimate) ? meter.displayHistory(at: ProcessInfo.processInfo.systemUptime) : meter.history)
                    : []
                ZStack(alignment: .bottom) {
                    MoMoPeekCanvas(
                        mode: effectiveMode,
                        previousMode: previousMode,
                        modeChangedAt: modeChangedAt,
                        reaction: reaction,
                        blinkStartedAt: blinkStartedAt,
                        audioEnergy: Self.audioEnergy(from: history),
                        isAOD: isLuminanceReduced,
                        reduceMotion: reduceMotion,
                        animated: shouldAnimate,
                        now: now
                    )
                    .ignoresSafeArea()
                    .accessibilityHidden(true)

                    if let chinWaveform {
                        VStack(spacing: layout.waveformCaptionSpacing) {
                            MoMoCompactWaveformCanvas(
                                history: history,
                                mode: effectiveMode,
                                isRecording: isRecording,
                                barCount: layout.waveformBarCount,
                                now: now,
                                animated: shouldAnimate
                            )
                            .frame(height: layout.waveformHeight)
                            .accessibilityHidden(true)
                            MoMoCaptionText(
                                text: chinWaveform.caption,
                                color: chinWaveform.captionColor,
                                size: chinWaveform.captionSize
                            )
                        }
                        .frame(maxWidth: .infinity, minHeight: layout.cheekVisualSize)
                        .padding(.horizontal, layout.chinSideInset)
                        .padding(.bottom, layout.cheekBottomInset)
                        .allowsHitTesting(false)
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: showsSkyGlow)
        .onAppear {
            visible = true
            previousMode = effectiveMode
            modeChangedAt = Date.timeIntervalSinceReferenceDate - 1.0
        }
        .onDisappear {
            visible = false
            isTransitioning = false
            if let reaction { completedReactionID = reaction.id }
            isBlinking = false
        }
        .onChange(of: effectiveMode) { oldValue, newValue in
            if canAnimateTransitions {
                previousMode = oldValue
                modeChangedAt = Date.timeIntervalSinceReferenceDate
                isTransitioning = true
                modeTransitionToken &+= 1
            } else {
                previousMode = newValue
                modeChangedAt = Date.timeIntervalSinceReferenceDate - 1.0
                isTransitioning = false
            }
        }
        .task(id: modeTransitionToken) {
            guard isTransitioning else { return }
            try? await Task.sleep(for: .milliseconds(460))
            guard !Task.isCancelled else { return }
            isTransitioning = false
        }
        .task(id: reaction?.id) {
            guard let reaction else { return }
            guard canAnimateTransitions else {
                completedReactionID = reaction.id
                return
            }
            let remaining = reaction.duration - max(0, Date.timeIntervalSinceReferenceDate - reaction.startedAt)
            if remaining > 0 {
                try? await Task.sleep(for: .milliseconds(Int((remaining * 1_000).rounded(.up)) + 40))
                guard !Task.isCancelled else { return }
            }
            completedReactionID = reaction.id
        }
        .task(id: allowsBlink) {
            isBlinking = false
            guard allowsBlink else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(4_200))
                    guard !Task.isCancelled, allowsBlink else { break }
                    blinkStartedAt = Date.timeIntervalSinceReferenceDate
                    isBlinking = true
                    try await Task.sleep(for: .milliseconds(220))
                    isBlinking = false
                } catch { break }
            }
            isBlinking = false
        }
    }

    static func audioEnergy(from samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let recent = samples.suffix(6)
        let recentPeak = recent.max().map(Double.init) ?? 0
        let recentAvg = recent.reduce(0.0) { $0 + Double($1) } / Double(recent.count)
        let tailEnergy = min(1.0, recentPeak * 0.72 + recentAvg * 0.45)
        return tailEnergy > 0.02 ? tailEnergy : 0
    }
}

struct MoMoCaptionText: View {
    let text: String
    let color: Color
    let size: CGFloat

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(0.68)
            .accessibilityIdentifier("capture.status")
    }
}

struct MoMoPeekCanvas: View {
    let mode: MoMoPeekMode
    let previousMode: MoMoPeekMode
    let modeChangedAt: TimeInterval
    let reaction: MoMoReactionEvent?
    let blinkStartedAt: TimeInterval
    let audioEnergy: Double
    let isAOD: Bool
    let reduceMotion: Bool
    let animated: Bool
    let now: TimeInterval

    private static let rippleDuration: TimeInterval = 0.52

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            guard w > 1, h > 1 else { return }

            let layout = MoMoPeekLayout(screenSize: size)
            let unitScale = layout.unitScale
            let rawT = min(1.0, max(0.0, (now - modeChangedAt) / 0.38))
            let t = (reduceMotion || isAOD || !animated) ? 1.0 : 1.0 - pow(1.0 - rawT, 3)

            let activeReaction: (event: MoMoReactionEvent, progress: Double)? = {
                guard animated, !isAOD, !reduceMotion,
                      mode != .muted, mode != .interrupted,
                      let reaction else { return nil }
                let elapsed = now - reaction.startedAt
                guard elapsed >= -0.05, elapsed < reaction.duration else { return nil }
                return (reaction, max(0.0, elapsed) / reaction.duration)
            }()

            let fromPreset = MoMoExpression.forMode(previousMode)
            var toPreset = MoMoExpression.forMode(mode)
            let voiceWeight = (mode == .listening && !isAOD) ? min(1.0, max(0.0, (audioEnergy - 0.03) / 0.28)) : 0.0
            if voiceWeight > 0 {
                toPreset = MoMoExpression.lerp(toPreset, .voice, t: voiceWeight)
            }
            var expression = MoMoExpression.lerp(fromPreset, toPreset, t: t)

            let sinkOffset = (previousMode.sinkFraction + (mode.sinkFraction - previousMode.sinkFraction) * t) * h
            var liftUnits = 0.0, scaleY = 1.0, leftEarAngle = 0.0, rightEarAngle = 0.0, gazeX = 0.0, gazeY = 0.0

            if animated && !isAOD && !reduceMotion {
                if let activeReaction {
                    let motion = MoMoReactionMotion.evaluate(
                        event: activeReaction.event,
                        progress: activeReaction.progress
                    )
                    if motion.expressionBlend > 0.001 {
                        expression = MoMoExpression.lerp(expression, motion.expression, t: motion.expressionBlend)
                    }
                    expression.headTilt += motion.headTiltDelta
                    liftUnits = motion.liftUnits
                    scaleY = motion.scaleY
                    leftEarAngle = motion.leftEarAngle
                    rightEarAngle = motion.rightEarAngle
                    gazeX = motion.gazeX
                    gazeY = motion.gazeY
                } else if voiceWeight > 0 {
                    expression.headTilt += (sin(now * 1.05) * 2.4 - audioEnergy * 1.8) * voiceWeight
                    liftUnits = (sin(now * 1.9) * 1.8 + audioEnergy * 4.4) * voiceWeight
                    scaleY = 1.0 + audioEnergy * 0.026 * voiceWeight
                    leftEarAngle = -audioEnergy * 5.8
                    rightEarAngle = audioEnergy * 5.8 * 0.85
                    gazeX = sin(now * 0.9) * 3.2 * voiceWeight
                    gazeY = -audioEnergy * 2.0
                }
            }
            let scaleX = 1.0 + (1.0 - scaleY) * 0.62

            let blinkScale: Double = {
                guard animated, !isAOD, !reduceMotion, mode != .muted, activeReaction == nil else { return 1.0 }
                let dt = now - blinkStartedAt
                if dt >= 0 && dt < 0.09 { return 1.0 - (dt / 0.09) * 0.86 }
                if dt >= 0.09 && dt < 0.19 { return 0.14 + ((dt - 0.09) / 0.10) * 0.86 }
                return 1.0
            }()

            let bodyOpacity = previousMode.bodyOpacity + (mode.bodyOpacity - previousMode.bodyOpacity) * t
            let applyCharacterTransform: (inout GraphicsContext) -> Void = { target in
                target.translateBy(x: w * 0.5, y: layout.headCenterY + sinkOffset)
                target.scaleBy(x: unitScale, y: unitScale)
                target.translateBy(x: 0, y: -liftUnits)
                target.rotate(by: .degrees(expression.headTilt))
                target.scaleBy(x: scaleX, y: scaleY)
            }

            // Lightweight rim halo in place of a per-frame offscreen Gaussian shadow pass.
            if !isAOD {
                var haloCtx = context
                haloCtx.opacity = bodyOpacity
                applyCharacterTransform(&haloCtx)
                let haloRect = CGRect(x: -112, y: -124, width: 224, height: 150)
                haloCtx.fill(
                    Path(ellipseIn: haloRect),
                    with: .radialGradient(
                        Self.haloGradient,
                        center: CGPoint(x: 0, y: -62),
                        startRadius: 36,
                        endRadius: 112
                    )
                )
            }

            let bodyShading: GraphicsContext.Shading = isAOD
                ? .color(MoMoPeekColors.aodMatte)
                : .radialGradient(
                    mode == .interrupted ? Self.warmBodyGradient : Self.snowBodyGradient,
                    center: CGPoint(x: -10, y: -42),
                    startRadius: 6,
                    endRadius: 176
                )

            let drawCharacter: (GraphicsContext) -> Void = { base in
                var target = base
                applyCharacterTransform(&target)
                target.fill(MoMoPeekGeometry.baseSkirt, with: bodyShading)
                drawEar(MoMoPeekGeometry.leftEar, pivot: MoMoPeekGeometry.leftEarPivot, angle: leftEarAngle, shading: bodyShading, in: target)
                drawEar(MoMoPeekGeometry.rightEar, pivot: MoMoPeekGeometry.rightEarPivot, angle: rightEarAngle, shading: bodyShading, in: target)
                target.fill(MoMoPeekGeometry.head, with: bodyShading)

                let leftCenter = CGPoint(x: -MoMoPeekGeometry.eyeHalfSpacingX + gazeX, y: MoMoPeekGeometry.eyeBaseY + gazeY)
                let rightCenter = CGPoint(x: MoMoPeekGeometry.eyeHalfSpacingX + gazeX, y: MoMoPeekGeometry.eyeBaseY + gazeY)
                for (center, spec) in [(leftCenter, expression.left), (rightCenter, expression.right)] {
                    let path = MoMoPeekGeometry.eyePath(center: center, spec: spec, blinkScale: blinkScale)
                    let shading: GraphicsContext.Shading = isAOD
                        ? .color(.black)
                        : .radialGradient(Self.eyeGlossGradient, center: CGPoint(x: center.x - 3.5, y: center.y - 7.0), startRadius: 1, endRadius: 24)
                    target.fill(path, with: shading)
                }
            }

            // Composite overlapping silhouette sub-shapes in one layer whenever dimmed (muted/AOD)
            // so ears and skirt never show semi-transparent X-ray overlap seams inside the head.
            if bodyOpacity < 0.999 {
                var composite = context
                composite.opacity = bodyOpacity
                composite.drawLayer { layer in
                    drawCharacter(layer)
                }
            } else {
                drawCharacter(context)
            }

            if animated && !isAOD && !reduceMotion,
               mode != .muted, mode != .interrupted,
               let reaction {
                let rippleElapsed = now - reaction.startedAt
                if rippleElapsed >= -0.05 && rippleElapsed < Self.rippleDuration {
                    let p = max(0.0, rippleElapsed) / Self.rippleDuration
                    let eased = 1.0 - pow(1.0 - p, 3)
                    let diameter = layout.rippleBaseDiameter * (0.72 + (1.48 - 0.72) * eased)
                    let alpha = 0.26 * 0.75 * (1.0 - eased)
                    let originX = reaction.normalizedTapPoint.map { min(0.88, max(0.12, $0.x)) * w } ?? (w * 0.5)
                    let originY = reaction.normalizedTapPoint.map { min(0.84, max(0.18, $0.y)) * h } ?? layout.rippleCenterY
                    let rect = CGRect(
                        x: originX - diameter * 0.5,
                        y: originY - diameter * 0.5,
                        width: diameter,
                        height: diameter
                    )
                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(MoMoPeekColors.charcoal.opacity(alpha)),
                        lineWidth: 1.8
                    )
                }
            }
        }
    }

    private func drawEar(_ path: Path, pivot: CGPoint, angle: Double, shading: GraphicsContext.Shading, in context: GraphicsContext) {
        var ctx = context
        ctx.translateBy(x: pivot.x, y: pivot.y)
        ctx.rotate(by: .degrees(angle))
        ctx.translateBy(x: -pivot.x, y: -pivot.y)
        ctx.fill(path, with: shading)
    }

    private static let haloGradient = Gradient(colors: [Color.white.opacity(0.11), .clear])

    private static let snowBodyGradient = Gradient(stops: [
        .init(color: .white, location: 0.0),
        .init(color: Color(.sRGB, red: 250 / 255, green: 248 / 255, blue: 243 / 255), location: 0.56),
        .init(color: Color(.sRGB, red: 235 / 255, green: 230 / 255, blue: 220 / 255), location: 0.86),
        .init(color: Color(.sRGB, red: 218 / 255, green: 212 / 255, blue: 200 / 255), location: 1.0),
    ])

    private static let warmBodyGradient = Gradient(stops: [
        .init(color: Color(.sRGB, red: 1.0, green: 253 / 255, blue: 248 / 255), location: 0.0),
        .init(color: Color(.sRGB, red: 245 / 255, green: 236 / 255, blue: 224 / 255), location: 0.60),
        .init(color: Color(.sRGB, red: 220 / 255, green: 202 / 255, blue: 179 / 255), location: 1.0),
    ])

    private static let eyeGlossGradient = Gradient(stops: [
        .init(color: Color(.sRGB, red: 41 / 255, green: 38 / 255, blue: 35 / 255), location: 0.0),
        .init(color: Color(.sRGB, red: 20 / 255, green: 19 / 255, blue: 17 / 255), location: 0.45),
        .init(color: Color(.sRGB, red: 9 / 255, green: 8 / 255, blue: 7 / 255), location: 1.0),
    ])
}

/// Compact deep-charcoal waveform nested on MoMo's chin between the two frosted cheek buttons.
struct MoMoCompactWaveformCanvas: View {
    let history: [Float]
    let mode: MoMoPeekMode
    let isRecording: Bool
    var barCount: Int = 11
    let now: TimeInterval
    let animated: Bool

    var body: some View {
        Canvas { context, size in
            guard size.width > 1, size.height > 1 else { return }
            let count = max(5, barCount)
            let barWidth: CGFloat = min(2.6, max(2.0, size.width * 0.028))
            let targetWidth = size.width * 0.88
            let spacing: CGFloat = min(6.0, max(2.2, (targetWidth - CGFloat(count) * barWidth) / CGFloat(count - 1)))
            let totalWidth = CGFloat(count) * barWidth + CGFloat(count - 1) * spacing
            let startX = (size.width - totalWidth) / 2.0
            let midY = size.height / 2.0
            let midIndex = Double(count - 1) / 2.0
            let idleHeight: CGFloat = min(3.0, max(2.3, barWidth + 0.3))
            let activeSpan = max(2.0, Double(size.height - idleHeight))

            let recentPeak = Double(history.suffix(6).max() ?? 0)
            let isVoice = isRecording && recentPeak > 0.02

            for idx in 0..<count {
                let dist = abs(Double(idx) - midIndex) / midIndex
                let bell = 1.0 - dist * dist * 0.72
                let barHeight: CGFloat
                let opacity: Double

                if mode == .muted || !isRecording {
                    barHeight = idleHeight; opacity = 0.34
                } else if isVoice {
                    let sampleIdx = min(history.count - 1, max(0, history.count - count + idx))
                    let sampleVal = history.isEmpty ? 0.0 : Double(history[sampleIdx])
                    let energy = max(recentPeak * 0.75, sampleVal)
                    let phase = animated ? (sin(now * 8.4 + Double(idx) * 0.78) * 0.5 + 0.5) : 0.65
                    barHeight = CGFloat(min(Double(size.height), Double(idleHeight) + energy * bell * activeSpan * (0.35 + phase * 0.65)))
                    opacity = min(1.0, 0.45 + energy * bell * 0.55)
                } else {
                    barHeight = idleHeight; opacity = 0.42
                }

                let rect = CGRect(x: startX + CGFloat(idx) * (barWidth + spacing), y: midY - barHeight / 2.0, width: barWidth, height: barHeight)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2.0), with: .color(MoMoPeekColors.charcoal.opacity(opacity)))
            }
        }
    }
}

enum MoMoPeekColors {
    static let amber = Color(.sRGB, red: 217 / 255, green: 160 / 255, blue: 91 / 255)
    static let amberInk = Color(.sRGB, red: 176 / 255, green: 116 / 255, blue: 42 / 255)
    static let charcoal = Color(.sRGB, red: 28 / 255, green: 25 / 255, blue: 22 / 255)
    static let aodMatte = Color(.sRGB, red: 61 / 255, green: 57 / 255, blue: 51 / 255)
    static let coral = Color(.sRGB, red: 214 / 255, green: 78 / 255, blue: 66 / 255)
    static let cream = Color(.sRGB, red: 250 / 255, green: 247 / 255, blue: 241 / 255)
    static let frosted = Color(.sRGB, red: 145 / 255, green: 140 / 255, blue: 132 / 255)
}

/// Analytic silhouette geometry matching `MoMoWatchMarkSolid.svg` in canonical `(-150, -168, 300, 300)` space
/// to within <0.08 pt on Apple Watch, replacing 638 auto-traced SVG segments with zero runtime parsing.
private enum MoMoPeekGeometry {
    static let headWidth: CGFloat = 188.22
    static let leftEarPivot = CGPoint(x: -39, y: -67)
    static let rightEarPivot = CGPoint(x: 30, y: -61)
    static let eyeBaseY: CGFloat = -4.0
    static let eyeHalfSpacingX: CGFloat = 30.5

    static let baseSkirt: Path = {
        var path = Path(roundedRect: CGRect(x: -94, y: 6, width: 188, height: 160), cornerRadius: 32)
        // Extra lower-flank flare below the cheek equator prevents edge notches or corner slivers during head tilts.
        path.addRoundedRect(in: CGRect(x: -112, y: 20, width: 224, height: 162), cornerSize: CGSize(width: 16, height: 16))
        return path
    }()
    static let leftEar = rotatedCapsule(center: CGPoint(x: -38.95, y: -66.91), size: CGSize(width: 53.94, height: 95.87), degrees: -7.0)
    static let rightEar = rotatedCapsule(center: CGPoint(x: 29.96, y: -60.93), size: CGSize(width: 53.94, height: 71.91), degrees: 8.0)
    static let head = superellipse(rx: 94.11, ry: 78.08, exponent: 3.36, samples: 64)

    static func eyePath(center: CGPoint, spec: MoMoEyeSpec, blinkScale: Double) -> Path {
        let h = max(4.2, spec.height * blinkScale), w = spec.width, hw = w / 2, hh = h / 2
        let r = min(hw, hh)
        if abs(spec.bend) < 0.01 && abs(spec.tilt) < 0.01 {
            let rect = CGRect(x: Double(center.x) + spec.offsetX - hw, y: Double(center.y) + spec.offsetY - hh, width: w, height: h)
            return Path(roundedRect: rect, cornerRadius: r)
        }
        let rad = spec.tilt * .pi / 180.0, cosA = cos(rad), sinA = sin(rad), safeHW = max(1.0, hw)
        let ix = hw - r, iy = hh - r
        let stepsPerSegment = 6
        var path = Path()
        for i in 0..<(8 * stepsPerSegment) {
            let seg = i / stepsPerSegment, t = Double(i % stepsPerSegment) / Double(stepsPerSegment)
            let x: Double
            var y: Double
            if seg % 2 == 0 {
                let c = seg / 2, theta = (Double(c) + t) * .pi / 2.0
                x = (c == 0 || c == 3 ? ix : -ix) + r * cos(theta)
                y = (c < 2 ? iy : -iy) + r * sin(theta)
            } else if seg == 1 { x = ix * (1 - 2 * t); y = hh }
            else if seg == 3 { x = -hw; y = iy * (1 - 2 * t) }
            else if seg == 5 { x = ix * (2 * t - 1); y = -hh }
            else { x = hw; y = iy * (2 * t - 1) }
            let nx = x / safeHW
            y += spec.bend * (1 - nx * nx)
            let pt = CGPoint(x: Double(center.x) + spec.offsetX + x * cosA - y * sinA,
                             y: Double(center.y) + spec.offsetY + x * sinA + y * cosA)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }

    private static func rotatedCapsule(center: CGPoint, size: CGSize, degrees: Double) -> Path {
        let local = Path(roundedRect: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height),
                         cornerRadius: min(size.width, size.height) / 2)
        let transform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: degrees * .pi / 180.0)
        return local.applying(transform)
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

private struct MoMoEyeSpec: Equatable, Sendable {
    var width: Double, height: Double, bend: Double, tilt: Double, offsetX: Double, offsetY: Double

    var mirrored: Self {
        Self(width: width, height: height, bend: bend, tilt: -tilt, offsetX: -offsetX, offsetY: offsetY)
    }

    static func lerp(_ a: Self, _ b: Self, t: Double) -> Self {
        let k = min(1, max(0, t))
        return Self(
            width: a.width + (b.width - a.width) * k, height: a.height + (b.height - a.height) * k,
            bend: a.bend + (b.bend - a.bend) * k, tilt: a.tilt + (b.tilt - a.tilt) * k,
            offsetX: a.offsetX + (b.offsetX - a.offsetX) * k, offsetY: a.offsetY + (b.offsetY - a.offsetY) * k
        )
    }
}

private struct MoMoExpression: Sendable {
    var left: MoMoEyeSpec, right: MoMoEyeSpec, headTilt: Double

    var mirrored: Self {
        Self(left: right.mirrored, right: left.mirrored, headTilt: -headTilt)
    }

    static let idle = Self(left: .init(width: 17, height: 29, bend: 0, tilt: 0, offsetX: 0, offsetY: 0),
                           right: .init(width: 17, height: 29, bend: 0, tilt: 0, offsetX: 0, offsetY: 0), headTilt: 0)
    static let listening = Self(left: .init(width: 18.5, height: 31, bend: -1, tilt: -2.5, offsetX: 0, offsetY: -1),
                                right: .init(width: 18.5, height: 31, bend: -1, tilt: 2.5, offsetX: 0, offsetY: -1), headTilt: -1.8)
    static let voice = Self(left: .init(width: 20.5, height: 34, bend: -1.5, tilt: -4, offsetX: 1.5, offsetY: -2.5),
                            right: .init(width: 19.5, height: 32, bend: -1.5, tilt: 3.5, offsetX: 1.5, offsetY: -2), headTilt: -3.2)
    static let muted = Self(left: .init(width: 22, height: 5.2, bend: 5.5, tilt: 4, offsetX: 0, offsetY: 3),
                            right: .init(width: 22, height: 5.2, bend: 5.5, tilt: -4, offsetX: 0, offsetY: 3), headTilt: -1)
    static let winkLeft = Self(left: .init(width: 28, height: 6.4, bend: -8.5, tilt: -7, offsetX: 0, offsetY: 0),
                               right: .init(width: 20.5, height: 34, bend: 0, tilt: 5, offsetX: 1, offsetY: -2), headTilt: 0)
    static let happySquint = Self(left: .init(width: 27, height: 6.2, bend: -10.5, tilt: -4, offsetX: 0, offsetY: -1),
                                  right: .init(width: 27, height: 6.2, bend: -10.5, tilt: 4, offsetX: 0, offsetY: -1), headTilt: 0)
    static let perked = Self(left: .init(width: 20, height: 34.5, bend: -1.5, tilt: -3, offsetX: 0, offsetY: -2),
                             right: .init(width: 20, height: 34.5, bend: -1.5, tilt: 3, offsetX: 0, offsetY: -2), headTilt: 0)
    static let curiousLeft = Self(left: .init(width: 21.5, height: 35, bend: -1, tilt: -4, offsetX: -1, offsetY: -2),
                                  right: .init(width: 17.5, height: 26.5, bend: 0, tilt: 5, offsetX: 1, offsetY: 1), headTilt: 0)
    static let boingSquish = Self(left: .init(width: 24, height: 14, bend: -5, tilt: -4, offsetX: 0, offsetY: 2),
                                  right: .init(width: 24, height: 14, bend: -5, tilt: 4, offsetX: 0, offsetY: 2), headTilt: 0)
    static let interrupted = Self(left: .init(width: 21, height: 28, bend: 1, tilt: 13, offsetX: -2, offsetY: 2),
                                  right: .init(width: 20, height: 15, bend: 1, tilt: -13, offsetX: 2, offsetY: -2), headTilt: 4.8)
    static let aod = Self(left: .init(width: 24, height: 4.5, bend: 7.5, tilt: 0, offsetX: 0, offsetY: 2),
                          right: .init(width: 24, height: 4.5, bend: 7.5, tilt: 0, offsetX: 0, offsetY: 2), headTilt: 0)

    static func forMode(_ mode: MoMoPeekMode) -> Self {
        switch mode {
        case .idle: .idle
        case .listening: .listening
        case .muted: .muted
        case .interrupted: .interrupted
        case .aod: .aod
        }
    }

    static func lerp(_ a: Self, _ b: Self, t: Double) -> Self {
        let k = min(1, max(0, t))
        return Self(left: .lerp(a.left, b.left, t: k), right: .lerp(a.right, b.right, t: k),
                    headTilt: a.headTilt + (b.headTilt - a.headTilt) * k)
    }
}

/// Pure, allocation-free physics evaluator for MoMo's five tactile tap reactions at 60 Hz.
private struct MoMoReactionMotion {
    let expression: MoMoExpression
    let expressionBlend: Double
    let headTiltDelta: Double
    let liftUnits: Double
    let scaleY: Double
    let leftEarAngle: Double
    let rightEarAngle: Double
    let gazeX: Double
    let gazeY: Double

    static func evaluate(event: MoMoReactionEvent, progress p: Double) -> Self {
        let env = sin(p * .pi)
        let tapSide = event.normalizedTapPoint.map { min(1.0, max(-1.0, (Double($0.x) - 0.5) * 2.0)) } ?? 0.0

        func spring(_ u: Double, freq: Double, decay: Double) -> Double {
            guard u > 0, u < 1 else { return 0 }
            return exp(-decay * u) * sin(u * freq * .pi) * (1.0 - u)
        }

        switch event.kind {
        case .wink:
            let winkRight = tapSide > 0.22
            let squish = -sin(min(1.0, p / 0.16) * .pi) * 0.055
            let bounce = spring((p - 0.10) / 0.90, freq: 2.0, decay: 3.2)
            let blend = min(1.0, sin(min(1.0, p * 1.12) * .pi) * 1.65)
            return Self(
                expression: winkRight ? MoMoExpression.winkLeft.mirrored : .winkLeft,
                expressionBlend: blend,
                headTiltDelta: (winkRight ? -4.2 : 3.2) * env,
                liftUnits: squish * 38.0 + max(0.0, bounce) * 4.5,
                scaleY: 1.0 + squish + bounce * 0.055,
                leftEarAngle: -6.0 * env - bounce * 3.5,
                rightEarAngle: 4.5 * env + bounce * 3.0,
                gazeX: tapSide * 2.2 * env,
                gazeY: -1.5 * env
            )

        case .happySquint:
            let hop = abs(sin(p * .pi * 2.0)) * (1.0 - p * 0.36)
            let blend = min(1.0, env * 1.85)
            return Self(
                expression: .happySquint,
                expressionBlend: blend,
                // First hop tilts slightly left so MoMo's taller left ear clears the centered system clock.
                headTiltDelta: -sin(p * .pi * 2.0) * 3.0 * env,
                liftUnits: hop * 3.8,
                scaleY: 1.0 + (hop - 0.35) * 0.048 * env,
                leftEarAngle: -7.0 * hop,
                rightEarAngle: 6.8 * hop,
                gazeX: 0,
                gazeY: -1.0 * env
            )

        case .earWiggle:
            let wave = sin(p * .pi * 4.0) * env
            return Self(
                expression: .perked,
                expressionBlend: min(1.0, env * 1.5),
                headTiltDelta: -sin(p * .pi * 3.0) * 3.4 * env,
                liftUnits: 1.4 * env,
                scaleY: 1.0 + 0.018 * abs(wave),
                leftEarAngle: -11.5 * wave - 2.5 * env,
                rightEarAngle: 12.0 * wave + 3.0 * env,
                gazeX: -wave * 2.0,
                gazeY: -3.0 * env
            )

        case .curiousTilt:
            let dir: Double = abs(tapSide) > 0.15 ? (tapSide > 0 ? 1.0 : -1.0) : (event.id.isMultiple(of: 2) ? 1.0 : -1.0)
            let hold = min(1.0, env * 1.48)
            return Self(
                expression: dir < 0 ? .curiousLeft : MoMoExpression.curiousLeft.mirrored,
                expressionBlend: hold,
                headTiltDelta: dir * (dir > 0 ? 5.6 : 6.8) * hold,
                liftUnits: (dir > 0 ? 0.2 : 2.0) * hold,
                scaleY: 1.0 + 0.015 * hold,
                // When tilting clockwise (dir > 0), droop the tall left ear slightly outward to clear the clock.
                leftEarAngle: (dir < 0 ? -9.5 : -5.5) * hold,
                rightEarAngle: (dir < 0 ? -4.0 : 9.5) * hold,
                gazeX: dir * 4.5 * hold,
                gazeY: -2.0 * hold
            )

        case .boing:
            let squash = -sin(min(1.0, p / 0.18) * .pi) * 0.115
            let jiggle = spring((p - 0.12) / 0.88, freq: 3.0, decay: 3.6)
            let earLag = spring((p - 0.19) / 0.81, freq: 3.0, decay: 3.2)
            let squishBlend = p < 0.28 ? sin((p / 0.28) * .pi) : 0.0
            return Self(
                expression: .boingSquish,
                expressionBlend: squishBlend,
                headTiltDelta: tapSide * 1.8 * jiggle,
                liftUnits: squash * 38.0 + jiggle * 2.8,
                scaleY: 1.0 + squash + jiggle * 0.068,
                leftEarAngle: squash * 62.0 - earLag * 10.5,
                rightEarAngle: -squash * 56.0 + earLag * 10.0,
                gazeX: 0,
                gazeY: -squash * 18.0
            )
        }
    }
}

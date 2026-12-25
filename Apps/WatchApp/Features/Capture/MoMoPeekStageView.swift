import SwiftUI
import MoMoContracts

/// Phase-only visual state for Scheme S ("满屏探头") on Apple Watch.
/// Live speech intensity smoothly modulates `.listening` inside `MoMoPeekCanvas` without mode churn.
enum MoMoPeekMode: Equatable, Sendable {
    case idle, listening, muted, syncing, interrupted, aod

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
        case .idle: 10.0 / 280.0
        case .listening, .syncing, .interrupted: 0.0
        }
    }
}

enum MoMoTapReaction: Equatable, Sendable { case wink, settled }

struct MoMoReactionEvent: Equatable, Sendable {
    let kind: MoMoTapReaction
    let startedAt: TimeInterval
    let id: UInt64
    var duration: TimeInterval { kind == .settled ? 1.45 : 0.72 }
}

struct MoMoChinWaveform {
    let caption: String
    let captionColor: Color
    let captionSize: CGFloat
    let sideInset: CGFloat
    let bottomInset: CGFloat
    let minHeight: CGFloat
}

/// Full-bleed peeking MoMo companion canvas with independent ear perk, expressive procedural eyes,
/// dynamic vertical sink on pause/idle/AOD, top-sky amber sync aura, haptic tap ripple, and a
/// single unified 20 Hz `TimelineView` shared with the chin 11-bar waveform.
struct MoMoPeekStageView: View {
    let mode: MoMoPeekMode
    let meter: CaptureMeter
    let isRecording: Bool
    let isPresented: Bool
    let reaction: MoMoReactionEvent?
    let chinWaveform: MoMoChinWaveform?

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var visible = false
    @State private var previousMode: MoMoPeekMode = .idle
    @State private var modeChangedAt: TimeInterval = 0
    @State private var modeTransitionToken: UInt64 = 0
    @State private var isTransitioning = false
    @State private var isReacting = false
    @State private var isBlinking = false
    @State private var blinkStartedAt: TimeInterval = -10

    private var effectiveMode: MoMoPeekMode { isLuminanceReduced ? .aod : mode }
    private var showsSkyGlow: Bool { !isLuminanceReduced && (effectiveMode == .syncing || effectiveMode == .interrupted) }
    private var canAnimateTransitions: Bool {
        visible && isPresented && scenePhase == .active && !isLuminanceReduced && !reduceMotion
    }
    private var allowsBlink: Bool {
        canAnimateTransitions && (effectiveMode == .listening || effectiveMode == .syncing)
    }

    private var shouldAnimate: Bool {
        guard canAnimateTransitions else { return false }
        if isRecording && meter.hasSignal { return true }
        if effectiveMode == .syncing { return true }
        return isTransitioning || isReacting || isBlinking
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
                            endRadius: 96
                        )
                    )
                    .frame(width: 210, height: 105)
                    .offset(y: 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }

            TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !shouldAnimate)) { _ in
                let now = ProcessInfo.processInfo.systemUptime
                let history = (isRecording && !isLuminanceReduced)
                    ? (shouldAnimate ? meter.displayHistory(at: now) : meter.history)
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
                        VStack(spacing: 2) {
                            MoMoCompactWaveformCanvas(
                                history: history,
                                mode: effectiveMode,
                                isRecording: isRecording,
                                now: now,
                                animated: shouldAnimate
                            )
                            .frame(height: 18)
                            .accessibilityHidden(true)
                            MoMoCaptionText(
                                text: chinWaveform.caption,
                                color: chinWaveform.captionColor,
                                size: chinWaveform.captionSize
                            )
                        }
                        .frame(maxWidth: .infinity, minHeight: chinWaveform.minHeight)
                        .padding(.horizontal, chinWaveform.sideInset)
                        .padding(.bottom, chinWaveform.bottomInset)
                        .allowsHitTesting(false)
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: showsSkyGlow)
        .onAppear {
            visible = true
            previousMode = effectiveMode
            modeChangedAt = ProcessInfo.processInfo.systemUptime - 1.0
        }
        .onDisappear {
            visible = false
            isTransitioning = false
            isReacting = false
            isBlinking = false
        }
        .onChange(of: effectiveMode) { oldValue, newValue in
            if canAnimateTransitions {
                previousMode = oldValue
                modeChangedAt = ProcessInfo.processInfo.systemUptime
                isTransitioning = true
                modeTransitionToken &+= 1
            } else {
                previousMode = newValue
                modeChangedAt = ProcessInfo.processInfo.systemUptime - 1.0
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
            guard let reaction, canAnimateTransitions else {
                isReacting = false
                return
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - reaction.startedAt
            let remaining = reaction.duration - elapsed
            guard elapsed >= 0, remaining > 0.05 else {
                isReacting = false
                return
            }
            isReacting = true
            try? await Task.sleep(for: .milliseconds(Int((remaining * 1_000).rounded(.up)) + 40))
            guard !Task.isCancelled else { return }
            isReacting = false
        }
        .task(id: allowsBlink) {
            isBlinking = false
            guard allowsBlink else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(4_200))
                    guard !Task.isCancelled, allowsBlink else { break }
                    blinkStartedAt = ProcessInfo.processInfo.systemUptime
                    isBlinking = true
                    try await Task.sleep(for: .milliseconds(240))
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

            // Scale head width to ~109% of watch screen width for the signature full-bleed cheek peek.
            let unitScale = (w * 1.09) / MoMoPeekGeometry.headWidth
            let rawT = min(1.0, max(0.0, (now - modeChangedAt) / 0.38))
            let t = (reduceMotion || isAOD || !animated) ? 1.0 : 1.0 - pow(1.0 - rawT, 3)

            let activeReaction: (kind: MoMoTapReaction, progress: Double)? = {
                guard animated, !isAOD, !reduceMotion, let reaction else { return nil }
                let elapsed = now - reaction.startedAt
                guard elapsed >= 0, elapsed < reaction.duration else { return nil }
                return (reaction.kind, elapsed / reaction.duration)
            }()

            let fromPreset = MoMoExpression.forMode(previousMode)
            var toPreset = MoMoExpression.forMode(mode)
            let voiceWeight = (mode == .listening && !isAOD) ? min(1.0, max(0.0, (audioEnergy - 0.03) / 0.28)) : 0.0
            if voiceWeight > 0 {
                toPreset = MoMoExpression.lerp(toPreset, .voice, t: voiceWeight)
            }
            var expression = MoMoExpression.lerp(fromPreset, toPreset, t: t)

            if let activeReaction {
                let target: MoMoExpression = activeReaction.kind == .settled ? .settled : .wink
                let blend = min(1.0, sin(min(1.0, activeReaction.progress * 1.15) * .pi) * 1.6)
                expression = MoMoExpression.lerp(expression, target, t: blend)
            }

            let sinkOffset = (previousMode.sinkFraction + (mode.sinkFraction - previousMode.sinkFraction) * t) * h
            var liftUnits = 0.0, scaleY = 1.0, earPerk = 0.0, gazeX = 0.0, gazeY = 0.0

            if animated && !isAOD && !reduceMotion {
                if let activeReaction {
                    let p = activeReaction.progress
                    let isWink = activeReaction.kind == .wink
                    liftUnits = sin(min(1.0, p * (isWink ? 1.0 : 1.4)) * .pi) * (isWink ? 8.0 : 7.0)
                    scaleY = 1.0 + sin(p * .pi * 2.0) * (isWink ? 0.04 : 0.035)
                    earPerk = sin(min(1.0, p * (isWink ? 1.0 : 1.2)) * .pi) * (isWink ? 6.0 : 4.5)
                } else if voiceWeight > 0 {
                    expression.headTilt += (sin(now * 1.05) * 2.4 - audioEnergy * 1.8) * voiceWeight
                    liftUnits = (sin(now * 1.9) * 1.8 + audioEnergy * 4.4) * voiceWeight
                    scaleY = 1.0 + audioEnergy * 0.026 * voiceWeight
                    earPerk = audioEnergy * 5.8
                    gazeX = sin(now * 0.9) * 3.2 * voiceWeight
                    gazeY = -audioEnergy * 2.0
                } else if mode == .syncing {
                    expression.headTilt += sin(now * 0.65) * 1.8 * t
                    liftUnits = sin(now * 1.2) * 2.0 * t
                    scaleY = 1.0 + sin(now * 1.2) * 0.012 * t
                    earPerk = sin(now * 0.65) * 1.8 * t
                    gazeX = sin(now * 0.45) * 1.8 * t
                }
            }
            let scaleX = 1.0 + (1.0 - scaleY) * 0.52

            let blinkScale: Double = {
                guard animated, !isAOD, !reduceMotion, mode != .muted, activeReaction == nil else { return 1.0 }
                let dt = now - blinkStartedAt
                if dt >= 0 && dt < 0.09 { return 1.0 - (dt / 0.09) * 0.86 }
                if dt >= 0.09 && dt < 0.19 { return 0.14 + ((dt - 0.09) / 0.10) * 0.86 }
                return 1.0
            }()

            let bodyOpacity = previousMode.bodyOpacity + (mode.bodyOpacity - previousMode.bodyOpacity) * t
            // Anchor head at 62.5% height so top ~25-27% stays pure black sky for clock & ••• menu.
            let applyCharacterTransform: (inout GraphicsContext) -> Void = { target in
                target.translateBy(x: w * 0.5, y: h * 0.625 + sinkOffset)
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
                        Gradient(colors: [Color.white.opacity(0.11), .clear]),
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
                drawEar(MoMoPeekGeometry.leftEar, pivot: MoMoPeekGeometry.leftEarPivot, angle: -earPerk, shading: bodyShading, in: target)
                drawEar(MoMoPeekGeometry.rightEar, pivot: MoMoPeekGeometry.rightEarPivot, angle: earPerk * 0.85, shading: bodyShading, in: target)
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

            if animated && !isAOD && !reduceMotion, let reaction {
                let rippleElapsed = now - reaction.startedAt
                if rippleElapsed >= 0 && rippleElapsed < Self.rippleDuration {
                    let p = rippleElapsed / Self.rippleDuration
                    let eased = 1.0 - pow(1.0 - p, 3)
                    let diameter = 112.0 * (0.72 + (1.48 - 0.72) * eased)
                    let alpha = 0.26 * 0.75 * (1.0 - eased)
                    let rect = CGRect(
                        x: w * 0.5 - diameter * 0.5,
                        y: h * 0.5 + 12.0 - diameter * 0.5,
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

/// Compact 11-bar deep charcoal waveform nested on MoMo's chin between the two frosted cheek buttons.
struct MoMoCompactWaveformCanvas: View {
    let history: [Float]
    let mode: MoMoPeekMode
    let isRecording: Bool
    let now: TimeInterval
    let animated: Bool

    private static let barCount = 11

    var body: some View {
        Canvas { context, size in
            let count = Self.barCount
            let barWidth: CGFloat = min(2.8, max(2.0, size.width / 22.0))
            let spacing: CGFloat = min(6.2, max(2.0, (size.width - CGFloat(count) * barWidth) / CGFloat(count - 1)))
            let totalWidth = CGFloat(count) * barWidth + CGFloat(count - 1) * spacing
            let startX = (size.width - totalWidth) / 2.0
            let midY = size.height / 2.0
            let midIndex = Double(count - 1) / 2.0

            let recentPeak = Double(history.suffix(6).max() ?? 0)
            let isVoice = isRecording && recentPeak > 0.02
            let baseColor: Color = (mode == .syncing) ? MoMoPeekColors.syncInk : MoMoPeekColors.charcoal

            for idx in 0..<count {
                let dist = abs(Double(idx) - midIndex) / midIndex
                let bell = 1.0 - dist * dist * 0.72
                let barHeight: CGFloat
                let opacity: Double

                if mode == .muted || !isRecording {
                    barHeight = 3.0; opacity = 0.34
                } else if isVoice {
                    let sampleIdx = min(history.count - 1, max(0, history.count - count + idx))
                    let sampleVal = history.isEmpty ? 0.0 : Double(history[sampleIdx])
                    let energy = max(recentPeak * 0.75, sampleVal)
                    let phase = animated ? (sin(now * 8.4 + Double(idx) * 0.78) * 0.5 + 0.5) : 0.65
                    barHeight = CGFloat(min(Double(size.height), 3.0 + energy * bell * (5.0 + phase * 11.5)))
                    opacity = min(1.0, 0.45 + energy * bell * 0.55)
                } else if mode == .syncing {
                    let phase = animated ? (sin(now * 3.2 - Double(idx) * 0.45) * 0.5 + 0.5) : 0.5
                    barHeight = CGFloat(3.0 + bell * (2.0 + phase * 4.5))
                    opacity = 0.78
                } else {
                    barHeight = 3.0; opacity = 0.42
                }

                let rect = CGRect(x: startX + CGFloat(idx) * (barWidth + spacing), y: midY - barHeight / 2.0, width: barWidth, height: barHeight)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2.0), with: .color(baseColor.opacity(opacity)))
            }
        }
    }
}

enum MoMoPeekColors {
    static let amber = Color(.sRGB, red: 217 / 255, green: 160 / 255, blue: 91 / 255)
    static let syncInk = Color(.sRGB, red: 176 / 255, green: 116 / 255, blue: 42 / 255)
    static let charcoal = Color(.sRGB, red: 28 / 255, green: 25 / 255, blue: 22 / 255)
    static let aodMatte = Color(.sRGB, red: 61 / 255, green: 57 / 255, blue: 51 / 255)
    static let settledGreen = Color(.sRGB, red: 45 / 255, green: 122 / 255, blue: 66 / 255)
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

    static let baseSkirt = Path(roundedRect: CGRect(x: -94, y: 6, width: 188, height: 160), cornerRadius: 32)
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
        var path = Path()
        for i in 0..<32 {
            let seg = i / 4, t = Double(i % 4) / 4.0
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

    static let idle = Self(left: .init(width: 17, height: 29, bend: 0, tilt: 0, offsetX: 0, offsetY: 0),
                           right: .init(width: 17, height: 29, bend: 0, tilt: 0, offsetX: 0, offsetY: 0), headTilt: 0)
    static let listening = Self(left: .init(width: 18.5, height: 31, bend: -1, tilt: -2.5, offsetX: 0, offsetY: -1),
                                right: .init(width: 18.5, height: 31, bend: -1, tilt: 2.5, offsetX: 0, offsetY: -1), headTilt: -1.8)
    static let voice = Self(left: .init(width: 20.5, height: 34, bend: -1.5, tilt: -4, offsetX: 1.5, offsetY: -2.5),
                            right: .init(width: 19.5, height: 32, bend: -1.5, tilt: 3.5, offsetX: 1.5, offsetY: -2), headTilt: -3.2)
    static let muted = Self(left: .init(width: 22, height: 5.2, bend: 5.5, tilt: 4, offsetX: 0, offsetY: 3),
                            right: .init(width: 22, height: 5.2, bend: 5.5, tilt: -4, offsetX: 0, offsetY: 3), headTilt: -1)
    static let syncing = Self(left: .init(width: 19, height: 28, bend: -1, tilt: -2, offsetX: 0, offsetY: -2),
                              right: .init(width: 19, height: 28, bend: -1, tilt: 2, offsetX: 0, offsetY: -2), headTilt: 1.6)
    static let settled = Self(left: .init(width: 29, height: 6.8, bend: -10, tilt: -4, offsetX: 0, offsetY: 0),
                              right: .init(width: 29, height: 6.8, bend: -10, tilt: 4, offsetX: 0, offsetY: 0), headTilt: 2.5)
    static let wink = Self(left: .init(width: 28, height: 6.4, bend: -8.5, tilt: -7, offsetX: 0, offsetY: 0),
                           right: .init(width: 20.5, height: 34, bend: 0, tilt: 5, offsetX: 1, offsetY: -2), headTilt: 4)
    static let interrupted = Self(left: .init(width: 21, height: 28, bend: 1, tilt: 13, offsetX: -2, offsetY: 2),
                                  right: .init(width: 20, height: 15, bend: 1, tilt: -13, offsetX: 2, offsetY: -2), headTilt: 4.8)
    static let aod = Self(left: .init(width: 24, height: 4.5, bend: 7.5, tilt: 0, offsetX: 0, offsetY: 2),
                          right: .init(width: 24, height: 4.5, bend: 7.5, tilt: 0, offsetX: 0, offsetY: 2), headTilt: 0)

    static func forMode(_ mode: MoMoPeekMode) -> Self {
        switch mode {
        case .idle: .idle
        case .listening: .listening
        case .muted: .muted
        case .syncing: .syncing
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

import SwiftUI
import MoMoContracts

/// Visual listening state for Scheme S ("满屏探头") on Apple Watch.
enum MoMoPeekMode: Equatable, Sendable {
    case idle
    case listening
    case voice
    case muted
    case syncing
    case interrupted
    case aod
}

enum MoMoTapReaction: Equatable, Sendable {
    case wink
    case settled
}

/// Full-bleed peeking MoMo companion canvas with independent ear perk, expressive procedural eyes,
/// dynamic vertical sink on pause/idle/AOD, top-sky amber sync aura, and haptic tap ripple.
struct MoMoPeekStageView: View {
    let mode: MoMoPeekMode
    let meter: CaptureMeter
    let isRecording: Bool
    let reaction: MoMoTapReaction?
    let reactionStartedAt: TimeInterval
    let reactionID: UInt64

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
    @State private var rippleScale: CGFloat = 0.72
    @State private var rippleOpacity: Double = 0.0

    private var effectiveMode: MoMoPeekMode {
        isLuminanceReduced ? .aod : mode
    }

    private var showsSkyGlow: Bool {
        !isLuminanceReduced && (effectiveMode == .syncing || effectiveMode == .interrupted)
    }

    private var isWarmSurface: Bool {
        !isLuminanceReduced && effectiveMode == .interrupted
    }

    private var bodyOpacity: Double {
        switch effectiveMode {
        case .aod: 0.45
        case .muted: 0.92
        default: 1.0
        }
    }

    private var allowsBlink: Bool {
        !isLuminanceReduced && !reduceMotion && scenePhase == .active
            && (effectiveMode == .idle || effectiveMode == .listening || effectiveMode == .voice || effectiveMode == .syncing || effectiveMode == .interrupted)
    }

    private var shouldAnimate: Bool {
        guard visible, scenePhase == .active, !isLuminanceReduced, !reduceMotion else { return false }
        if isRecording && meter.history.contains(where: { $0 > 0.02 }) { return true }
        if effectiveMode == .syncing { return true }
        return isTransitioning || isReacting || isBlinking
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Top sky warm amber aura during syncing or interrupted recovery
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
                    .transition(.opacity)
            }

            TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !shouldAnimate)) { _ in
                let sampleTime = ProcessInfo.processInfo.systemUptime
                let energy = computeAudioEnergy(at: sampleTime, animated: shouldAnimate)
                MoMoPeekCanvas(
                    mode: effectiveMode,
                    previousMode: previousMode,
                    modeChangedAt: modeChangedAt,
                    reaction: reaction,
                    reactionStartedAt: reactionStartedAt,
                    blinkStartedAt: blinkStartedAt,
                    audioEnergy: energy,
                    bodyOpacity: bodyOpacity,
                    isWarmSurface: isWarmSurface,
                    isAOD: isLuminanceReduced,
                    reduceMotion: reduceMotion,
                    now: sampleTime
                )
            }
            .ignoresSafeArea()

            // Subtle dark tactile ripple on MoMo's bright cheek when tapped
            if !isLuminanceReduced && !reduceMotion && rippleOpacity > 0.001 {
                Circle()
                    .strokeBorder(MoMoPeekColors.rippleStroke, lineWidth: 1.8)
                    .frame(width: 112, height: 112)
                    .scaleEffect(rippleScale)
                    .opacity(rippleOpacity)
                    .offset(y: 12)
                    .allowsHitTesting(false)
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
        .onChange(of: effectiveMode) { oldValue, _ in
            previousMode = oldValue
            modeChangedAt = ProcessInfo.processInfo.systemUptime
            if !reduceMotion && !isLuminanceReduced {
                isTransitioning = true
                modeTransitionToken &+= 1
            } else {
                isTransitioning = false
            }
        }
        .task(id: modeTransitionToken) {
            guard isTransitioning else { return }
            try? await Task.sleep(for: .milliseconds(460))
            guard !Task.isCancelled else { return }
            isTransitioning = false
        }
        .task(id: reactionID) {
            guard reactionID > 0, let reaction, !isLuminanceReduced, !reduceMotion else {
                isReacting = false
                return
            }
            isReacting = true
            rippleScale = 0.72
            rippleOpacity = 0.75
            withAnimation(.easeOut(duration: 0.52)) {
                rippleScale = 1.48
                rippleOpacity = 0.0
            }
            let durationMs = reaction == .settled ? 1_500 : 760
            try? await Task.sleep(for: .milliseconds(durationMs))
            guard !Task.isCancelled else { return }
            isReacting = false
        }
        .task(id: blinkLoopKey) {
            isBlinking = false
            guard allowsBlink else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(4_200))
                    guard !Task.isCancelled, allowsBlink else {
                        isBlinking = false
                        return
                    }
                    blinkStartedAt = ProcessInfo.processInfo.systemUptime
                    isBlinking = true
                    try await Task.sleep(for: .milliseconds(240))
                    isBlinking = false
                } catch {
                    isBlinking = false
                    return
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var blinkLoopKey: String {
        "\(effectiveMode)-\(allowsBlink)-\(visible)"
    }

    private func computeAudioEnergy(at uptime: TimeInterval, animated: Bool) -> Double {
        guard isRecording, !isLuminanceReduced else { return 0 }
        let samples = animated ? meter.displayHistory(at: uptime) : meter.history
        guard !samples.isEmpty else { return 0 }
        let recent = samples.suffix(6)
        let recentPeak = recent.max().map(Double.init) ?? 0
        let recentAvg = recent.reduce(0.0) { $0 + Double($1) } / Double(recent.count)
        let tailEnergy = min(1.0, recentPeak * 0.72 + recentAvg * 0.45)
        if tailEnergy > 0.02 { return tailEnergy }
        // Support static simulator showcase snapshots where peak sits near the center columns.
        let overallPeak = samples.max().map(Double.init) ?? 0
        return overallPeak > 0.02 ? overallPeak * 0.85 : 0
    }
}

private struct MoMoPeekCanvas: View {
    let mode: MoMoPeekMode
    let previousMode: MoMoPeekMode
    let modeChangedAt: TimeInterval
    let reaction: MoMoTapReaction?
    let reactionStartedAt: TimeInterval
    let blinkStartedAt: TimeInterval
    let audioEnergy: Double
    let bodyOpacity: Double
    let isWarmSurface: Bool
    let isAOD: Bool
    let reduceMotion: Bool
    let now: TimeInterval

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            guard w > 1, h > 1 else { return }

            // Scale head width to ~109% of watch screen width for the signature full-bleed cheek peek.
            let unitScale = (w * 1.09) / MoMoPeekGeometry.headWidth
            let transitionProgress: Double = reduceMotion ? 1.0 : easeOutCubic(min(1.0, max(0.0, (now - modeChangedAt) / 0.38)))

            // Active reaction override (tap wink or sync-settled crescent smile)
            let activeReaction: (type: MoMoTapReaction, progress: Double)? = {
                guard !isAOD, let reaction else { return nil }
                let duration: TimeInterval = reaction == .settled ? 1.45 : 0.72
                let elapsed = now - reactionStartedAt
                guard elapsed >= 0, elapsed < duration else { return nil }
                return (reaction, elapsed / duration)
            }()

            let resolvedMode: MoMoPeekMode = {
                if mode == .listening && audioEnergy > 0.06 { return .voice }
                return mode
            }()

            let baseFromPreset = MoMoExpressionPreset.forMode(previousMode)
            let baseToPreset = MoMoExpressionPreset.forMode(resolvedMode)
            var leftEye = MoMoEyeSpec.lerp(baseFromPreset.left, baseToPreset.left, t: transitionProgress)
            var rightEye = MoMoEyeSpec.lerp(baseFromPreset.right, baseToPreset.right, t: transitionProgress)
            var headTilt = lerp(baseFromPreset.headTilt, baseToPreset.headTilt, t: transitionProgress)

            // Blend transient reaction eyes smoothly
            if let activeReaction {
                let reactPreset = activeReaction.type == .settled ? MoMoExpressionPreset.settled : MoMoExpressionPreset.wink
                let envelope = sin(min(1.0, activeReaction.progress * 1.15) * .pi)
                let blend = min(1.0, envelope * 1.6)
                leftEye = MoMoEyeSpec.lerp(leftEye, reactPreset.left, t: blend)
                rightEye = MoMoEyeSpec.lerp(rightEye, reactPreset.right, t: blend)
                headTilt = lerp(headTilt, reactPreset.headTilt, t: blend)
            }

            // Dynamic vertical sink: resting/muted/AOD gently tuck downward so waking pops MoMo up
            let sinkFrom = sinkFraction(for: previousMode)
            let sinkTo = sinkFraction(for: resolvedMode)
            let sinkOffset = lerp(sinkFrom, sinkTo, t: transitionProgress) * h

            // Subtle procedural life motion (disabled in AOD & Reduce Motion)
            var liftUnits: Double = 0
            var scaleY: Double = 1.0
            var earPerk: Double = 0
            var gazeX: Double = 0
            var gazeY: Double = 0

            if !isAOD && !reduceMotion {
                if let activeReaction {
                    let p = activeReaction.progress
                    if activeReaction.type == .wink {
                        liftUnits = sin(p * .pi) * 8.0
                        scaleY = 1.0 + sin(p * .pi * 2.0) * 0.04
                        earPerk = sin(p * .pi) * 6.0
                    } else {
                        liftUnits = sin(min(1.0, p * 1.4) * .pi) * 7.0
                        scaleY = 1.0 + sin(p * .pi * 2.0) * 0.035
                        earPerk = 4.5 * sin(min(1.0, p * 1.2) * .pi)
                    }
                } else if resolvedMode == .voice {
                    headTilt = sin(now * 1.05) * 2.4 - audioEnergy * 1.8
                    liftUnits = sin(now * 1.9) * 1.8 + audioEnergy * 4.4
                    scaleY = 1.0 + audioEnergy * 0.026
                    earPerk = audioEnergy * 5.8
                    gazeX = sin(now * 0.9) * 3.2
                    gazeY = -audioEnergy * 2.0
                } else if resolvedMode == .syncing {
                    headTilt = sin(now * 0.65) * 1.8
                    liftUnits = sin(now * 1.2) * 2.0
                    scaleY = 1.0 + sin(now * 1.2) * 0.012
                    earPerk = sin(now * 0.65) * 1.8
                    gazeX = sin(now * 0.45) * 1.8
                }
            }
            let scaleX = 1.0 + (1.0 - scaleY) * 0.52

            // Blink envelope (190ms total: 90ms close, 100ms open)
            let blinkScale: Double = {
                guard !isAOD, !reduceMotion, resolvedMode != .muted, activeReaction == nil else { return 1.0 }
                let dt = now - blinkStartedAt
                if dt >= 0 && dt < 0.09 {
                    return 1.0 - (dt / 0.09) * 0.86
                } else if dt >= 0.09 && dt < 0.19 {
                    return 0.14 + ((dt - 0.09) / 0.10) * 0.86
                }
                return 1.0
            }()

            // Anchor head center at 62.5% of screen height so top ~25-27% remains pure black sky
            // for watchOS system time & ••• button, while ears peek gracefully into the night sky.
            let centerX = w * 0.5
            let centerY = h * 0.625 + sinkOffset

            var rootContext = context
            rootContext.opacity = bodyOpacity
            rootContext.translateBy(x: centerX, y: centerY)
            rootContext.scaleBy(x: unitScale, y: unitScale)
            rootContext.translateBy(x: 0, y: -liftUnits)
            rootContext.rotate(by: .degrees(headTilt))
            rootContext.scaleBy(x: scaleX, y: scaleY)

            // Draw unified marshmallow silhouette inside a single sublayer so the subtle top white
            // glow wraps the outer silhouette cleanly with zero internal seams.
            rootContext.drawLayer { layer in
                if !isAOD {
                    layer.addFilter(.shadow(color: Color.white.opacity(0.16), radius: 5, x: 0, y: -2))
                }

                let bodyShading: GraphicsContext.Shading = {
                    if isAOD {
                        return .color(MoMoPeekColors.aodMatte)
                    }
                    let stops: [Gradient.Stop] = isWarmSurface
                        ? [
                            .init(color: Color(.sRGB, red: 1.0, green: 253.0 / 255, blue: 248.0 / 255), location: 0.0),
                            .init(color: Color(.sRGB, red: 245.0 / 255, green: 236.0 / 255, blue: 224.0 / 255), location: 0.60),
                            .init(color: Color(.sRGB, red: 220.0 / 255, green: 202.0 / 255, blue: 179.0 / 255), location: 1.0),
                        ]
                        : [
                            .init(color: Color.white, location: 0.0),
                            .init(color: Color(.sRGB, red: 250.0 / 255, green: 248.0 / 255, blue: 243.0 / 255), location: 0.56),
                            .init(color: Color(.sRGB, red: 235.0 / 255, green: 230.0 / 255, blue: 220.0 / 255), location: 0.86),
                            .init(color: Color(.sRGB, red: 218.0 / 255, green: 212.0 / 255, blue: 200.0 / 255), location: 1.0),
                        ]
                    return .radialGradient(
                        Gradient(stops: stops),
                        center: CGPoint(x: -10, y: -42),
                        startRadius: 6,
                        endRadius: 176
                    )
                }()

                // 1. Lower chin skirt
                layer.fill(MoMoPeekGeometry.baseSkirt, with: bodyShading)

                // 2. Left ear (pivoted independently around (-39, -67))
                var leftEarCtx = layer
                leftEarCtx.translateBy(x: MoMoPeekGeometry.leftEarPivot.x, y: MoMoPeekGeometry.leftEarPivot.y)
                leftEarCtx.rotate(by: .degrees(-earPerk))
                leftEarCtx.translateBy(x: -MoMoPeekGeometry.leftEarPivot.x, y: -MoMoPeekGeometry.leftEarPivot.y)
                leftEarCtx.fill(MoMoPeekGeometry.leftEar, with: bodyShading)

                // 3. Right ear (pivoted independently around (30, -61))
                var rightEarCtx = layer
                rightEarCtx.translateBy(x: MoMoPeekGeometry.rightEarPivot.x, y: MoMoPeekGeometry.rightEarPivot.y)
                rightEarCtx.rotate(by: .degrees(earPerk * 0.85))
                rightEarCtx.translateBy(x: -MoMoPeekGeometry.rightEarPivot.x, y: -MoMoPeekGeometry.rightEarPivot.y)
                rightEarCtx.fill(MoMoPeekGeometry.rightEar, with: bodyShading)

                // 4. Main head
                layer.fill(MoMoPeekGeometry.head, with: bodyShading)
            }

            // 5. Expressive glossy charcoal capsule eyes
            let leftCenter = CGPoint(x: -MoMoPeekGeometry.eyeHalfSpacingX + gazeX, y: MoMoPeekGeometry.eyeBaseY + gazeY)
            let rightCenter = CGPoint(x: MoMoPeekGeometry.eyeHalfSpacingX + gazeX, y: MoMoPeekGeometry.eyeBaseY + gazeY)

            let leftPath = MoMoPeekGeometry.eyePath(center: leftCenter, spec: leftEye, blinkScale: blinkScale)
            let rightPath = MoMoPeekGeometry.eyePath(center: rightCenter, spec: rightEye, blinkScale: blinkScale)

            if isAOD {
                rootContext.fill(leftPath, with: .color(.black))
                rootContext.fill(rightPath, with: .color(.black))
            } else {
                rootContext.fill(leftPath, with: eyeGlossShading(around: leftCenter))
                rootContext.fill(rightPath, with: eyeGlossShading(around: rightCenter))
            }
        }
    }

    private func eyeGlossShading(around center: CGPoint) -> GraphicsContext.Shading {
        .radialGradient(
            Gradient(stops: [
                .init(color: Color(.sRGB, red: 41.0 / 255, green: 38.0 / 255, blue: 35.0 / 255), location: 0.0),
                .init(color: Color(.sRGB, red: 20.0 / 255, green: 19.0 / 255, blue: 17.0 / 255), location: 0.45),
                .init(color: Color(.sRGB, red: 9.0 / 255, green: 8.0 / 255, blue: 7.0 / 255), location: 1.0),
            ]),
            center: CGPoint(x: center.x - 3.5, y: center.y - 7.0),
            startRadius: 1,
            endRadius: 24
        )
    }

    private func sinkFraction(for mode: MoMoPeekMode) -> Double {
        switch mode {
        case .aod: 24.0 / 280.0
        case .muted: 16.0 / 280.0
        case .idle: 10.0 / 280.0
        case .listening, .voice, .syncing, .interrupted: 0.0
        }
    }

    private func lerp(_ a: Double, _ b: Double, t: Double) -> Double {
        a + (b - a) * min(1, max(0, t))
    }

    private func easeOutCubic(_ t: Double) -> Double {
        let inv = 1.0 - t
        return 1.0 - inv * inv * inv
    }
}

/// Compact 11-bar deep charcoal waveform nested on MoMo's chin between the two frosted cheek buttons.
struct MoMoCompactWaveform: View {
    let meter: CaptureMeter
    let mode: MoMoPeekMode
    let isRecording: Bool

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    private static let barCount = 11

    var body: some View {
        let activeEnergy = isRecording && meter.history.contains(where: { $0 > 0.02 })
        let animating = visible && scenePhase == .active && !isLuminanceReduced && !reduceMotion
            && (activeEnergy || mode == .syncing)

        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !animating)) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            let history = isRecording
                ? (animating ? meter.displayHistory(at: now) : meter.history)
                : []
            MoMoCompactWaveformCanvas(history: history, mode: mode, isRecording: isRecording, now: now, animated: animating)
        }
        .frame(height: 18)
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .accessibilityHidden(true)
    }
}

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
            let spacing: CGFloat = min(5.2, max(2.0, (size.width - CGFloat(count) * barWidth) / CGFloat(count - 1)))
            let totalWidth = CGFloat(count) * barWidth + CGFloat(count - 1) * spacing
            let startX = (size.width - totalWidth) / 2.0
            let midY = size.height / 2.0
            let midIndex = Double(count - 1) / 2.0

            let recentPeak = Double(history.suffix(6).max() ?? history.max() ?? 0)
            let isVoice = isRecording && recentPeak > 0.02
            let baseColor: Color = (mode == .syncing) ? MoMoPeekColors.syncAmberInk : MoMoPeekColors.charcoalInk

            for idx in 0..<count {
                let dist = abs(Double(idx) - midIndex) / midIndex
                let bell = 1.0 - dist * dist * 0.72
                let barHeight: CGFloat
                let opacity: Double

                if mode == .muted || !isRecording {
                    barHeight = 3.0
                    opacity = 0.34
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
                    barHeight = 3.0
                    opacity = 0.42
                }

                let x = startX + CGFloat(idx) * (barWidth + spacing)
                let rect = CGRect(x: x, y: midY - barHeight / 2.0, width: barWidth, height: barHeight)
                context.fill(
                    Path(roundedRect: rect, cornerRadius: barWidth / 2.0),
                    with: .color(baseColor.opacity(opacity))
                )
            }
        }
    }
}

enum MoMoPeekColors {
    static let amber = Color(.sRGB, red: 217.0 / 255, green: 160.0 / 255, blue: 91.0 / 255)
    static let aodMatte = Color(.sRGB, red: 61.0 / 255, green: 57.0 / 255, blue: 51.0 / 255)
    static let charcoalInk = Color(.sRGB, red: 28.0 / 255, green: 25.0 / 255, blue: 22.0 / 255)
    static let syncAmberInk = Color(.sRGB, red: 184.0 / 255, green: 122.0 / 255, blue: 46.0 / 255)
    static let syncCaptionInk = Color(.sRGB, red: 166.0 / 255, green: 109.0 / 255, blue: 38.0 / 255)
    static let settledGreenInk = Color(.sRGB, red: 45.0 / 255, green: 122.0 / 255, blue: 66.0 / 255)
    static let rippleStroke = Color(.sRGB, red: 24.0 / 255, green: 22.0 / 255, blue: 19.0 / 255, opacity: 0.26)
    static let cheekFrostedFill = Color(.sRGB, red: 145.0 / 255, green: 140.0 / 255, blue: 132.0 / 255, opacity: 0.44)
    static let cheekMutedFill = Color(.sRGB, red: 214.0 / 255, green: 78.0 / 255, blue: 66.0 / 255, opacity: 0.84)
    static let cheekShadow = Color(.sRGB, red: 24.0 / 255, green: 21.0 / 255, blue: 18.0 / 255, opacity: 0.08)
    static let pillDarkFill = Color(.sRGB, red: 22.0 / 255, green: 20.0 / 255, blue: 18.0 / 255, opacity: 0.84)
    static let pillDarkText = Color(.sRGB, red: 250.0 / 255, green: 247.0 / 255, blue: 241.0 / 255)
    static let pillAmberFill = Color(.sRGB, red: 27.0 / 255, green: 24.0 / 255, blue: 21.0 / 255)
    static let pillAmberText = Color(.sRGB, red: 246.0 / 255, green: 208.0 / 255, blue: 150.0 / 255)
}

private struct MoMoExpressionPreset {
    let left: MoMoEyeSpec
    let right: MoMoEyeSpec
    let headTilt: Double

    static let idle = MoMoExpressionPreset(
        left: .init(width: 17.0, height: 29.0, bend: 0, tilt: 0, offsetX: 0, offsetY: 0),
        right: .init(width: 17.0, height: 29.0, bend: 0, tilt: 0, offsetX: 0, offsetY: 0),
        headTilt: 0
    )
    static let listening = MoMoExpressionPreset(
        left: .init(width: 18.5, height: 31.0, bend: -1.0, tilt: -2.5, offsetX: 0, offsetY: -1.0),
        right: .init(width: 18.5, height: 31.0, bend: -1.0, tilt: 2.5, offsetX: 0, offsetY: -1.0),
        headTilt: -1.8
    )
    static let voice = MoMoExpressionPreset(
        left: .init(width: 20.5, height: 34.0, bend: -1.5, tilt: -4.0, offsetX: 1.5, offsetY: -2.5),
        right: .init(width: 19.5, height: 32.0, bend: -1.5, tilt: 3.5, offsetX: 1.5, offsetY: -2.0),
        headTilt: -3.2
    )
    static let muted = MoMoExpressionPreset(
        left: .init(width: 22.0, height: 5.2, bend: 5.5, tilt: 4.0, offsetX: 0, offsetY: 3.0),
        right: .init(width: 22.0, height: 5.2, bend: 5.5, tilt: -4.0, offsetX: 0, offsetY: 3.0),
        headTilt: -1.0
    )
    static let syncing = MoMoExpressionPreset(
        left: .init(width: 19.0, height: 28.0, bend: -1.0, tilt: -2.0, offsetX: 0, offsetY: -2.0),
        right: .init(width: 19.0, height: 28.0, bend: -1.0, tilt: 2.0, offsetX: 0, offsetY: -2.0),
        headTilt: 1.6
    )
    static let settled = MoMoExpressionPreset(
        left: .init(width: 29.0, height: 6.8, bend: -10.0, tilt: -4.0, offsetX: 0, offsetY: 0),
        right: .init(width: 29.0, height: 6.8, bend: -10.0, tilt: 4.0, offsetX: 0, offsetY: 0),
        headTilt: 2.5
    )
    static let wink = MoMoExpressionPreset(
        left: .init(width: 28.0, height: 6.4, bend: -8.5, tilt: -7.0, offsetX: 0, offsetY: 0),
        right: .init(width: 20.5, height: 34.0, bend: 0, tilt: 5.0, offsetX: 1.0, offsetY: -2.0),
        headTilt: 4.0
    )
    static let interrupted = MoMoExpressionPreset(
        left: .init(width: 21.0, height: 28.0, bend: 1.0, tilt: 13.0, offsetX: -2.0, offsetY: 2.0),
        right: .init(width: 20.0, height: 15.0, bend: 1.0, tilt: -13.0, offsetX: 2.0, offsetY: -2.0),
        headTilt: 4.8
    )
    static let aod = MoMoExpressionPreset(
        left: .init(width: 24.0, height: 4.5, bend: 7.5, tilt: 0, offsetX: 0, offsetY: 2.0),
        right: .init(width: 24.0, height: 4.5, bend: 7.5, tilt: 0, offsetX: 0, offsetY: 2.0),
        headTilt: 0
    )

    static func forMode(_ mode: MoMoPeekMode) -> MoMoExpressionPreset {
        switch mode {
        case .idle: .idle
        case .listening: .listening
        case .voice: .voice
        case .muted: .muted
        case .syncing: .syncing
        case .interrupted: .interrupted
        case .aod: .aod
        }
    }
}

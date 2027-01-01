import SwiftUI

/// Delicate first-time pointer shown below MoMo on the empty Home chat screen right after onboarding.
/// Points with a hand-drawn dashed curve straight up-right to the real Watch / iPhone capture badge,
/// and fades away permanently once the user taps the badge, taps the guide, or starts chatting.
struct HomeBadgeGuideView: View {
    let usesPhoneCapture: Bool
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var strokeProgress: CGFloat = 0
    @State private var headVisible = false
    @State private var textVisible = false

    var body: some View {
        Button(action: onDismiss) {
            VStack(spacing: 4) {
                HandDrawnBadgeArrow(progress: strokeProgress, showHead: headVisible)
                    .frame(width: 140, height: 58)
                    .foregroundStyle(MoMoPalette.ink.opacity(0.72))
                    .offset(x: 36, y: -14)
                    .padding(.bottom, -12)
                    .allowsHitTesting(false)

                VStack(spacing: 2) {
                    Text(usesPhoneCapture ? String(localized: "点这里开始手机录音") : String(localized: "抬手即录，或点这里看手表状态"))
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(MoMoPalette.ink)
                    Text(usesPhoneCapture ? String(localized: "戴上 AirPods 时会自动切到耳机收音") : String(localized: "录音会自动同步至 Mac 本地转写"))
                        .font(.system(size: 13.5))
                        .foregroundStyle(MoMoPalette.muted)
                }
                .multilineTextAlignment(.center)
                .opacity(textVisible ? 1 : 0)
                .offset(y: textVisible ? 0 : 8)
            }
            .frame(maxWidth: 272)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("home.badgeGuide")
        .accessibilityHint("轻点收起提示")
        .onAppear {
            if reduceMotion {
                strokeProgress = 1
                headVisible = true
                textVisible = true
                return
            }
            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.72).delay(0.25)) {
                textVisible = true
            }
            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 1.05).delay(0.30)) {
                strokeProgress = 1
            }
            withAnimation(.easeOut(duration: 0.25).delay(1.18)) {
                headVisible = true
            }
        }
    }
}

/// Subtle pulsing attention ring anchored behind the real Watch / iPhone badge while `HomeBadgeGuideView` is shown.
struct BadgeAttentionPulseRing: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var pulsing = false

    var body: some View {
        if active && !reduceMotion && scenePhase == .active {
            Capsule()
                .strokeBorder(MoMoPalette.ink, lineWidth: 1.2)
                .frame(width: 32, height: 24)
                .scaleEffect(x: pulsing ? 1.65 : 1.0, y: pulsing ? 1.85 : 1.0)
                .opacity(pulsing ? 0.0 : 0.40)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onAppear {
                    pulsing = false
                    withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 2.3).repeatForever(autoreverses: false)) {
                        pulsing = true
                    }
                }
                .onDisappear { pulsing = false }
        }
    }
}

private struct HandDrawnBadgeArrow: View {
    let progress: CGFloat
    let showHead: Bool

    var body: some View {
        ZStack {
            // Dashed Bezier curve revealed smoothly via trim mask (matches prototype M 14 54 C 48 48, 86 38, 102 6)
            ArrowCurveShape()
                .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4]))
                .mask {
                    ArrowCurveShape()
                        .trim(from: 0, to: progress)
                        .stroke(style: StrokeStyle(lineWidth: 6, lineCap: .round))
                }

            ArrowHeadShape()
                .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                .opacity(showHead ? 1 : 0)
        }
        .accessibilityHidden(true)
    }
}

private struct ArrowCurveShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 140.0
        let sy = rect.height / 58.0
        var p = Path()
        p.move(to: CGPoint(x: 14 * sx, y: 54 * sy))
        p.addCurve(
            to: CGPoint(x: 102 * sx, y: 6 * sy),
            control1: CGPoint(x: 48 * sx, y: 48 * sy),
            control2: CGPoint(x: 86 * sx, y: 38 * sy)
        )
        return p
    }
}

private struct ArrowHeadShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 140.0
        let sy = rect.height / 58.0
        var p = Path()
        p.move(to: CGPoint(x: 94 * sx, y: 11 * sy))
        p.addLine(to: CGPoint(x: 102.5 * sx, y: 4.5 * sy))
        p.addLine(to: CGPoint(x: 106 * sx, y: 14.5 * sy))
        return p
    }
}

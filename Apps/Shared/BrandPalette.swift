import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

enum MoMoPalette {
    #if os(watchOS)
    // Keep the Watch dark even when its asset compiler omits named-color luminosity variants.
    static let canvas = Color(.sRGB, red: 22.0 / 255, green: 21.0 / 255, blue: 18.0 / 255)
    static let surface = Color(.sRGB, red: 48.0 / 255, green: 44.0 / 255, blue: 38.0 / 255)
    static let ink = Color(.sRGB, red: 243.0 / 255, green: 238.0 / 255, blue: 229.0 / 255)
    #else
    static let canvas = Color("PhoneBackground")
    static let surface = Color("PhoneSurface")
    static let ink = Color("PhoneInk")
    static let muted = Color("PhoneMuted")
    static let line = Color("PhoneLine")
    static let paper = Color("PhonePaper")
    static let success = Color("PhoneSuccess")
    static let successBackground = Color("PhoneSuccessBackground")
    static let failure = Color("PhoneFailure")
    static let failureBackground = Color("PhoneFailureBackground")

    static func dynamicColor(
        light: (CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat),
        lightAlpha: CGFloat = 1.0,
        darkAlpha: CGFloat = 1.0
    ) -> Color {
        #if os(macOS)
        Color(nsColor: dynamicNSColor(light: light, dark: dark, lightAlpha: lightAlpha, darkAlpha: darkAlpha))
        #else
        Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let c = isDark ? dark : light
            return UIColor(
                red: c.0 / 255,
                green: c.1 / 255,
                blue: c.2 / 255,
                alpha: isDark ? darkAlpha : lightAlpha
            )
        })
        #endif
    }

    #if os(macOS)
    static func dynamicNSColor(
        light: (CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat),
        lightAlpha: CGFloat = 1.0,
        darkAlpha: CGFloat = 1.0
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(
                srgbRed: c.0 / 255,
                green: c.1 / 255,
                blue: c.2 / 255,
                alpha: isDark ? darkAlpha : lightAlpha
            )
        }
    }
    #endif

    /// Outer gray shell & sidebar (#F2F2F4 Light / #0D0D0F Dark).
    static let sidebar = dynamicColor(light: (242, 242, 244), dark: (13, 13, 15))

    /// Floating white stage card & editorial document pane (#FFFFFF Light / #171719 Dark).
    static let pane: Color = {
        #if os(macOS)
        dynamicColor(light: (255, 255, 255), dark: (23, 23, 25))
        #else
        paper
        #endif
    }()

    /// Subtle secondary split sub-pane (#F8F8F8 Light / #121212 Dark).
    static let subpane: Color = {
        #if os(macOS)
        dynamicColor(light: (248, 248, 248), dark: (18, 18, 18))
        #else
        canvas
        #endif
    }()

    /// Warm amber micro-signal dot for pending attention (#C47A1E Light / #E2A24B Dark).
    static let amberDot = dynamicColor(light: (196, 122, 30), dark: (226, 162, 75))

    /// Warm amber section label for pending attention (#945812 Light / #E6AE5E Dark).
    static let amberText = dynamicColor(light: (148, 88, 18), dark: (230, 174, 94))

    /// Calm live-status green micro-indicator (#267A4B Light / #58B87E Dark).
    static let liveDot = dynamicColor(light: (38, 122, 75), dark: (88, 184, 126))

    /// Neutral grouped sheet canvas (#F4F4F4 Light / #121212 Dark) paired with `sheetCard`.
    static let sheetBackdrop = dynamicColor(light: (244, 244, 244), dark: (18, 18, 18))

    /// Elevated inset card fill (#FFFFFF Light / #1C1C1E Dark).
    static let sheetCard = dynamicColor(light: (255, 255, 255), dark: (28, 28, 30))

    /// Neutral translucent control track & header action pill fill (`ink` 6.5% Light / 9% Dark).
    static let sheetPill = dynamicColor(
        light: (28, 28, 28),
        dark: (245, 245, 245),
        lightAlpha: 0.065,
        darkAlpha: 0.09
    )

    /// Selected segment pill fill (#FFFFFF Light / #303034 Dark).
    static let sheetSegmentActive = dynamicColor(light: (255, 255, 255), dark: (48, 48, 52))

    /// Destructive swipe action fill (#C93B32 Light / #C8453B Dark).
    static let destructiveAction = dynamicColor(light: (201, 59, 50), dark: (200, 69, 59))

    /// Neutral charcoal stop action fill for running tasks (#2C2C2E Light / #3A3A3E Dark).
    static let stopAction = dynamicColor(light: (44, 44, 46), dark: (58, 58, 62))

    /// Floating dark toast pill surface & ink (#1C1C1C Light / #2C2C2E Dark).
    static let toastSurface = dynamicColor(light: (28, 28, 28), dark: (44, 44, 46))
    static let toastInk = dynamicColor(light: (250, 250, 250), dark: (245, 245, 245))

    /// High-contrast inverted paper-ink switch palette (Light: charcoal track + white knob; Dark: paper track + charcoal knob).
    static let switchTrackOn = dynamicColor(light: (28, 28, 26), dark: (237, 234, 228))
    static let switchKnobOn = dynamicColor(light: (255, 255, 255), dark: (22, 22, 20))
    static let switchTrackOff = dynamicColor(light: (216, 214, 208), dark: (52, 52, 50))
    static let switchKnobOff = Color.white

    /// Cross-platform MoMo chat bubble & code box monochrome surfaces (exact NativeChatColors parity).
    static let userBubbleFill = dynamicColor(light: (28, 28, 28), dark: (46, 46, 51))
    static let userBubbleInk = dynamicColor(light: (252, 252, 252), dark: (247, 247, 248))
    static let assistantBubbleFill = dynamicColor(light: (241, 241, 239), dark: (30, 30, 33))
    static let codeSurface = dynamicColor(light: (245, 245, 244), dark: (22, 22, 24))

    /// Minimalist timeline card surface & subtle hairline tokens (exact Light/Dark parity).
    static let timelineCardFill = dynamicColor(light: (243, 243, 242), dark: (27, 27, 27))
    static let timelineCardHoverFill = dynamicColor(light: (236, 236, 235), dark: (34, 34, 36))
    static let timelineCardBorder = dynamicColor(
        light: (28, 28, 28),
        dark: (255, 255, 255),
        lightAlpha: 0.055,
        darkAlpha: 0.065
    )
    static let timelineCardActiveBorder = dynamicColor(
        light: (28, 28, 28),
        dark: (245, 245, 245),
        lightAlpha: 0.34,
        darkAlpha: 0.42
    )
    static let timelineSecondaryInk = dynamicColor(
        light: (28, 28, 28),
        dark: (245, 245, 245),
        lightAlpha: 0.62,
        darkAlpha: 0.58
    )

    static var tertiaryInk: Color { ink.opacity(0.42) }
    static var hoverFill: Color { ink.opacity(0.05) }
    static var activeFill: Color { ink.opacity(0.085) }
    static var borderSubtle: Color { ink.opacity(0.065) }
    static var borderDefault: Color { ink.opacity(0.10) }
    static var borderStrong: Color { ink.opacity(0.18) }
    static var borderFocus: Color { ink.opacity(0.28) }
    #endif
}

#if !os(watchOS)
private struct MoMoElevatedCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    var isFocused: Bool = false
    var shadowStrength: CGFloat = 1.0
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                // Apply shadow ONLY to the static card shape (never to `content`), avoiding offscreen alpha compositing passes on every frame.
                shape
                    .fill(MoMoPalette.paper)
                    .shadow(
                        color: isDark || shadowStrength <= 0 ? .clear : Color.black.opacity(0.035 * shadowStrength),
                        radius: 7,
                        x: 0,
                        y: 2
                    )
            }
            .overlay {
                shape.strokeBorder(
                    isFocused
                        ? MoMoPalette.borderFocus
                        : (isDark ? Color.white.opacity(0.085) : MoMoPalette.borderDefault),
                    lineWidth: isFocused ? 0.85 : 0.5
                )
                .allowsHitTesting(false)
            }
    }
}

private struct SandInsetStageModifier: ViewModifier {
    let cornerRadius: CGFloat
    var fill: Color = MoMoPalette.pane
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .clipShape(shape)
            .background {
                // Keep the ambient shadow strictly on the static backdrop shape so live-scrolling
                // WKWebView / NSTableView children inside `content` never trigger offscreen shadow passes.
                shape
                    .fill(fill)
                    .shadow(
                        color: isDark ? .clear : Color.black.opacity(0.032),
                        radius: 10,
                        x: 0,
                        y: 3
                    )
            }
            .overlay {
                shape.strokeBorder(
                    isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.07),
                    lineWidth: 0.5
                )
                .allowsHitTesting(false)
            }
    }
}

extension View {
    func momoElevatedCard(
        cornerRadius: CGFloat,
        isFocused: Bool = false,
        shadowStrength: CGFloat = 1.0
    ) -> some View {
        modifier(MoMoElevatedCardModifier(
            cornerRadius: cornerRadius,
            isFocused: isFocused,
            shadowStrength: shadowStrength
        ))
    }

    /// Floating white workspace stage card framed against the outer gray desktop shell.
    func sandInsetStage(cornerRadius: CGFloat = 16, fill: Color = MoMoPalette.pane) -> some View {
        modifier(SandInsetStageModifier(cornerRadius: cornerRadius, fill: fill))
    }

    /// Zero-mask top/bottom fade overlay that preserves 120fps native NSScrollView layer compositing.
    func momoScrollEdgeFade(top: CGFloat = 14, bottom: CGFloat = 0, surface: Color = MoMoPalette.canvas) -> some View {
        overlay(alignment: .top) {
            if top > 0 {
                LinearGradient(
                    colors: [surface, surface.opacity(0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: top)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) {
            if bottom > 0 {
                LinearGradient(
                    colors: [surface.opacity(0), surface],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: bottom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

/// High-contrast inverted paper-ink monochrome switch that avoids iOS dark-mode
/// white-on-white `UISwitch` capsules when `.tint(MoMoPalette.ink)` is active.
struct MoMoInkSwitchToggleStyle: ToggleStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.labelsVisibility) private var labelsVisibility

    private var trackWidth: CGFloat {
        #if os(macOS)
        34
        #else
        46
        #endif
    }

    private var trackHeight: CGFloat {
        #if os(macOS)
        20
        #else
        27
        #endif
    }

    private var knobInset: CGFloat { 2 }
    private var knobSize: CGFloat { trackHeight - knobInset * 2 }
    private var hitInset: CGFloat {
        #if os(macOS)
        6
        #else
        8.5
        #endif
    }

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if labelsVisibility == .hidden {
                switchButton(configuration: configuration)
            } else {
                HStack(spacing: 12) {
                    configuration.label
                        .frame(maxWidth: .infinity, alignment: .leading)
                    switchButton(configuration: configuration)
                }
            }
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) {
                configuration.label
            }
            .toggleStyle(.switch)
        }
    }

    private func switchButton(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        let isDark = colorScheme == .dark
        let trackFill = isOn ? MoMoPalette.switchTrackOn : MoMoPalette.switchTrackOff
        let knobFill = isOn ? MoMoPalette.switchKnobOn : MoMoPalette.switchKnobOff
        let knobShadow: Color = (isOn && isDark) ? .clear : Color.black.opacity(isDark ? 0.28 : 0.16)
        let borderStroke: Color = isOn
            ? .clear
            : (isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))

        return Button {
            configuration.isOn.toggle()
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(trackFill)
                    .overlay {
                        Capsule(style: .continuous)
                            .strokeBorder(borderStroke, lineWidth: 0.5)
                    }
                Circle()
                    .fill(knobFill)
                    .frame(width: knobSize, height: knobSize)
                    .shadow(color: knobShadow, radius: 1.8, x: 0, y: 1)
                    .padding(knobInset)
            }
            .frame(width: trackWidth, height: trackHeight)
            .animation(reduceMotion ? nil : .spring(duration: 0.2, bounce: 0.08), value: isOn)
            .opacity(isEnabled ? 1.0 : 0.42)
            .contentShape(Rectangle().inset(by: -hitInset))
        }
        .buttonStyle(.borderless)
        .disabled(!isEnabled)
    }
}

extension ToggleStyle where Self == MoMoInkSwitchToggleStyle {
    static var momoInkSwitch: Self { .init() }
}
#endif

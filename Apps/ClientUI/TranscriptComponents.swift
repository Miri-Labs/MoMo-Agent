import SwiftUI
import MoMoAgentClient
#if os(macOS)
import AppKit
#endif

enum TimelineAccentColors {
    static let sky = Color(red: 0.41, green: 0.72, blue: 0.96)
    static let amber = Color(red: 0.95, green: 0.72, blue: 0.29)
    static let green = Color(red: 0.27, green: 0.77, blue: 0.40)
    static let orange = Color(red: 0.95, green: 0.55, blue: 0.24)
    static let indigo = Color(red: 0.56, green: 0.62, blue: 0.96)
}

extension DaySunSummary.EventKind {
    var symbolColor: Color {
        switch self {
        case .sunrise: return TimelineAccentColors.amber
        case .sunset: return TimelineAccentColors.orange
        }
    }
}

enum TimelineSpineLayout {
    static let railWidth: CGFloat = 44
    static let railGap: CGFloat = 12
    static let spineLineWidth: CGFloat = 0.75
}

enum TimelineSpineFormatting {
    /// Minimum elapsed span required before showing a V2 vertical micro-tick end clock on the left rail.
    static let spanDisplayThreshold: TimeInterval = 5 * 60

    static func spanEndClock(startClock: String, endClock: String, elapsed: TimeInterval) -> String? {
        guard elapsed >= spanDisplayThreshold, !endClock.isEmpty, endClock != startClock else { return nil }
        return endClock
    }

    static func compactMinutes(_ minutes: Int) -> String {
        guard minutes > 0 else { return "" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let mins = minutes % 60
        return mins == 0 ? "\(hours)h" : String(format: "%dh%02dm", hours, mins)
    }

    static func compactDuration(_ seconds: TimeInterval) -> String {
        guard seconds > 0 else { return "" }
        if seconds < 60 { return "\(max(1, Int(seconds.rounded())))s" }
        return compactMinutes(Int((seconds / 60).rounded()))
    }
}

/// Editorial daily masthead: bold day numeral + month/weekday on the left, calm non-interactive weather on the right.
struct TimelineEditorialMastheadView: View {
    let dayNumber: Int
    let monthWeekdayText: String
    let isToday: Bool
    let accessibilityDayLabel: String
    let weather: DayWeatherSummary?
    var showsDateChevron: Bool = true
    var datePickerAccessibilityID: String? = "timeline.datePicker"
    let onPickDate: () -> Void

    private func weatherIconColor(for tone: DayWeatherSummary.AccentTone) -> Color {
        switch tone {
        case .sky: return TimelineAccentColors.sky
        case .amber: return TimelineAccentColors.amber
        case .neutral: return MoMoPalette.muted
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Button(action: onPickDate) {
                    HStack(alignment: .lastTextBaseline, spacing: 6) {
                        Text("\(dayNumber)")
                            .font(.system(size: 52, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .tracking(-1.4)
                            .foregroundStyle(MoMoPalette.ink)
                        if showsDateChevron {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(MoMoPalette.muted)
                                .offset(y: -4)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "选择日期，\(accessibilityDayLabel)"))
                .modifier(OptionalAccessibilityIdentifier(id: datePickerAccessibilityID))

                HStack(spacing: 6) {
                    Text(monthWeekdayText)
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(MoMoPalette.muted)
                    if isToday {
                        Text("今天")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TimelineAccentColors.orange)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 1.5)
                            .background(TimelineAccentColors.orange.opacity(0.14), in: Capsule())
                    }
                }
            }

            Spacer(minLength: 8)

            if let weather {
                weatherSummaryView(weather)
            }
        }
        .padding(.top, 2)
        .padding(.bottom, 10)
    }

    private func weatherSummaryView(_ weather: DayWeatherSummary) -> some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: weather.symbolName)
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(weatherIconColor(for: weather.accentTone))
                Text(weather.shortConditionLabel)
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(MoMoPalette.muted)
            }
            Text("最高 \(weather.highCelsius)° 最低 \(weather.lowCelsius)°")
                .font(.system(size: 12.5, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(MoMoPalette.muted.opacity(0.8))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("timeline.weather")
        .accessibilityLabel(String(localized: "天气 \(weather.shortConditionLabel)，最高 \(weather.highCelsius) 度，最低 \(weather.lowCelsius) 度"))
    }
}

/// Visual tone for status-only timeline rows:
/// - `.live`: L1 calm neutral-gray breathing dot for freshly spoken live tail segments.
/// - `.alert`: L2 warm-orange dot reserved strictly for real disconnects, stalls (>5m), or failures.
enum TimelineStatusTone: Equatable {
    case live
    case alert
}

/// Vertical 1px timeline rail broken cleanly around the left-column time label.
/// Never draws a stub above the first row (`continuesFromPrevious == false`).
/// When `endTimeLabel` is provided (V2 vertical micro-tick stack), start & end clocks
/// stay centered on the same colon axis separated by a 1pt × 6pt vertical micro-tick.
struct TimelineSpineRail: View {
    let timeLabel: String
    var endTimeLabel: String? = nil
    let continuesFromPrevious: Bool
    let connected: Bool
    var canvasColor: Color = MoMoPalette.canvas
    var topMaskOffset: CGFloat = 1

    private var resolvedEndLabel: String? {
        guard let endTimeLabel, !endTimeLabel.isEmpty, endTimeLabel != timeLabel else { return nil }
        return endTimeLabel
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let endLabel = resolvedEndLabel {
                    VStack(spacing: 2.5) {
                        Text(timeLabel)
                            .font(.system(size: 12.8, weight: .medium))
                            .monospacedDigit()
                            .tracking(-0.1)
                            .foregroundStyle(MoMoPalette.ink.opacity(0.72))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Capsule()
                            .fill(MoMoPalette.ink.opacity(0.24))
                            .frame(width: 1, height: 6)
                            .accessibilityHidden(true)
                        Text(endLabel)
                            .font(.system(size: 11, weight: .regular))
                            .monospacedDigit()
                            .tracking(-0.1)
                            .foregroundStyle(MoMoPalette.muted.opacity(0.62))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "\(timeLabel) 至 \(endLabel)"))
                } else {
                    Text(timeLabel)
                        .font(.system(size: 13, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .padding(.vertical, 3)
            .frame(width: TimelineSpineLayout.railWidth)
            .background(canvasColor)
            .padding(.top, topMaskOffset)
            Spacer(minLength: 0)
        }
        .frame(width: TimelineSpineLayout.railWidth, alignment: .top)
        .background {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(MoMoPalette.line)
                    .frame(width: TimelineSpineLayout.spineLineWidth, height: topMaskOffset + 12)
                    .opacity(continuesFromPrevious ? 1 : 0)
                Rectangle()
                    .fill(MoMoPalette.line)
                    .frame(width: TimelineSpineLayout.spineLineWidth)
                    .opacity(connected ? 1 : 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(true)
        }
    }
}

/// Cardless editorial transcript row on the vertical timeline spine (zero recording/waveform icons).
struct TimelineTranscriptSpineRow: View {
    let timeLabel: String
    var endTimeLabel: String? = nil
    let title: String?
    let lead: String
    var statusLabel: String? = nil
    var statusTone: TimelineStatusTone = .alert
    let trailingLabel: String?
    let isStatusTrailing: Bool
    let speakersText: String?
    let markCount: Int
    let connected: Bool
    let continuesFromPrevious: Bool
    var canvasColor: Color = MoMoPalette.canvas
    var bottomSpacing: CGFloat = 22

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var livePulse = false

    private var hasCaption: Bool {
        (speakersText.map { !$0.isEmpty } ?? false) || markCount > 0
    }

    private var isStatusOnlyRow: Bool {
        let hasTitle = title.map { !$0.isEmpty } ?? false
        let hasStatus = statusLabel.map { !$0.isEmpty } ?? false
        return !hasTitle && lead.isEmpty && hasStatus
    }

    private var hasValidEndLabel: Bool {
        guard let endTimeLabel, !endTimeLabel.isEmpty, endTimeLabel != timeLabel else { return false }
        return true
    }

    private func updateLivePulse() {
        if statusTone == .live, !reduceMotion {
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                livePulse = true
            }
        } else {
            withAnimation(nil) {
                livePulse = false
            }
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: TimelineSpineLayout.railGap) {
            TimelineSpineRail(
                timeLabel: timeLabel,
                endTimeLabel: endTimeLabel,
                continuesFromPrevious: continuesFromPrevious,
                connected: connected,
                canvasColor: canvasColor
            )

            if isStatusOnlyRow, let statusLabel {
                statusOnlyContent(statusLabel)
            } else {
                standardContent
            }
        }
        .frame(maxWidth: .infinity, minHeight: isStatusOnlyRow ? (hasValidEndLabel ? 52 : 44) : 54, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(Rectangle())
    }

    private func statusOnlyContent(_ statusText: String) -> some View {
        let isLive = statusTone == .live
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                ZStack {
                    Circle()
                        .fill(isLive ? MoMoPalette.ink.opacity(0.14) : TimelineAccentColors.orange.opacity(0.20))
                        .frame(width: 12, height: 12)
                        .scaleEffect(isLive && !reduceMotion && livePulse ? 1.45 : 0.96)
                        .opacity(isLive && !reduceMotion && livePulse ? 0.16 : 0.65)
                    Circle()
                        .fill(isLive ? MoMoPalette.ink.opacity(0.52) : TimelineAccentColors.orange.opacity(0.92))
                        .frame(width: 6, height: 6)
                }
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
                .onAppear { updateLivePulse() }
                .onChange(of: statusTone) { _, _ in updateLivePulse() }
                .onChange(of: reduceMotion) { _, _ in updateLivePulse() }
                .onDisappear {
                    withAnimation(nil) {
                        livePulse = false
                    }
                }

                Text(statusText)
                    .font(.system(size: 13.5, weight: isLive ? .regular : .medium))
                    .foregroundStyle(isLive ? MoMoPalette.muted : TimelineAccentColors.orange)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    if let trailingLabel, !trailingLabel.isEmpty {
                        Text(trailingLabel)
                            .font(.system(size: 12.5, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(MoMoPalette.muted.opacity(0.75))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                    disclosureArrow
                }
            }

            if hasCaption {
                captionRow
                    .padding(.leading, 28)
            }
        }
        .padding(.top, 3)
        .padding(.bottom, min(bottomSpacing, 18))
    }

    private var standardContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let title, !title.isEmpty {
                let hasBodyDetail = !lead.isEmpty || hasCaption
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .tracking(-0.15)
                        .foregroundStyle(MoMoPalette.ink)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    trailingMetaView
                    if !hasBodyDetail {
                        disclosureArrow
                    }
                }

                if hasBodyDetail {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 6) {
                            if !lead.isEmpty {
                                Text(lead)
                                    .font(.system(size: 14.5, weight: .regular))
                                    .lineSpacing(3.5)
                                    .foregroundStyle(MoMoPalette.ink.opacity(0.76))
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            captionRow
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        disclosureArrow
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 6) {
                        if !lead.isEmpty {
                            Text(lead)
                                .font(.system(size: 15, weight: .regular))
                                .lineSpacing(3.5)
                                .foregroundStyle(MoMoPalette.ink.opacity(0.88))
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        captionRow
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 6) {
                        trailingMetaView
                        disclosureArrow
                    }
                }
            }
        }
        .padding(.top, 2)
        .padding(.bottom, bottomSpacing)
    }

    private var disclosureArrow: some View {
        Image(systemName: "arrow.up.right")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(MoMoPalette.muted.opacity(0.6))
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var trailingMetaView: some View {
        if let trailingLabel, !trailingLabel.isEmpty {
            Text(trailingLabel)
                .font(.system(size: isStatusTrailing ? 12.5 : 13.5, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(isStatusTrailing ? TimelineAccentColors.orange : MoMoPalette.muted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .modifier(OptionalAccessibilityIdentifier(id: isStatusTrailing ? nil : "timeline.speechDuration"))
        }
    }

    @ViewBuilder
    private var captionRow: some View {
        if hasCaption {
            HStack(spacing: 8) {
                if let speakersText, !speakersText.isEmpty {
                    Text(speakersText)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(MoMoPalette.muted.opacity(0.85))
                        .lineLimit(1)
                }
                if markCount > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "flag.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("\(markCount) 处标记")
                            .font(.system(size: 12, weight: .regular))
                            .monospacedDigit()
                    }
                    .foregroundStyle(TimelineAccentColors.orange.opacity(0.92))
                }
            }
        }
    }
}

/// Compact ambient anchor row on the timeline spine (e.g. `06:48 🌅 日出`, `17:01 🌇 日落`, `全天 🏃 锻炼 15m`).
struct TimelineAmbientSpineRow: View {
    let timeLabel: String
    let symbolName: String
    let symbolColor: Color
    let title: String
    let trailingLabel: String?
    let connected: Bool
    let continuesFromPrevious: Bool
    var canvasColor: Color = MoMoPalette.canvas
    var accessibilityID: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: TimelineSpineLayout.railGap) {
            TimelineSpineRail(
                timeLabel: timeLabel,
                continuesFromPrevious: continuesFromPrevious,
                connected: connected,
                canvasColor: canvasColor
            )

            HStack(alignment: .center, spacing: 9) {
                Image(systemName: symbolName)
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(symbolColor)
                    .frame(width: 20, height: 20)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(MoMoPalette.ink)

                Spacer(minLength: 8)

                if let trailingLabel, !trailingLabel.isEmpty {
                    Text(trailingLabel)
                        .font(.system(size: 13.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(MoMoPalette.muted)
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .modifier(OptionalAccessibilityIdentifier(id: accessibilityID))
    }
}

/// Collapsible early-morning anchor row placed seamlessly on the timeline spine.
struct TimelineEarlySpineRow: View {
    let count: Int
    let rangeLabel: String
    let isExpanded: Bool
    let connected: Bool
    var canvasColor: Color = MoMoPalette.canvas
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .top, spacing: TimelineSpineLayout.railGap) {
                TimelineSpineRail(
                    timeLabel: "00:00",
                    continuesFromPrevious: false,
                    connected: connected,
                    canvasColor: canvasColor
                )

                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "moon.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(TimelineAccentColors.indigo)
                        .frame(width: 20, height: 20)
                        .accessibilityHidden(true)

                    Text("凌晨记录 · \(count) 段")
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(MoMoPalette.muted)

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted.opacity(0.75))

                    Spacer(minLength: 8)

                    Text(rangeLabel)
                        .font(.system(size: 12.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(MoMoPalette.muted.opacity(0.75))
                }
                .padding(.top, 3)
                .padding(.bottom, 18)
            }
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("timeline.early.toggle")
        .accessibilityValue(isExpanded ? String(localized: "已展开") : String(localized: "已折叠"))
    }
}

private struct SunTransitionObserver: ViewModifier {
    let sun: DaySunSummary?
    let renderedCount: Int
    let onAdvance: () -> Void
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    func body(content: Content) -> some View {
        let base = content
            .task(id: sun) {
                guard let sun else { return }
                var lastCount = renderedCount
                func syncIfAdvanced() {
                    let current = sun.occurredEvents(by: Date()).count
                    guard current != lastCount else { return }
                    lastCount = current
                    onAdvance()
                }
                syncIfAdvanced()
                for date in sun.orderedTimestamps {
                    let delay = date.timeIntervalSinceNow
                    guard delay > 0 else { continue }
                    guard delay <= 86_400 else { break }
                    do { try await Task.sleep(for: .seconds(delay + 1)) } catch { return }
                    syncIfAdvanced()
                }
            }
        #if os(macOS)
        return base.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if let sun, sun.occurredEvents(by: Date()).count != renderedCount {
                onAdvance()
            }
        }
        #else
        return base.onChange(of: scenePhase) { _, phase in
            if phase == .active, let sun, sun.occurredEvents(by: Date()).count != renderedCount {
                onAdvance()
            }
        }
        #endif
    }
}

extension View {
    func observeSunTransitions(sun: DaySunSummary?, renderedCount: Int, onAdvance: @escaping () -> Void) -> some View {
        modifier(SunTransitionObserver(sun: sun, renderedCount: renderedCount, onAdvance: onAdvance))
    }
}

private struct OptionalAccessibilityIdentifier: ViewModifier {
    let id: String?

    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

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

/// Curated 37 concrete Apple SF Symbols whitelist grouped into 6 soft color families + neutral gray fallback.
/// Kept in strict 1:1 parity with `recording_summary.SUMMARY_ICON_GROUPS` (verified by architecture invariants).
enum TranscriptIconCatalog {
    enum ColorGroup: String, CaseIterable, Sendable {
        case shopping
        case food
        case transit
        case work
        case hobby
        case home
        case chat

        private var fgSpec: (light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) {
            switch self {
            case .shopping: return ((201, 99, 26), (245, 154, 82))
            case .food:     return ((181, 117, 13), (242, 186, 78))
            case .transit:  return ((41, 116, 196), (110, 187, 247))
            case .work:     return ((75, 94, 212), (137, 163, 255))
            case .hobby:    return ((117, 71, 209), (181, 146, 255))
            case .home:     return ((37, 133, 66), (84, 209, 116))
            case .chat:     return ((106, 106, 106), (168, 168, 168))
            }
        }

        private var bgSpec: (light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat), lightAlpha: CGFloat, darkAlpha: CGFloat) {
            switch self {
            case .shopping: return ((224, 122, 43), (242, 140, 61), 0.13, 0.17)
            case .food:     return ((232, 165, 42), (242, 184, 74), 0.14, 0.17)
            case .transit:  return ((65, 146, 230), (105, 184, 245), 0.13, 0.17)
            case .work:     return ((98, 114, 232), (122, 145, 255), 0.13, 0.17)
            case .hobby:    return ((148, 104, 235), (168, 130, 255), 0.13, 0.17)
            case .home:     return ((52, 178, 89), (69, 196, 102), 0.13, 0.16)
            case .chat:     return ((28, 28, 28), (255, 255, 255), 0.065, 0.09)
            }
        }

        var foregroundColor: Color {
            let spec = fgSpec
            return MoMoPalette.dynamicColor(light: spec.light, dark: spec.dark)
        }

        var backgroundColor: Color {
            let spec = bgSpec
            return MoMoPalette.dynamicColor(
                light: spec.light,
                dark: spec.dark,
                lightAlpha: spec.lightAlpha,
                darkAlpha: spec.darkAlpha
            )
        }

        #if os(macOS)
        var foregroundNSColor: NSColor {
            let spec = fgSpec
            return MoMoPalette.dynamicNSColor(light: spec.light, dark: spec.dark)
        }

        var backgroundNSColor: NSColor {
            let spec = bgSpec
            return MoMoPalette.dynamicNSColor(
                light: spec.light,
                dark: spec.dark,
                lightAlpha: spec.lightAlpha,
                darkAlpha: spec.darkAlpha
            )
        }
        #endif
    }

    struct ResolvedIcon: Equatable, Hashable, Sendable {
        let symbolName: String
        let group: ColorGroup

        static let fallback = ResolvedIcon(symbolName: TranscriptIconCatalog.fallbackSymbol, group: .chat)
    }

    static let fallbackSymbol = "bubble.left"

    static let groupedSymbols: [(group: ColorGroup, symbols: [String])] = [
        (.shopping, ["bag", "tshirt", "gift", "cart", "creditcard"]),
        (.food, ["fork.knife", "cup.and.saucer", "takeoutbag.and.cup.and.straw", "birthday.cake", "wineglass"]),
        (.transit, ["car", "tram", "airplane", "map", "suitcase", "bicycle"]),
        (.work, ["briefcase", "laptopcomputer", "person.2", "phone", "doc.text", "shield"]),
        (.hobby, ["opticaldisc", "music.note", "gamecontroller", "camera", "film", "book", "ticket"]),
        (.home, ["house", "pawprint", "bed.double", "heart", "cross.case", "mountain.2", "dumbbell"]),
        (.chat, ["bubble.left"]),
    ]

    static let orderedSymbols: [String] = groupedSymbols.flatMap(\.symbols)

    static let groupBySymbol: [String: ColorGroup] = {
        var map: [String: ColorGroup] = [:]
        map.reserveCapacity(orderedSymbols.count)
        for entry in groupedSymbols {
            for sym in entry.symbols {
                map[sym] = entry.group
            }
        }
        return map
    }()

    static func resolve(_ raw: String?) -> ResolvedIcon {
        guard let raw else { return .fallback }
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty, let group = groupBySymbol[normalized] else {
            return .fallback
        }
        return ResolvedIcon(symbolName: normalized, group: group)
    }
}

/// Minimalist two-density transcript card classification plus quiet whisper styling for ultra-short unsummarized clips.
enum TimelineCardDensity: Equatable, Sendable {
    /// Two-row card (`title` up to 2 lines + `lead` up to 2 lines, 16pt radius) for substantial recordings (>= 10m with lead).
    case summary
    /// Single-row card (`title`/snippet 1 line + duration, 14pt radius) for shorter recordings or pending summaries.
    case compact
    /// Cardless quiet single-line row (6pt dot on spine, still tappable) for ultra-short unsummarized fragments (< 30s).
    case whisper

    static let summaryMinDuration: TimeInterval = 10 * 60
    static let whisperMaxDuration: TimeInterval = 30
    static let whisperMaxCharacters: Int = 24

    static func resolve(
        hasSummaryBody: Bool,
        duration: TimeInterval,
        isWhisperCandidate: Bool = false
    ) -> TimelineCardDensity {
        if isWhisperCandidate { return .whisper }
        if hasSummaryBody && duration >= summaryMinDuration { return .summary }
        return .compact
    }
}

enum TimelineSpineLayout {
    static let timeWidth: CGFloat = 38
    static let timeNodeGap: CGFloat = 4
    static let nodeSize: CGFloat = 26
    static let railWidth: CGFloat = timeWidth + timeNodeGap + nodeSize // 68pt
    static let railGap: CGFloat = 8
    static let spineCenterX: CGFloat = timeWidth + timeNodeGap + nodeSize * 0.5 // 55pt
    static let spineLineWidth: CGFloat = 1
    static let summaryNodeTopInset: CGFloat = 10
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

enum TimelineSpineNode: Equatable {
    case icon(TranscriptIconCatalog.ResolvedIcon)
    case ambient(symbolName: String, color: Color)
    case dot
    case status(tone: TimelineStatusTone, pulsing: Bool)
}

enum TimelineSpineRailAlignment: Equatable {
    case top(CGFloat)
    case center
}

private struct TimelineSpineLineShape: Shape {
    let alignment: TimelineSpineRailAlignment
    let continuesFromPrevious: Bool
    let connected: Bool
    let bottomPadding: CGFloat

    func path(in rect: CGRect) -> Path {
        guard continuesFromPrevious || connected, rect.height > 0 else { return Path() }
        let anchorY: CGFloat = switch alignment {
        case .top(let topInset):
            topInset + TimelineSpineLayout.nodeSize * 0.5
        case .center:
            max(0, rect.height - bottomPadding) * 0.5
        }
        let startY: CGFloat = continuesFromPrevious ? 0 : anchorY
        let endY: CGFloat = connected ? rect.height : anchorY
        guard endY > startY else { return Path() }
        let x = TimelineSpineLayout.spineCenterX - TimelineSpineLayout.spineLineWidth * 0.5
        return Path(CGRect(x: x, y: startY, width: TimelineSpineLayout.spineLineWidth, height: endY - startY))
    }
}

/// Unified left timeline rail: right-aligned `HH:mm` clock + `26pt` concrete icon / ambient / dot node centered on a 1pt spine.
/// Never draws a stub above the first row (`continuesFromPrevious == false`) or below the last (`connected == false`).
struct TimelineSpineRail: View {
    let timeLabel: String
    let node: TimelineSpineNode
    let alignment: TimelineSpineRailAlignment
    let continuesFromPrevious: Bool
    let connected: Bool
    var canvasColor: Color = MoMoPalette.canvas
    var bottomPadding: CGFloat = 10

    var body: some View {
        VStack(spacing: 0) {
            switch alignment {
            case .top(let topInset):
                nodeRow
                    .padding(.top, topInset)
                Spacer(minLength: 0)
            case .center:
                Spacer(minLength: 0)
                nodeRow
                Spacer(minLength: 0)
            }
        }
        .padding(.bottom, bottomPadding)
        .frame(width: TimelineSpineLayout.railWidth)
        .frame(maxHeight: .infinity)
        .background {
            TimelineSpineLineShape(
                alignment: alignment,
                continuesFromPrevious: continuesFromPrevious,
                connected: connected,
                bottomPadding: bottomPadding
            )
            .fill(MoMoPalette.line)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var nodeRow: some View {
        HStack(spacing: TimelineSpineLayout.timeNodeGap) {
            Text(timeLabel)
                .font(.system(size: 11.5, weight: .regular))
                .monospacedDigit()
                .tracking(-0.15)
                .foregroundStyle(MoMoPalette.muted.opacity(0.74))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: TimelineSpineLayout.timeWidth, alignment: .trailing)

            nodeBadge
                .frame(width: TimelineSpineLayout.nodeSize, height: TimelineSpineLayout.nodeSize)
        }
        .frame(height: TimelineSpineLayout.nodeSize)
    }

    @ViewBuilder
    private var nodeBadge: some View {
        switch node {
        case .icon(let resolved):
            ZStack {
                Circle()
                    .fill(canvasColor)
                    .frame(width: TimelineSpineLayout.nodeSize + 6, height: TimelineSpineLayout.nodeSize + 6)
                Circle()
                    .fill(resolved.group.backgroundColor)
                    .frame(width: TimelineSpineLayout.nodeSize, height: TimelineSpineLayout.nodeSize)
                Image(systemName: resolved.symbolName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(resolved.group.foregroundColor)
            }
            .accessibilityHidden(true)

        case .ambient(let symbolName, let color):
            ZStack {
                Circle()
                    .fill(canvasColor)
                    .frame(width: 24, height: 24)
                Image(systemName: symbolName)
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(color)
            }
            .accessibilityHidden(true)

        case .dot:
            ZStack {
                Circle()
                    .fill(canvasColor)
                    .frame(width: 12, height: 12)
                Circle()
                    .fill(MoMoPalette.muted.opacity(0.45))
                    .frame(width: 6, height: 6)
            }
            .accessibilityHidden(true)

        case .status(let tone, let pulsing):
            let isLive = tone == .live
            ZStack {
                Circle()
                    .fill(canvasColor)
                    .frame(width: 18, height: 18)
                Circle()
                    .fill(isLive ? MoMoPalette.ink.opacity(0.16) : TimelineAccentColors.orange.opacity(0.22))
                    .frame(width: 13, height: 13)
                    .scaleEffect(isLive && pulsing ? 1.48 : 0.92)
                    .opacity(isLive && pulsing ? 0.14 : 0.7)
                Circle()
                    .fill(isLive ? MoMoPalette.ink.opacity(0.72) : TimelineAccentColors.orange.opacity(0.92))
                    .frame(width: 6, height: 6)
            }
            .accessibilityHidden(true)
        }
    }
}

/// Subtle tactile press style matching the minimalist card spec (`scale 0.986` on press).
struct TimelineCardPressableStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.986 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// Minimalist two-density transcript card row (plus whisper & live/alert status rows) on the vertical timeline spine.
struct TimelineTranscriptSpineRow: View {
    let timeLabel: String
    let title: String?
    let lead: String
    var icon: TranscriptIconCatalog.ResolvedIcon = .fallback
    var density: TimelineCardDensity = .compact
    var statusLabel: String? = nil
    var statusTone: TimelineStatusTone = .alert
    let trailingLabel: String?
    let isStatusTrailing: Bool
    let markCount: Int
    let connected: Bool
    let continuesFromPrevious: Bool
    var canvasColor: Color = MoMoPalette.canvas
    var bottomSpacing: CGFloat = 10

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var livePulse = false

    private var isStatusOnlyRow: Bool {
        let hasTitle = title.map { !$0.isEmpty } ?? false
        let hasStatus = statusLabel.map { !$0.isEmpty } ?? false
        return !hasTitle && lead.isEmpty && hasStatus
    }

    private var primaryHeadline: String {
        if let title, !title.isEmpty { return title }
        return lead
    }

    private var showsSummaryBody: Bool {
        guard density == .summary else { return false }
        let hasTitle = title.map { !$0.isEmpty } ?? false
        return hasTitle && !lead.isEmpty
    }

    private var rowBottomPadding: CGFloat {
        if isStatusOnlyRow { return min(bottomSpacing, 8) }
        if density == .whisper { return min(bottomSpacing, 6) }
        return bottomSpacing
    }

    private var railNode: TimelineSpineNode {
        if isStatusOnlyRow {
            return .status(tone: statusTone, pulsing: !reduceMotion && livePulse)
        }
        if density == .whisper {
            return .dot
        }
        return .icon(icon)
    }

    private var railAlignment: TimelineSpineRailAlignment {
        if !isStatusOnlyRow && showsSummaryBody {
            return .top(TimelineSpineLayout.summaryNodeTopInset)
        }
        return .center
    }

    private func updateLivePulse() {
        if isStatusOnlyRow, statusTone == .live, !reduceMotion {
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
                node: railNode,
                alignment: railAlignment,
                continuesFromPrevious: continuesFromPrevious,
                connected: connected,
                canvasColor: canvasColor,
                bottomPadding: rowBottomPadding
            )

            Group {
                if isStatusOnlyRow, let statusLabel {
                    statusOnlyContent(statusLabel)
                } else if density == .whisper {
                    whisperContent
                } else {
                    cardContent
                }
            }
            .padding(.bottom, rowBottomPadding)
        }
        .frame(maxWidth: .infinity, minHeight: density == .whisper && !isStatusOnlyRow ? 36 : 44, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(Rectangle())
        .onAppear { updateLivePulse() }
        .onChange(of: statusTone) { _, _ in updateLivePulse() }
        .onChange(of: isStatusOnlyRow) { _, _ in updateLivePulse() }
        .onChange(of: reduceMotion) { _, _ in updateLivePulse() }
        .onDisappear {
            withAnimation(nil) {
                livePulse = false
            }
        }
    }

    private func statusOnlyContent(_ statusText: String) -> some View {
        let isLive = statusTone == .live
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(statusText)
                .font(.system(size: 13, weight: isLive ? .regular : .medium))
                .tracking(-0.1)
                .foregroundStyle(isLive ? MoMoPalette.muted : TimelineAccentColors.orange)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)

            trailingMetaView
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
    }

    private var whisperContent: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(primaryHeadline)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(MoMoPalette.muted.opacity(0.78))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .frame(maxWidth: .infinity, alignment: .leading)

            trailingMetaView
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
    }

    private var cardContent: some View {
        let isSummaryCard = showsSummaryBody
        let cornerRadius: CGFloat = isSummaryCard ? 16 : 14
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        return VStack(alignment: .leading, spacing: isSummaryCard ? 5 : 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if !primaryHeadline.isEmpty {
                    Text(primaryHeadline)
                        .font(.system(size: isSummaryCard ? 14.6 : 14.2, weight: isSummaryCard ? .semibold : .medium))
                        .tracking(-0.18)
                        .lineSpacing(isSummaryCard ? 2 : 0)
                        .foregroundStyle(MoMoPalette.ink)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : (isSummaryCard ? 2 : 1))
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 0)
                }

                HStack(spacing: 6) {
                    if markCount > 0 {
                        HStack(spacing: 2.5) {
                            Image(systemName: "flag.fill")
                                .font(.system(size: 9, weight: .semibold))
                            Text("\(markCount)")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                        }
                        .foregroundStyle(TimelineAccentColors.orange.opacity(0.92))
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityLabel(String(localized: "\(markCount) 处标记"))
                    }
                    trailingMetaView
                }
                .layoutPriority(1)
            }

            if isSummaryCard {
                Text(lead)
                    .font(.system(size: 13, weight: .regular))
                    .lineSpacing(3)
                    .foregroundStyle(MoMoPalette.timelineSecondaryInk)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, isSummaryCard ? 12 : 11)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MoMoPalette.timelineCardFill, in: shape)
        .overlay {
            shape.strokeBorder(MoMoPalette.timelineCardBorder, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var trailingMetaView: some View {
        if let trailingLabel, !trailingLabel.isEmpty {
            Text(trailingLabel)
                .font(.system(size: 11.8, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(isStatusTrailing ? TimelineAccentColors.orange : MoMoPalette.muted.opacity(0.76))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .modifier(OptionalAccessibilityIdentifier(id: isStatusTrailing ? nil : "timeline.speechDuration"))
        }
    }
}

/// Compact ambient anchor row on the timeline spine (e.g. `07:46 🌅 日出`, `17:24 🌇 日落`, `全天 🔥 锻炼 45m`).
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
                node: .ambient(symbolName: symbolName, color: symbolColor),
                alignment: .center,
                continuesFromPrevious: continuesFromPrevious,
                connected: connected,
                canvasColor: canvasColor,
                bottomPadding: 8
            )

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MoMoPalette.muted)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let trailingLabel, !trailingLabel.isEmpty {
                    Text(trailingLabel)
                        .font(.system(size: 12, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(MoMoPalette.muted.opacity(0.76))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 4)
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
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
                    node: .dot,
                    alignment: .center,
                    continuesFromPrevious: false,
                    connected: connected,
                    canvasColor: canvasColor,
                    bottomPadding: 8
                )

                HStack(alignment: .center, spacing: 6) {
                    Text("凌晨记录 · \(count) 段")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted.opacity(0.72))

                    Spacer(minLength: 8)

                    Text(rangeLabel)
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(MoMoPalette.muted.opacity(0.72))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 4)
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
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

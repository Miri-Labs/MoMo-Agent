import SwiftUI
import MoMoAgentClient

enum LifeIllustrationPaper {
    static func fill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.145, green: 0.141, blue: 0.135)
            : Color(red: 0.985, green: 0.978, blue: 0.960)
    }
}

extension LifeIllustration {
    var stampExcerpt: String {
        if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            return summary
        }
        if let place = place?.trimmingCharacters(in: .whitespacesAndNewlines), !place.isEmpty {
            return place
        }
        return caption
    }

    var stampPlaceLabel: String? {
        guard let place = place?.trimmingCharacters(in: .whitespacesAndNewlines), !place.isEmpty else {
            return nil
        }
        return place
    }

    var compactPlaceLabel: String {
        if let place = stampPlaceLabel {
            if place.count > 5,
               let range = place.range(of: "·", options: .backwards) {
                let tail = place[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    return tail
                }
            }
            return place
        }
        return stampStartClock.replacingOccurrences(of: "\n", with: " ")
    }

    var stampStartClock: String {
        let zone = TimeZone(identifier: timezone) ?? .current
        var clock = Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        clock.timeZone = zone
        return Date(timeIntervalSince1970: windowStart).formatted(clock)
            + (crossesMidnight ? "\n" + String(localized: "跨午夜") : "")
    }

    var stickerAngle: Double {
        let index = id.utf8.reduce(0) { ($0 + Int($1)) % 4 }
        return [-2.8, -1.6, 1.8, 2.6][index]
    }
}

/// Geometric state & alpha-mask stops for the horizontal sticker strip's edge fade.
struct LifeIllustrationStripEdgeFade: Equatable, Sendable {
    let leading: Double
    let trailing: Double

    static let none = Self(leading: 0, trailing: 0)
    static let mapButtonSize: CGFloat = 28
    static let contentInset: CGFloat = 4
    /// Reserves 4pt inset + 12pt gap + 28pt map button so the final sticker clears the button at scroll end.
    static let trailingInsetWithMapButton: CGFloat = 44
    /// Kept <= (trailingInsetWithMapButton - mapButtonSize) = 16pt so the mask under the button hits alpha 0
    /// before any overflowing sticker reaches the button's leading edge.
    static let fadeRamp: CGFloat = 16

    private static let leadingFadeWidth: CGFloat = 24
    private static let trailingFadeWidth: CGFloat = 28
    private static let overflowEpsilon: CGFloat = 1

    static func resolve(
        contentOffsetX: CGFloat,
        contentWidth: CGFloat,
        containerWidth: CGFloat,
        leadingInset: CGFloat = 0,
        trailingInset: CGFloat = 0
    ) -> Self {
        guard containerWidth > 0 else { return .none }
        let maxOffset = contentWidth + leadingInset + trailingInset - containerWidth
        guard maxOffset > overflowEpsilon else { return .none }

        let leadingDistance = max(0, contentOffsetX + leadingInset)
        let trailingDistance = max(0, maxOffset - leadingDistance)
        return Self(
            leading: min(max(Double(leadingDistance / fadeRamp), 0), 1),
            trailing: min(max(Double(trailingDistance / fadeRamp), 0), 1)
        )
    }

    static func resolve(geometry: ScrollGeometry) -> Self {
        resolve(
            contentOffsetX: geometry.contentOffset.x,
            contentWidth: geometry.contentSize.width,
            containerWidth: geometry.containerSize.width,
            leadingInset: geometry.contentInsets.leading,
            trailingInset: geometry.contentInsets.trailing
        )
    }

    /// Monotonically ordered alpha-mask stops across `[0, 1]`.
    /// When `trailing == 1` and `hasMapButton`, `[width - mapButtonSize, width]` stays alpha `0`
    /// so overflowing stickers dissolve smoothly ahead of the map arrow.
    func maskStops(width: CGFloat, hasMapButton: Bool) -> [Gradient.Stop] {
        guard width > 0, leading > 0 || trailing > 0 else {
            return [.init(color: .black, location: 0), .init(color: .black, location: 1)]
        }

        let buttonZone: CGFloat = hasMapButton ? min(Self.mapButtonSize, width * 0.4) : 0
        let available = max(0, width - buttonZone)
        let leadW = leading > 0 ? min(Self.leadingFadeWidth, available * 0.45) : 0
        let trailW = trailing > 0 ? min(Self.trailingFadeWidth, max(0, available - leadW)) : 0

        let leadEnd = leadW / width
        let trailEnd = (width - buttonZone) / width
        let trailStart = max(leadEnd, (width - buttonZone - trailW) / width)

        var stops: [Gradient.Stop] = []
        if leading > 0, leadW > 0 {
            stops.append(.init(color: .black.opacity(1 - leading), location: 0))
            stops.append(.init(color: .black.opacity(1 - leading * 0.72), location: leadEnd * 0.35))
            stops.append(.init(color: .black.opacity(1 - leading * 0.25), location: leadEnd * 0.70))
            stops.append(.init(color: .black, location: leadEnd))
        } else {
            stops.append(.init(color: .black, location: 0))
        }

        if trailing > 0 {
            if trailStart > (stops.last?.location ?? 0) {
                stops.append(.init(color: .black, location: trailStart))
            }
            if trailEnd > trailStart {
                let span = trailEnd - trailStart
                stops.append(.init(color: .black.opacity(1 - trailing * 0.25), location: trailStart + span * 0.30))
                stops.append(.init(color: .black.opacity(1 - trailing * 0.72), location: trailStart + span * 0.65))
            }
            stops.append(.init(color: .black.opacity(1 - trailing), location: trailEnd))
            if trailEnd < 1 {
                stops.append(.init(color: .black.opacity(1 - trailing), location: 1))
            }
        } else {
            stops.append(.init(color: .black, location: 1))
        }
        return stops
    }
}

/// Standalone cardless die-cut sticker shelf placed between the Date Masthead and the chronological timeline spine.
/// Tapping any sticker or the trailing arrow opens the day's full-screen Journey Map / Sticker Viewer.
struct LifeIllustrationStripView: View {
    let items: [LifeIllustration]
    let store: LifeIllustrationStore
    var horizontalMargin: CGFloat? = nil
    let open: (LifeIllustration) -> Void
    var openMap: ((LifeIllustration) -> Void)? = nil
    let showSource: (LifeIllustration) -> Void
    let failure: (String) -> Void
    @State private var reportingIllustration: ContentReportTarget?
    @State private var edgeFade: LifeIllustrationStripEdgeFade = .none

    private var margin: CGFloat {
        if let horizontalMargin { return horizontalMargin }
        #if os(macOS)
        return 16
        #else
        return 24
        #endif
    }

    var body: some View {
        let reportStore = ContentSafetyReportStore.shared
        let ready = items.compactMap { item -> (LifeIllustration, URL)? in
            guard !reportStore.isHidden("illustration:\(item.id)"),
                  let url = store.imageURL(for: item) else { return nil }
            return (item, url)
        }
        let hasMapButton = ready.first != nil
        let trailingInset = hasMapButton
            ? LifeIllustrationStripEdgeFade.trailingInsetWithMapButton
            : LifeIllustrationStripEdgeFade.contentInset

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(Array(ready.enumerated()), id: \.element.0.id) { index, pair in
                    let (item, url) = pair
                    LifeIllustrationStickerShelfItem(
                        illustration: item,
                        thumbnailURL: url,
                        index: index,
                        open: { open(item) },
                        showSource: { showSource(item) },
                        report: {
                            reportingIllustration = ContentReportTarget(
                                id: "illustration:\(item.id)",
                                kind: .illustration
                            )
                        },
                        delete: {
                            Task {
                                do { try await store.delete(item) }
                                catch { failure(error.localizedDescription) }
                            }
                        }
                    )
                }
            }
            .padding(.leading, LifeIllustrationStripEdgeFade.contentInset)
            .padding(.trailing, trailingInset)
            .padding(.vertical, 4)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onScrollGeometryChange(for: LifeIllustrationStripEdgeFade.self) { geometry in
            LifeIllustrationStripEdgeFade.resolve(geometry: geometry)
        } action: { _, next in
            edgeFade = next
        }
        .mask {
            GeometryReader { proxy in
                LinearGradient(
                    stops: edgeFade.maskStops(width: proxy.size.width, hasMapButton: hasMapButton),
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
        }
        .overlay(alignment: .trailing) {
            if let first = ready.first?.0 {
                Button {
                    (openMap ?? open)(first)
                } label: {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MoMoPalette.muted.opacity(0.72))
                        .padding(.bottom, 14)
                        .frame(width: LifeIllustrationStripEdgeFade.mapButtonSize)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "打开全天足迹地图"))
                .accessibilityIdentifier("lifeIllustration.strip.map")
            }
        }
        .padding(.horizontal, margin)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("lifeIllustration.strip")
        .sheet(item: $reportingIllustration) { target in
            ContentReportSheet(target: target)
        }
    }
}

struct LifeIllustrationStickerShelfItem: View {
    static let artworkSize: CGFloat = 52
    static let itemWidth: CGFloat = 68

    let illustration: LifeIllustration
    let thumbnailURL: URL
    let index: Int
    let open: () -> Void
    let showSource: () -> Void
    var report: (() -> Void)? = nil
    let delete: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var accessibilitySummary: String {
        "\(String(localized: "生活插画"))，\(illustration.stampStartClock)，\(illustration.stampExcerpt)"
    }

    var body: some View {
        let shadowOpacity: Double = colorScheme == .dark ? 0.36 : 0.14
        Button(action: open) {
            VStack(spacing: 5) {
                LifeIllustrationImageView(url: thumbnailURL)
                    .frame(width: Self.artworkSize, height: Self.artworkSize)
                    .rotationEffect(.degrees(illustration.stickerAngle))
                    .shadow(color: .black.opacity(shadowOpacity), radius: 5, x: 0, y: 2)
                Text(illustration.compactPlaceLabel)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(MoMoPalette.muted.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: Self.itemWidth)
            }
            .frame(minWidth: 54, minHeight: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoMoPressableButtonStyle(scale: 0.96))
        .accessibilityLabel(accessibilitySummary)
        .accessibilityIdentifier("lifeIllustration.stamp.\(illustration.id)")
        .contextMenu {
            Button("查看依据", systemImage: "text.alignleft", action: showSource)
            if let report {
                Button("报告不当内容", systemImage: "flag", action: report)
            }
            Button("删除", systemImage: "trash", role: .destructive, action: delete)
        }
    }
}

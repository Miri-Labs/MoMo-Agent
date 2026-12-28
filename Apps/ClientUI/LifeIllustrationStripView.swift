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
        HStack(alignment: .center, spacing: 12) {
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
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)

            if let first = ready.first?.0 {
                Button {
                    (openMap ?? open)(first)
                } label: {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MoMoPalette.muted.opacity(0.72))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 14)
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

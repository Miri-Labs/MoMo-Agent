import SwiftUI
import MoMoAgentClient
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Lightweight Cross-Platform Image Cache

private final class InterestReadingImageCache: @unchecked Sendable {
    static let shared = InterestReadingImageCache()
    #if os(macOS)
    private let cache = NSCache<NSString, NSImage>()
    #else
    private let cache = NSCache<NSString, UIImage>()
    #endif

    init() {
        cache.countLimit = 32
    }

    #if os(macOS)
    func image(for url: URL) -> NSImage? {
        let key = url.path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let loaded = NSImage(contentsOf: url) else { return nil }
        cache.setObject(loaded, forKey: key)
        return loaded
    }
    #else
    func image(for url: URL) -> UIImage? {
        let key = url.path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let data = try? Data(contentsOf: url), let loaded = UIImage(data: data) else { return nil }
        cache.setObject(loaded, forKey: key)
        return loaded
    }
    #endif
}

// MARK: - Editorial Poster Palette (Light & Dark Mode)

private struct EditorialPosterTheme {
    let top: Color
    let bottom: Color
    let ink: Color
    let accent: Color

    static func theme(for seed: String, dark: Bool) -> EditorialPosterTheme {
        var hash: UInt64 = 14695981039346656037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let idx = Int(hash % 5)
        if dark {
            switch idx {
            case 0: // Terracotta Ink
                return EditorialPosterTheme(
                    top: Color(red: 0.19, green: 0.15, blue: 0.13),
                    bottom: Color(red: 0.13, green: 0.10, blue: 0.09),
                    ink: Color(red: 0.95, green: 0.91, blue: 0.86),
                    accent: Color(red: 0.84, green: 0.62, blue: 0.48)
                )
            case 1: // Moss Slate
                return EditorialPosterTheme(
                    top: Color(red: 0.13, green: 0.17, blue: 0.14),
                    bottom: Color(red: 0.09, green: 0.12, blue: 0.10),
                    ink: Color(red: 0.90, green: 0.94, blue: 0.91),
                    accent: Color(red: 0.56, green: 0.74, blue: 0.62)
                )
            case 2: // Midnight Fog
                return EditorialPosterTheme(
                    top: Color(red: 0.12, green: 0.15, blue: 0.20),
                    bottom: Color(red: 0.09, green: 0.11, blue: 0.15),
                    ink: Color(red: 0.90, green: 0.93, blue: 0.97),
                    accent: Color(red: 0.58, green: 0.70, blue: 0.85)
                )
            case 3: // Plum Paper
                return EditorialPosterTheme(
                    top: Color(red: 0.18, green: 0.13, blue: 0.15),
                    bottom: Color(red: 0.13, green: 0.09, blue: 0.11),
                    ink: Color(red: 0.95, green: 0.90, blue: 0.92),
                    accent: Color(red: 0.80, green: 0.58, blue: 0.65)
                )
            default: // Warm Ochre
                return EditorialPosterTheme(
                    top: Color(red: 0.18, green: 0.16, blue: 0.11),
                    bottom: Color(red: 0.12, green: 0.11, blue: 0.08),
                    ink: Color(red: 0.95, green: 0.92, blue: 0.85),
                    accent: Color(red: 0.82, green: 0.71, blue: 0.48)
                )
            }
        } else {
            switch idx {
            case 0: // Warm Terracotta Paper
                return EditorialPosterTheme(
                    top: Color(red: 0.97, green: 0.94, blue: 0.90),
                    bottom: Color(red: 0.92, green: 0.86, blue: 0.79),
                    ink: Color(red: 0.17, green: 0.13, blue: 0.10),
                    accent: Color(red: 0.65, green: 0.43, blue: 0.29)
                )
            case 1: // Soft Sage Linen
                return EditorialPosterTheme(
                    top: Color(red: 0.93, green: 0.96, blue: 0.93),
                    bottom: Color(red: 0.86, green: 0.90, blue: 0.86),
                    ink: Color(red: 0.12, green: 0.17, blue: 0.13),
                    accent: Color(red: 0.34, green: 0.50, blue: 0.39)
                )
            case 2: // Morning Slate Fog
                return EditorialPosterTheme(
                    top: Color(red: 0.93, green: 0.95, blue: 0.97),
                    bottom: Color(red: 0.86, green: 0.89, blue: 0.93),
                    ink: Color(red: 0.12, green: 0.16, blue: 0.21),
                    accent: Color(red: 0.33, green: 0.44, blue: 0.58)
                )
            case 3: // Dusty Rose Cream
                return EditorialPosterTheme(
                    top: Color(red: 0.96, green: 0.93, blue: 0.94),
                    bottom: Color(red: 0.91, green: 0.85, blue: 0.87),
                    ink: Color(red: 0.20, green: 0.12, blue: 0.15),
                    accent: Color(red: 0.61, green: 0.38, blue: 0.46)
                )
            default: // Pale Amber Paper
                return EditorialPosterTheme(
                    top: Color(red: 0.97, green: 0.95, blue: 0.89),
                    bottom: Color(red: 0.91, green: 0.87, blue: 0.77),
                    ink: Color(red: 0.18, green: 0.15, blue: 0.09),
                    accent: Color(red: 0.62, green: 0.50, blue: 0.26)
                )
            }
        }
    }
}

// MARK: - Main Section View ("与你关心有关")

struct InterestReadingSectionView: View {
    let store: InterestReadingStore
    var showsRefreshWhenEmpty: Bool = true
    var showsTopDivider: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shouldRender: Bool {
        !store.items.isEmpty || store.isGenerating || showsRefreshWhenEmpty
    }

    var body: some View {
        if shouldRender {
            VStack(alignment: .leading, spacing: 14) {
                if showsTopDivider {
                    Rectangle()
                        .fill(MoMoPalette.borderSubtle)
                        .frame(height: 0.6)
                        .padding(.top, 4)
                }

                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("与你关心有关")
                            .font(.system(size: 14.5, weight: .semibold))
                            .tracking(-0.1)
                            .foregroundStyle(MoMoPalette.ink)
                        if !store.items.isEmpty {
                            Text("基于你近期真实关注与对话脉络挑选的延伸阅读")
                                .font(.system(size: 11.5))
                                .foregroundStyle(MoMoPalette.muted)
                        }
                    }
                    Spacer(minLength: 8)

                    if store.isConfigured {
                        Button {
                            Task { await store.triggerServerRefresh() }
                        } label: {
                            HStack(spacing: 4) {
                                if store.isGenerating || store.isRefreshing {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.85)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 10.5, weight: .medium))
                                }
                                Text(store.isGenerating ? "策展中…" : (store.items.isEmpty ? "发现阅读" : "换一批"))
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(MoMoPalette.muted)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(MoMoPalette.hoverFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isGenerating || store.isRefreshing)
                        .help("根据最新脉络重新发现延伸阅读")
                        .accessibilityIdentifier("briefing.interestReading.refresh")
                    }
                }

                if store.items.isEmpty {
                    if store.isGenerating {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在结合你近期的录音、日志与关心线索检索并实读验证…")
                                .font(.system(size: 12.5))
                                .foregroundStyle(MoMoPalette.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 16)
                        .background(MoMoPalette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else if showsRefreshWhenEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "text.book.closed")
                                .font(.system(size: 13))
                                .foregroundStyle(MoMoPalette.muted.opacity(0.7))
                            Text(store.hasLoaded ? "今天暂时没有足够匹配的精选文章，或已被全部收起。" : "点右上角「发现阅读」，MoMo 会结合你近期的真实脉络联网挑选 2–4 篇精选阅读。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(MoMoPalette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                        .background(MoMoPalette.surface.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                } else {
                    #if os(macOS)
                    LazyVGrid(
                        columns: [GridItem(store.items.count == 1 ? .flexible() : .adaptive(minimum: 265, maximum: 420), spacing: 16, alignment: .top)],
                        alignment: .leading,
                        spacing: 18
                    ) {
                        ForEach(store.items) { item in
                            InterestReadingCardView(item: item, store: store)
                        }
                    }
                    #else
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(store.items) { item in
                            InterestReadingCardView(item: item, store: store)
                        }
                    }
                    #endif
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: store.items.map(\.id))
            .accessibilityIdentifier("briefing.interestReading.section")
        }
    }
}

// MARK: - Editorial Magazine Reading Card

struct InterestReadingCardView: View {
    let item: InterestReadingItem
    let store: InterestReadingStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var isDark: Bool { colorScheme == .dark }

    private var coverURL: URL? {
        store.coverImageURL(for: item)
    }

    private var hasCoverPhoto: Bool {
        guard let url = coverURL else { return false }
        return InterestReadingImageCache.shared.image(for: url) != nil
    }

    private var metadataLine: String {
        var parts: [String] = []
        if !item.source.isEmpty {
            parts.append(item.source)
        }
        if let mins = item.minutes, mins > 0 {
            parts.append("\(mins) 分钟")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button {
                openCard()
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    cardVisual
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(
                                    isHovered ? MoMoPalette.borderStrong : MoMoPalette.borderSubtle,
                                    lineWidth: 0.6
                                )
                        }

                    VStack(alignment: .leading, spacing: 5) {
                        // When showing a cover photo, lead with the editorial `hook`.
                        // When showing the Serif poster (which already showcases `hook` large), show `title` below so text never repeats.
                        Text(hasCoverPhoto ? item.hook : item.title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .tracking(-0.1)
                            .lineSpacing(2.5)
                            .foregroundStyle(MoMoPalette.ink)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)

                        if !item.reason.isEmpty {
                            Text(item.reason)
                                .font(.system(size: 12.5, weight: .regular))
                                .lineSpacing(3)
                                .foregroundStyle(MoMoPalette.muted)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 6) {
                            if !metadataLine.isEmpty {
                                Text(metadataLine)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(MoMoPalette.muted.opacity(0.82))
                                    .lineLimit(1)
                            }
                            if item.opened {
                                Text("· 已读")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(MoMoPalette.muted.opacity(0.65))
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(isHovered ? MoMoPalette.ink : MoMoPalette.muted.opacity(0.5))
                                .accessibilityHidden(true)
                        }
                        .padding(.top, 2)
                    }
                    .padding(.horizontal, 2)
                    .multilineTextAlignment(.leading)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(isDark ? MoMoPalette.surface.opacity(0.55) : MoMoPalette.paper)
                        .shadow(
                            color: isDark ? .clear : Color.black.opacity(isHovered ? 0.065 : 0.03),
                            radius: isHovered ? 12 : 6,
                            x: 0,
                            y: isHovered ? 4 : 2
                        )
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            isHovered ? MoMoPalette.borderStrong : MoMoPalette.borderDefault,
                            lineWidth: isHovered ? 0.75 : 0.55
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("briefing.interestReading.card.\(item.id)")
            .accessibilityLabel("\(item.hook)，\(item.source)")
            .accessibilityHint(item.reason)

            // Subtle top-right dismiss button (Dayflow negative feedback loop)
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    store.dismiss(item)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(hasCoverPhoto ? Color.white.opacity(0.92) : MoMoPalette.ink.opacity(0.75))
                    .frame(width: 24, height: 24)
                    .background(
                        Circle()
                            .fill(hasCoverPhoto ? Color.black.opacity(0.42) : MoMoPalette.paper.opacity(0.78))
                    )
                    .overlay {
                        Circle()
                            .strokeBorder(Color.white.opacity(hasCoverPhoto ? 0.2 : 0.35), lineWidth: 0.5)
                    }
                    #if os(macOS)
                    .frame(width: 30, height: 30)
                    .opacity(isHovered ? 0.98 : 0.42)
                    #else
                    .frame(width: 38, height: 38)
                    .opacity(0.88)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(14)
            .help("不感兴趣，以后少推类似内容")
            .accessibilityLabel("关闭推荐：\(item.title)")
            .accessibilityIdentifier("briefing.interestReading.dismiss.\(item.id)")
        }
        #if os(macOS)
        .scaleEffect(isHovered && !reduceMotion ? 1.01 : 1.0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isHovered)
        .onHover { isHovered = $0 }
        #endif
    }

    @ViewBuilder
    private var cardVisual: some View {
        // Fixed 1.91:1 magazine frame so scaledToFill never overflows horizontal bounds.
        Color.clear
            .aspectRatio(1.91, contentMode: .fit)
            .overlay {
                if let url = coverURL, let platformImage = InterestReadingImageCache.shared.image(for: url) {
                    ZStack(alignment: .topTrailing) {
                        #if os(macOS)
                        Image(nsImage: platformImage)
                            .resizable()
                            .scaledToFill()
                        #else
                        Image(uiImage: platformImage)
                            .resizable()
                            .scaledToFill()
                        #endif

                        // Gentle top-right scrim for dismiss button legibility
                        LinearGradient(
                            colors: [Color.black.opacity(0.28), Color.clear],
                            startPoint: .topTrailing,
                            endPoint: .center
                        )
                        .allowsHitTesting(false)
                    }
                } else {
                    editorialPoster
                }
            }
            .clipped()
    }

    private var editorialPoster: some View {
        let theme = EditorialPosterTheme.theme(for: item.topicSlug.isEmpty ? item.id : item.topicSlug, dark: isDark)
        return ZStack(alignment: .topLeading) {
            LinearGradient(
                colors: [theme.top, theme.bottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Soft editorial radial glow in the lower-right
            RadialGradient(
                colors: [theme.accent.opacity(isDark ? 0.18 : 0.15), .clear],
                center: .bottomTrailing,
                startRadius: 8,
                endRadius: 190
            )

            VStack(alignment: .leading, spacing: 8) {
                Capsule()
                    .fill(theme.accent.opacity(0.65))
                    .frame(width: 24, height: 2.5)

                Spacer(minLength: 2)

                Text(item.hook)
                    .font(.system(size: 18, weight: .semibold, design: .serif))
                    .lineSpacing(4)
                    .foregroundStyle(theme.ink)
                    .lineLimit(3)
                    .minimumScaleFactor(0.84)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 2)

                if !item.source.isEmpty {
                    Text(item.source.uppercased())
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(theme.ink.opacity(0.55))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .padding(.trailing, 22)
        }
    }

    private func openCard() {
        store.markOpened(item)
        guard let url = item.directURL else { return }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        openURL(url)
        #endif
    }
}

// MARK: - Compact Morning Briefing + Interest Reading Entry Pill (Chat Home)

struct MorningBriefingEntryPill: View {
    let headline: String?
    let readingCount: Int
    let isGeneratingReading: Bool
    let onOpen: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var labelText: String {
        if readingCount > 0 {
            return "晨间简报 · 与你关心有关 \(readingCount) 篇"
        }
        if isGeneratingReading {
            return "晨间简报 · 正在精选今日阅读…"
        }
        if let headline, !headline.isEmpty {
            return headline
        }
        return "查看今日晨间简报"
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 7) {
                Image(systemName: readingCount > 0 ? "sparkles" : "sun.horizon")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MoMoPalette.ink.opacity(0.75))
                Text(labelText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MoMoPalette.ink.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MoMoPalette.muted.opacity(0.75))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                (colorScheme == .dark ? MoMoPalette.surface.opacity(0.65) : MoMoPalette.paper),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isHovered ? MoMoPalette.borderStrong : MoMoPalette.borderDefault,
                        lineWidth: 0.6
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
        .accessibilityIdentifier("assistant.morningBriefingEntry")
    }
}

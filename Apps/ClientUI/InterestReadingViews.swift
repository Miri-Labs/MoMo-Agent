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
            VStack(alignment: .leading, spacing: sectionSpacing) {
                if showsTopDivider {
                    Rectangle()
                        .fill(MoMoPalette.borderSubtle)
                        .frame(height: 0.6)
                        .padding(.top, 4)
                }

                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("与你关心有关")
                            #if os(iOS)
                            .font(.system(size: 19, weight: .bold))
                            .tracking(-0.3)
                            #else
                            .font(.system(size: 15.5, weight: .semibold))
                            .tracking(-0.15)
                            #endif
                            .foregroundStyle(MoMoPalette.ink)
                        if !store.items.isEmpty {
                            Text("基于你近期真实关注与对话脉络挑选的延伸阅读")
                                #if os(iOS)
                                .font(.system(size: 13))
                                #else
                                .font(.system(size: 11.5))
                                #endif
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
                                        #if os(iOS)
                                        .font(.system(size: 11.5, weight: .medium))
                                        #else
                                        .font(.system(size: 10.5, weight: .medium))
                                        #endif
                                }
                                Text(store.isGenerating ? "策展中…" : (store.items.isEmpty ? "发现阅读" : "换一批"))
                                    #if os(iOS)
                                    .font(.system(size: 12.5, weight: .medium))
                                    #else
                                    .font(.system(size: 11.5, weight: .medium))
                                    #endif
                            }
                            .foregroundStyle(MoMoPalette.muted)
                            #if os(iOS)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            #else
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            #endif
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
                                #if os(iOS)
                                .font(.system(size: 14))
                                #else
                                .font(.system(size: 12.5))
                                #endif
                                .foregroundStyle(MoMoPalette.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 16)
                        .background(MoMoPalette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    } else if showsRefreshWhenEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "text.book.closed")
                                #if os(iOS)
                                .font(.system(size: 15))
                                #else
                                .font(.system(size: 13))
                                #endif
                                .foregroundStyle(MoMoPalette.muted.opacity(0.7))
                            Text(store.hasLoaded ? "今天暂时没有足够匹配的精选文章，或已被全部收起。" : "点右上角「发现阅读」，MoMo 会结合你近期的真实脉络联网挑选 2–4 篇精选阅读。")
                                #if os(iOS)
                                .font(.system(size: 14))
                                .lineSpacing(3.5)
                                #else
                                .font(.system(size: 12.5))
                                #endif
                                .foregroundStyle(MoMoPalette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .background(MoMoPalette.surface.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                } else {
                    #if os(macOS)
                    LazyVGrid(
                        columns: store.items.count == 1
                            ? [GridItem(.flexible(), alignment: .top)]
                            : [
                                GridItem(.flexible(), spacing: 28, alignment: .top),
                                GridItem(.flexible(), alignment: .top),
                            ],
                        alignment: .leading,
                        spacing: 26
                    ) {
                        ForEach(store.items) { item in
                            InterestReadingCardView(item: item, store: store)
                        }
                    }
                    #else
                    LazyVStack(alignment: .leading, spacing: 30) {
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

    private var sectionSpacing: CGFloat {
        #if os(iOS)
        return 18
        #else
        return 14
        #endif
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
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                Button {
                    openCard()
                } label: {
                    cardVisual
                        .clipShape(RoundedRectangle(cornerRadius: coverCornerRadius, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: coverCornerRadius, style: .continuous)
                                .strokeBorder(
                                    isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.08),
                                    lineWidth: 1
                                )
                        }
                        .shadow(
                            color: isDark ? Color.black.opacity(0.28) : Color.black.opacity(0.07),
                            radius: 6,
                            x: 0,
                            y: 3
                        )
                        #if os(macOS)
                        .scaleEffect(isHovered && !reduceMotion ? 1.02 : 1.0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("briefing.interestReading.card.\(item.id)")
                .accessibilityLabel("\(item.hook)，\(item.source)")
                .accessibilityHint(item.reason)

                // Subtle top-right dismiss button inside picture corner (appears cleanly on hover on Mac)
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        store.dismiss(item)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(hasCoverPhoto ? Color.white.opacity(0.95) : MoMoPalette.ink.opacity(0.72))
                        .frame(width: 26, height: 26)
                        .background(
                            Circle()
                                .fill(hasCoverPhoto ? Color.black.opacity(0.45) : MoMoPalette.paper.opacity(0.82))
                        )
                        .overlay {
                            Circle()
                                .strokeBorder(Color.white.opacity(hasCoverPhoto ? 0.22 : 0.4), lineWidth: 0.6)
                        }
                        #if os(macOS)
                        .frame(width: 28, height: 28)
                        .opacity(isHovered ? 0.96 : 0.0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
                        #else
                        .frame(width: 36, height: 36)
                        .opacity(0.86)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(8)
                .help("不感兴趣，以后少推类似内容")
                .accessibilityLabel("关闭推荐：\(item.title)")
                .accessibilityIdentifier("briefing.interestReading.dismiss.\(item.id)")
            }
            #if os(iOS)
            .padding(.bottom, 14)
            #else
            .padding(.bottom, 12)
            #endif

            Button {
                openCard()
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    // When showing a cover photo, lead with the editorial `hook`.
                    // When showing the editorial poster (which already showcases `hook` large), show `title` below so text never repeats.
                    Text(hasCoverPhoto ? item.hook : item.title)
                        #if os(iOS)
                        .font(.system(size: 17.5, weight: .semibold))
                        .tracking(-0.25)
                        .lineSpacing(3.5)
                        #else
                        .font(.system(size: 15.5, weight: .semibold))
                        .tracking(-0.14)
                        .lineSpacing(2.5)
                        #endif
                        .foregroundStyle(MoMoPalette.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    if !item.reason.isEmpty {
                        Text(item.reason)
                            #if os(iOS)
                            .font(.system(size: 14.5, weight: .regular))
                            .lineSpacing(4)
                            .padding(.top, 6)
                            #else
                            .font(.system(size: 13, weight: .regular))
                            .lineSpacing(3)
                            .padding(.top, 4)
                            #endif
                            .foregroundStyle(MoMoPalette.muted)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 6) {
                        if !metadataLine.isEmpty {
                            Text(metadataLine)
                                #if os(iOS)
                                .font(.system(size: 12.5, weight: .medium))
                                #else
                                .font(.system(size: 12, weight: .regular))
                                #endif
                                .foregroundStyle(MoMoPalette.muted.opacity(0.78))
                                .lineLimit(1)
                        }
                        if item.opened {
                            Text("· 已读")
                                #if os(iOS)
                                .font(.system(size: 12, weight: .regular))
                                #else
                                .font(.system(size: 11.5, weight: .regular))
                                #endif
                                .foregroundStyle(MoMoPalette.muted.opacity(0.6))
                        }
                    }
                    #if os(iOS)
                    .padding(.top, 8)
                    #else
                    .padding(.top, 5)
                    #endif
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(macOS)
        .onHover { hovering in
            guard hovering != isHovered else { return }
            isHovered = hovering
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        .onDisappear {
            if isHovered {
                isHovered = false
                NSCursor.pop()
            }
        }
        .help(item.title)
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

    private var coverCornerRadius: CGFloat {
        #if os(iOS)
        return 14
        #else
        return 10
        #endif
    }

    private var editorialPoster: some View {
        let theme = EditorialPosterTheme.theme(for: item.topicSlug.isEmpty ? item.id : item.topicSlug, dark: isDark)
        return ZStack(alignment: .leading) {
            LinearGradient(
                colors: [theme.top, theme.bottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [theme.accent.opacity(isDark ? 0.18 : 0.15), .clear],
                center: .bottomTrailing,
                startRadius: 8,
                endRadius: 220
            )

            VStack(alignment: .leading, spacing: 0) {
                Capsule()
                    .fill(theme.accent.opacity(0.75))
                    .frame(width: 26, height: 2.5)
                    .padding(.bottom, 12)

                Text(item.hook)
                    #if os(iOS)
                    .font(.system(size: 20.5, weight: .bold))
                    .tracking(-0.3)
                    .lineSpacing(5.5)
                    #else
                    .font(.system(size: 20, weight: .semibold))
                    .tracking(-0.2)
                    .lineSpacing(5)
                    #endif
                    .foregroundStyle(theme.ink)
                    .lineLimit(3)
                    .minimumScaleFactor(0.76)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 8)

                if !item.source.isEmpty {
                    Text(item.source.uppercased())
                        .font(.system(size: 10.5, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(theme.accent.opacity(0.9))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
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

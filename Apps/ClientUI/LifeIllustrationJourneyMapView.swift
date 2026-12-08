import CoreLocation
import MapKit
import MoMoAgentClient
import SwiftUI
#if os(iOS)
import UIKit
#endif

enum LifeIllustrationDisplayMode: String, Hashable {
    case stickers
    case map
}

struct LifeIllustrationJourneyMapView: View {
    let store: LifeIllustrationStore
    let initialID: String
    var referenceDay: String? = nil
    var initialMode: LifeIllustrationDisplayMode = .stickers
    var close: (() -> Void)? = nil
    let showSource: (LifeIllustration) -> Void

    @State private var mode: LifeIllustrationDisplayMode
    @State private var hasMountedMap: Bool
    @State private var selectedRecordID: String
    @State private var projection = JourneyProjection()
    @State private var resolvedPlaces: [String: String] = [:]
    @State private var mapCommand: JourneyMapCommand?
    @State private var failure: String?
    @State private var layoutCache = JourneyDayLayoutCache()
    @State private var isStickerZoomed = false
    @State private var cardDragX: CGFloat = 0
    @State private var suppressCardTapUntil: TimeInterval = 0
    @State private var hapticModeTick = 0
    @State private var hapticCardTick = 0

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        store: LifeIllustrationStore,
        initialID: String,
        referenceDay: String? = nil,
        initialMode: LifeIllustrationDisplayMode = .stickers,
        close: (() -> Void)? = nil,
        showSource: @escaping (LifeIllustration) -> Void
    ) {
        self.store = store
        self.initialID = initialID
        self.referenceDay = referenceDay
        self.initialMode = initialMode
        self.close = close
        self.showSource = showSource
        _mode = State(initialValue: initialMode)
        _hasMountedMap = State(initialValue: initialMode == .map)
        _selectedRecordID = State(initialValue: initialID)
    }

    private var resolvedDay: JourneyDaySnapshot {
        let day = referenceDay ?? store.items.first { $0.id == initialID }?.primaryDay ?? ""
        let rawItems: [LifeIllustration]
        if let referenceDay, !referenceDay.isEmpty {
            let ready = store.readyItems(forDay: referenceDay)
            rawItems = ready.isEmpty
                ? store.items.filter { $0.belongs(to: referenceDay) }.sorted { $0.windowStart < $1.windowStart }
                : ready
        } else {
            rawItems = store.items.filter { $0.belongs(to: day) }.sorted { $0.windowStart < $1.windowStart }
        }
        return layoutCache.snapshot(for: day, items: rawItems, store: store)
    }

    private var items: [LifeIllustration] { resolvedDay.items }

    var body: some View {
        let snapshot = resolvedDay
        let hasGeographic = snapshot.stops.contains { $0.coordinate != nil }
        let effectiveMode: LifeIllustrationDisplayMode = hasGeographic ? mode : .stickers
        let featured = featuredItem(in: snapshot.items)

        Group {
            #if os(iOS)
            NavigationStack {
                mainCanvas(
                    snapshot: snapshot,
                    featured: featured,
                    hasGeographic: hasGeographic,
                    effectiveMode: effectiveMode
                )
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                .lifeIllustrationHideTopScrollEdge()
                .toolbarVisibility(effectiveMode == .stickers && isStickerZoomed ? .hidden : .visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: closeExperience) {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("关闭")
                        .accessibilityIdentifier(effectiveMode == .map ? "lifeIllustration.map.close" : "lifeIllustration.viewer.close")
                    }

                    ToolbarItem(placement: .principal) {
                        if hasGeographic {
                            nativePeerModePicker(snapshot: snapshot)
                        } else {
                            Text(dayTitle(day: snapshot.day))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(MoMoPalette.muted)
                                .lineLimit(1)
                        }
                    }

                    if let featured {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            if let url = store.imageURL(for: featured, thumbnail: false) {
                                ShareLink(item: url) {
                                    Image(systemName: "square.and.arrow.up")
                                }
                                .accessibilityLabel("分享")
                                .accessibilityIdentifier("lifeIllustration.viewer.share")
                            }

                            Menu {
                                Button("查看转录", systemImage: "text.alignleft") {
                                    closeExperience()
                                    showSource(featured)
                                }
                                Button("删除", systemImage: "trash", role: .destructive) {
                                    delete(featured)
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                            }
                            .accessibilityLabel("更多")
                            .accessibilityIdentifier("lifeIllustration.viewer.more")
                        }
                    }
                }
            }
            .tint(MoMoPalette.ink)
            #else
            mainCanvas(
                snapshot: snapshot,
                featured: featured,
                hasGeographic: hasGeographic,
                effectiveMode: effectiveMode
            )
            #endif
        }
        .sensoryFeedback(.selection, trigger: hapticModeTick)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.65), trigger: hapticCardTick)
        .task(id: snapshot.stops.map { "\($0.id):\($0.place ?? "")" }.joined(separator: "|")) {
            await resolveMissingPlaceNames(stops: snapshot.stops)
        }
        .task(id: "\(snapshot.signature)|\(colorScheme == .dark ? 1 : 0)|\(hasMountedMap ? 1 : 0)") {
            guard hasGeographic else { return }
            let isDark = colorScheme == .dark
            let scale = max(2, displayScale)
            for stop in snapshot.stops where stop.coordinate != nil {
                if Task.isCancelled { return }
                for item in stop.illustrations {
                    if Task.isCancelled { return }
                    if let url = snapshot.artworkURLs[item.id] {
                        await JourneyMarkerImageCache.shared.prewarm(url: url, isDark: isDark, scale: scale)
                    }
                }
            }
        }
        .task(id: featured?.id) {
            guard let featured, let fullURL = store.imageURL(for: featured, thumbnail: false) else { return }
            _ = await LifeIllustrationImageCache.shared.loadArtwork(fullURL)
        }
        .onChange(of: initialID) { _, id in
            selectedRecordID = id
        }
        .onChange(of: items.map(\.id)) { _, ids in
            if ids.isEmpty {
                closeExperience()
            } else if !ids.contains(selectedRecordID), let first = ids.first {
                selectedRecordID = first
            }
            if !snapshot.stops.contains(where: { $0.coordinate != nil }) && mode == .map {
                mode = .stickers
            }
        }
        .alert("操作未完成", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func mainCanvas(
        snapshot: JourneyDaySnapshot,
        featured: LifeIllustration?,
        hasGeographic: Bool,
        effectiveMode: LifeIllustrationDisplayMode
    ) -> some View {
        GeometryReader { geometry in
            let safeTop = geometry.safeAreaInsets.top
            let safeBottom = geometry.safeAreaInsets.bottom
            #if os(iOS)
            let topChromeHeight: CGFloat = 0
            let stickerTopInset: CGFloat = 6
            let floatingCardReserve: CGFloat = 204
            #else
            let topChromeHeight: CGFloat = 58
            let stickerTopInset: CGFloat = topChromeHeight + 4
            let floatingCardReserve: CGFloat = 176
            #endif
            let mapInsets = EdgeInsets(
                top: safeTop + topChromeHeight + 28,
                leading: 48,
                bottom: safeBottom + floatingCardReserve + 22,
                trailing: 64
            )

            ZStack {
                // Keep MapKit surface warm once opened so switching 贴纸 ⇄ 地图 has zero reload flicker.
                if hasGeographic && (hasMountedMap || effectiveMode == .map) {
                    mapSurfaceLayer(snapshot: snapshot, featured: featured, insets: mapInsets)
                        .opacity(effectiveMode == .map ? 1 : 0)
                        .allowsHitTesting(effectiveMode == .map)
                        .accessibilityHidden(effectiveMode != .map)
                }

                // Peer View 1: A3 Pure Bare Sticker Stack
                if effectiveMode == .stickers {
                    LifeIllustrationStickerStage(
                        store: store,
                        items: snapshot.items,
                        selection: selectionBinding(in: snapshot.items),
                        dayTitle: dayTitle(day: snapshot.day),
                        topChromeInset: stickerTopInset,
                        showDayInSubtitle: hasGeographic,
                        onZoomChanged: { isStickerZoomed = $0 },
                        onShowSource: { source in
                            closeExperience()
                            showSource(source)
                        },
                        onDelete: { delete($0) }
                    )
                    #if os(iOS)
                    .background {
                        VerticalPullDismissInstaller(enabled: !isStickerZoomed) {
                            closeExperience()
                        }
                    }
                    #endif
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LifeIllustrationStickerPalette.canvas(for: colorScheme).ignoresSafeArea())
            #if os(macOS)
            .overlay(alignment: .top) {
                floatingTopBar(
                    snapshot: snapshot,
                    featured: featured,
                    hasGeographic: hasGeographic,
                    effectiveMode: effectiveMode
                )
                .opacity(effectiveMode == .stickers && isStickerZoomed ? 0.14 : 1)
                .animation(.easeOut(duration: 0.18), value: isStickerZoomed)
            }
            #endif
            .overlay(alignment: .topTrailing) {
                if effectiveMode == .map && !projection.mapLoaded && !projection.mapFailed {
                    ProgressView()
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 36, height: 36)
                        .lifeIllustrationGlassCircle(interactive: false)
                        .padding(.top, topChromeHeight + 10)
                        .padding(.trailing, 16)
                        .accessibilityLabel("载入地图")
                        .accessibilityIdentifier("lifeIllustration.map.loading")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if effectiveMode == .map {
                    mapZoomControls
                        .padding(.trailing, 16)
                        #if os(iOS)
                        .padding(.bottom, 198)
                        #else
                        .padding(.bottom, 184)
                        #endif
                        .allowsHitTesting(effectiveMode == .map)
                }
            }
            .overlay(alignment: .bottom) {
                if effectiveMode == .map {
                    floatingStopCard(snapshot: snapshot, featured: featured, width: geometry.size.width)
                        .padding(.horizontal, 16)
                        #if os(iOS)
                        .padding(.bottom, 10)
                        #else
                        .padding(.bottom, 18)
                        #endif
                        .allowsHitTesting(effectiveMode == .map)
                }
            }
        }
    }

    private func modeSelectionBinding(snapshot: JourneyDaySnapshot) -> Binding<LifeIllustrationDisplayMode> {
        Binding(
            get: { mode },
            set: { next in
                switchMode(to: next)
                if next == .map,
                   let featured = featuredItem(in: snapshot.items),
                   let stop = snapshot.stops.first(where: { $0.contains(id: featured.id) }),
                   stop.coordinate != nil,
                   projection.cameraCustomized {
                    sendMapCommand(.revealStop(stop.id))
                }
            }
        )
    }

    private func nativePeerModePicker(snapshot: JourneyDaySnapshot) -> some View {
        #if os(iOS)
        NativeGlassModeSegmentedControl(
            selection: modeSelectionBinding(snapshot: snapshot),
            stickersTitle: String(localized: "贴纸"),
            mapTitle: String(localized: "地图")
        )
        .frame(width: 152)
        #else
        Picker("视图", selection: modeSelectionBinding(snapshot: snapshot)) {
            Text("贴纸")
                .tag(LifeIllustrationDisplayMode.stickers)
                .accessibilityIdentifier("lifeIllustration.mode.stickers")
            Text("地图")
                .tag(LifeIllustrationDisplayMode.map)
                .accessibilityIdentifier("lifeIllustration.mode.map")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 148)
        .overlay {
            Group {
                Button("") { modeSelectionBinding(snapshot: snapshot).wrappedValue = .stickers }
                    .keyboardShortcut("1", modifiers: .command)
                Button("") { modeSelectionBinding(snapshot: snapshot).wrappedValue = .map }
                    .keyboardShortcut("2", modifiers: .command)
            }
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        #endif
    }

    // MARK: - macOS Floating Top Chrome

    #if os(macOS)
    private func floatingTopBar(
        snapshot: JourneyDaySnapshot,
        featured: LifeIllustration?,
        hasGeographic: Bool,
        effectiveMode: LifeIllustrationDisplayMode
    ) -> some View {
        LifeIllustrationGlassContainer(spacing: 10) {
            ZStack {
                HStack(spacing: 8) {
                    Button(action: closeExperience) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MoMoPalette.ink)
                            .frame(width: glassButtonSize, height: glassButtonSize)
                            .contentShape(Circle())
                            .lifeIllustrationGlassCircle(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("返回")
                    .help("返回")
                    .accessibilityIdentifier(effectiveMode == .map ? "lifeIllustration.map.close" : "lifeIllustration.viewer.close")

                    Spacer(minLength: 8)

                    if let featured {
                        trailingActionChrome(for: featured)
                    }
                }

                if hasGeographic {
                    nativePeerModePicker(snapshot: snapshot)
                } else {
                    Text(dayTitle(day: snapshot.day))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .frame(height: 54)
    }

    @ViewBuilder
    private func trailingActionChrome(for featured: LifeIllustration) -> some View {
        HStack(spacing: 8) {
            if let url = store.imageURL(for: featured, thumbnail: false) {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: trailingIconSize, weight: .medium))
                        .foregroundStyle(MoMoPalette.ink)
                        .frame(width: glassButtonSize, height: glassButtonSize)
                        .contentShape(Circle())
                        .lifeIllustrationGlassCircle(interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("分享")
                .help("分享贴纸")
                .accessibilityIdentifier("lifeIllustration.viewer.share")
            }

            Menu {
                Button("查看转录", systemImage: "text.alignleft") {
                    closeExperience()
                    showSource(featured)
                }
                Button("删除", systemImage: "trash", role: .destructive) {
                    delete(featured)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: trailingIconSize, weight: .semibold))
                    .foregroundStyle(MoMoPalette.ink)
                    .frame(width: glassButtonSize, height: glassButtonSize)
                    .contentShape(Circle())
                    .lifeIllustrationGlassCircle(interactive: true)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel("更多")
            .accessibilityIdentifier("lifeIllustration.viewer.more")
        }
    }

    private var glassButtonSize: CGFloat { 32 }
    private var trailingIconSize: CGFloat { 13.5 }
    #endif

    // MARK: - Full-Bleed Map Surface & Floating Chrome

    private func mapSurfaceLayer(
        snapshot: JourneyDaySnapshot,
        featured: LifeIllustration?,
        insets: EdgeInsets
    ) -> some View {
        let placeTitles = Dictionary(uniqueKeysWithValues: snapshot.stops.compactMap { stop -> (String, String)? in
            guard let place = displayPlace(for: stop), !place.isEmpty else { return nil }
            return (stop.id, place)
        })
        return LifeIllustrationMapSurface(
            stops: snapshot.stops,
            legs: snapshot.legs,
            placeTitles: placeTitles,
            isDark: colorScheme == .dark,
            command: mapCommand,
            featuredItem: featured,
            artworkURLs: snapshot.artworkURLs,
            cameraInsets: insets,
            onSelectStop: { stop in
                if let featured, stop.contains(id: featured.id) {
                    switchMode(to: .stickers)
                } else {
                    hapticCardTick += 1
                    withAnimation(.snappy(duration: 0.24)) {
                        selectedRecordID = stop.primary.id
                    }
                }
            }
        ) { value in
            if projection != value {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { projection = value }
            }
        }
        .accessibilityIdentifier("lifeIllustration.map.surface")
        .brightness(colorScheme == .dark ? 0.03 : 0)
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func floatingStopCard(
        snapshot: JourneyDaySnapshot,
        featured: LifeIllustration?,
        width: CGFloat
    ) -> some View {
        let records = snapshot.items
        if let item = featured,
           let index = records.firstIndex(where: { $0.id == item.id }),
           let stop = snapshot.stops.first(where: { $0.contains(id: item.id) }) {
            let place = displayPlace(for: stop)
            let narrow = width < 480

            VStack(alignment: .leading, spacing: 10) {
                // Top meta & stepper row
                HStack(spacing: 6) {
                    Text(item.clockRange)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(JourneyPalette.cardMuted(for: colorScheme))
                        .lineLimit(1)
                        .fixedSize()

                    if stop.coordinate == nil {
                        Text("未记录位置")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(JourneyPalette.cardMuted(for: colorScheme))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                LifeIllustrationStickerPalette.subtlePillFill(for: colorScheme),
                                in: Capsule()
                            )
                    }

                    Spacer(minLength: 4)

                    if records.count > 1 {
                        HStack(spacing: 2) {
                            recordArrow(previous: true, disabled: index == 0) {
                                selectRecord(records[index - 1], stops: snapshot.stops)
                            }
                            Text("\(index + 1) / \(records.count)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(JourneyPalette.cardMuted(for: colorScheme))
                                .contentTransition(.numericText())
                                .lineLimit(1)
                                .fixedSize()
                            recordArrow(previous: false, disabled: index == records.count - 1) {
                                selectRecord(records[index + 1], stops: snapshot.stops)
                            }
                        }
                        .fixedSize()
                    }
                }

                // Tappable main body — tapping switches peer view smoothly to 贴纸 on this exact moment
                Button {
                    guard abs(cardDragX) < 4, ProcessInfo.processInfo.systemUptime >= suppressCardTapUntil else { return }
                    switchMode(to: .stickers)
                } label: {
                    HStack(spacing: 13) {
                        if let url = store.imageURL(for: item, thumbnail: false) ?? snapshot.artworkURLs[item.id] {
                            LifeIllustrationBareStickerImage(url: url, placeholderURL: snapshot.artworkURLs[item.id])
                                .id(url)
                                .frame(width: 56, height: 56)
                                .rotationEffect(.degrees(item.stickerAngle))
                                .shadow(
                                    color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14),
                                    radius: 6,
                                    y: 3
                                )
                                .accessibilityHidden(true)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            if let place {
                                Text(place)
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundStyle(JourneyPalette.cardInk(for: colorScheme))
                                    .lineLimit(1)
                            }
                            if let summary = item.summary, !summary.isEmpty {
                                Text(summary)
                                    .font(.system(size: 13.5))
                                    .lineSpacing(2.5)
                                    .lineLimit(2)
                                    .foregroundStyle(
                                        place == nil
                                            ? JourneyPalette.cardInk(for: colorScheme)
                                            : JourneyPalette.cardBody(for: colorScheme)
                                    )
                            } else if place == nil {
                                Text("查看贴纸")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(JourneyPalette.cardInk(for: colorScheme))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(JourneyPalette.cardMuted(for: colorScheme).opacity(0.8))
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 58)
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .help("切换到贴纸视图")
                #endif
                .id("card-\(item.id)")
                .accessibilityIdentifier("lifeIllustration.map.card.\(item.id)")
                .contextMenu {
                    Button("查看贴纸", systemImage: "sparkles.rectangle.stack") { switchMode(to: .stickers) }
                    Button("查看转录", systemImage: "text.alignleft") { closeExperience(); showSource(item) }
                    Button("删除", systemImage: "trash", role: .destructive) { delete(item) }
                }

                // Bottom footer inside card: whisper pagination dots + direct transcript link
                HStack(spacing: 8) {
                    if records.count > 1 {
                        HStack(spacing: 5) {
                            ForEach(records) { rec in
                                let active = rec.id == item.id
                                Button {
                                    selectRecord(rec, stops: snapshot.stops)
                                } label: {
                                    Capsule()
                                        .fill(active ? JourneyPalette.cardInk(for: colorScheme) : JourneyPalette.cardMuted(for: colorScheme).opacity(0.32))
                                        .frame(width: active ? 16 : 5, height: 5)
                                        .padding(.vertical, 6)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(rec.dateCaption)
                            }
                        }
                    } else {
                        Text(dayTitle(day: snapshot.day))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(JourneyPalette.cardMuted(for: colorScheme))
                    }

                    Spacer(minLength: 8)

                    Button {
                        closeExperience()
                        showSource(item)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "text.alignleft")
                                .font(.system(size: 11, weight: .medium))
                            Text("查看转录")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(JourneyPalette.cardMuted(for: colorScheme))
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("lifeIllustration.map.source")
                }
            }
            .padding(.horizontal, narrow ? 16 : 20)
            .padding(.top, 13)
            .padding(.bottom, 12)
            .frame(maxWidth: narrow ? .infinity : 476)
            .lifeIllustrationGlassRoundedRect(cornerRadius: 26, interactive: false)
            .offset(x: cardDragX)
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        guard records.count > 1, abs(value.translation.width) > abs(value.translation.height) else { return }
                        let raw = value.translation.width
                        let resisted: CGFloat
                        if (index == 0 && raw > 0) || (index == records.count - 1 && raw < 0) {
                            resisted = raw * 0.14
                        } else {
                            resisted = max(-36, min(36, raw * 0.32))
                        }
                        cardDragX = resisted
                    }
                    .onEnded { value in
                        let dx = value.translation.width
                        let px = value.predictedEndTranslation.width
                        if records.count > 1 && abs(dx) > abs(value.translation.height) {
                            suppressCardTapUntil = ProcessInfo.processInfo.systemUptime + 0.30
                            if (dx < -40 || px < -100), index < records.count - 1 {
                                selectRecord(records[index + 1], stops: snapshot.stops)
                            } else if (dx > 40 || px > 100), index > 0 {
                                selectRecord(records[index - 1], stops: snapshot.stops)
                            }
                        }
                        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.80)) {
                            cardDragX = 0
                        }
                    }
            )
            .animation(.snappy(duration: 0.22), value: selectedRecordID)
        }
    }

    private func recordArrow(previous: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: previous ? "chevron.left" : "chevron.right")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(disabled ? JourneyPalette.cardMuted(for: colorScheme).opacity(colorScheme == .dark ? 0.50 : 0.38) : JourneyPalette.cardInk(for: colorScheme))
                .frame(width: stepperControlSize, height: stepperControlSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(previous ? .leftArrow : .rightArrow, modifiers: [])
        .disabled(disabled)
        .accessibilityLabel(previous ? Text("上一幅") : Text("下一幅"))
        .accessibilityIdentifier(previous ? "lifeIllustration.map.previous" : "lifeIllustration.map.next")
    }

    private var mapZoomControls: some View {
        VStack(spacing: 0) {
            Button {
                sendMapCommand(.zoomIn)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(JourneyPalette.cardInk(for: colorScheme))
                    .frame(width: mapControlSize, height: mapControlSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("放大地图")
            .accessibilityIdentifier("lifeIllustration.map.zoomIn")

            Rectangle()
                .fill(JourneyPalette.cardBorder(for: colorScheme, selected: false))
                .frame(width: 20, height: 0.6)

            Button {
                sendMapCommand(.zoomOut)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(JourneyPalette.cardInk(for: colorScheme))
                    .frame(width: mapControlSize, height: mapControlSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("缩小地图")
            .accessibilityIdentifier("lifeIllustration.map.zoomOut")

            Rectangle()
                .fill(JourneyPalette.cardBorder(for: colorScheme, selected: false))
                .frame(width: 20, height: 0.6)

            Button {
                sendMapCommand(.fitAll)
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(
                        projection.cameraCustomized
                            ? JourneyPalette.cardInk(for: colorScheme)
                            : JourneyPalette.cardMuted(for: colorScheme).opacity(colorScheme == .dark ? 0.52 : 0.42)
                    )
                    .frame(width: mapControlSize, height: mapControlSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!projection.cameraCustomized)
            .accessibilityLabel("适应全天行程")
            .accessibilityIdentifier("lifeIllustration.map.fitAll")
        }
        .padding(.vertical, 4)
        .lifeIllustrationGlassCapsule(interactive: true)
    }

    // MARK: - Helpers & State Actions

    private var stepperControlSize: CGFloat {
        #if os(iOS)
        36
        #else
        26
        #endif
    }

    private var mapControlSize: CGFloat {
        #if os(iOS)
        38
        #else
        32
        #endif
    }

    private func selectionBinding(in items: [LifeIllustration]) -> Binding<String> {
        Binding(
            get: {
                if items.contains(where: { $0.id == selectedRecordID }) {
                    return selectedRecordID
                }
                return items.first?.id ?? selectedRecordID
            },
            set: { selectedRecordID = $0 }
        )
    }

    private func switchMode(to next: LifeIllustrationDisplayMode) {
        guard next != mode else { return }
        if next == .map {
            hasMountedMap = true
        }
        hapticModeTick += 1
        withAnimation(.easeInOut(duration: 0.18)) {
            mode = next
        }
    }

    private func closeExperience() {
        if let close { close() } else { dismiss() }
    }

    private func displayPlace(for stop: IllustrationJourneyStop) -> String? {
        stop.place ?? resolvedPlaces[stop.id]
    }

    private func resolveMissingPlaceNames(stops: [IllustrationJourneyStop]) async {
        let geocoder = CLGeocoder()
        for stop in stops {
            if Task.isCancelled { return }
            guard stop.place == nil, resolvedPlaces[stop.id] == nil, let coord = stop.coordinate else { continue }
            do {
                let placemarks = try await geocoder.reverseGeocodeLocation(
                    CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                )
                guard !Task.isCancelled, let placemark = placemarks.first,
                      let title = JourneyPlaceFormatter.format(placemark) else { continue }
                resolvedPlaces[stop.id] = title
            } catch {
                continue
            }
        }
    }

    private func sendMapCommand(_ action: JourneyMapCommand.Action) {
        mapCommand = JourneyMapCommand(id: (mapCommand?.id ?? 0) + 1, action: action)
    }

    private func selectRecord(_ item: LifeIllustration, stops: [IllustrationJourneyStop]) {
        hapticCardTick += 1
        withAnimation(.snappy(duration: 0.22)) {
            selectedRecordID = item.id
        }
        if let stop = stops.first(where: { $0.contains(id: item.id) }), stop.coordinate != nil {
            sendMapCommand(.revealStop(stop.id))
        }
    }

    private func featuredItem(in items: [LifeIllustration]) -> LifeIllustration? {
        items.first { $0.id == selectedRecordID } ?? items.first
    }

    private func dayTitle(day: String) -> String {
        guard let date = try? Date(day, strategy: .iso8601.year().month().day()) else { return day }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var style = Date.FormatStyle.dateTime.month().day().weekday(.abbreviated)
        if calendar.component(.year, from: date) != calendar.component(.year, from: .now) {
            style = style.year()
        }
        style.timeZone = .gmt
        return date.formatted(style.locale(locale))
    }

    private func delete(_ item: LifeIllustration) {
        Task {
            do { try await store.delete(item) }
            catch { failure = error.localizedDescription }
        }
    }
}

enum JourneyPlaceFormatter {
    static func format(_ placemark: CLPlacemark) -> String? {
        let aoi = placemark.areasOfInterest?.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subLocality = placemark.subLocality?.trimmingCharacters(in: .whitespacesAndNewlines)
        let locality = placemark.locality?.trimmingCharacters(in: .whitespacesAndNewlines)
        let admin = placemark.administrativeArea?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let aoi, !aoi.isEmpty {
            if let subLocality, !subLocality.isEmpty, !aoi.contains(subLocality) {
                return "\(subLocality) · \(aoi)"
            }
            return aoi
        }

        if var rawName = placemark.name?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty {
            for prefix in [admin, locality].compactMap({ $0 }) where !prefix.isEmpty && rawName.count > prefix.count {
                if rawName.hasPrefix(prefix) { rawName.removeFirst(prefix.count) }
            }
            rawName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawName.isEmpty {
                if let subLocality, !subLocality.isEmpty, !rawName.contains(subLocality) {
                    return "\(subLocality) · \(rawName)"
                }
                return rawName
            }
        }

        let fallback = [subLocality, placemark.thoroughfare].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return fallback.isEmpty ? locality : fallback
    }
}

private struct JourneyDaySnapshot {
    let day: String
    let signature: String
    let items: [LifeIllustration]
    let stops: [IllustrationJourneyStop]
    let legs: [IllustrationJourneyLeg]
    let artworkURLs: [String: URL]
}

@MainActor
private final class JourneyDayLayoutCache {
    private var cached: JourneyDaySnapshot?

    func snapshot(for day: String, items: [LifeIllustration], store: LifeIllustrationStore) -> JourneyDaySnapshot {
        var urls: [String: URL] = [:]
        urls.reserveCapacity(items.count)
        var sigParts: [String] = []
        sigParts.reserveCapacity(items.count + 1)
        sigParts.append(day)
        for item in items {
            let url = store.imageURL(for: item)
            if let url { urls[item.id] = url }
            sigParts.append("\(item.id):\(item.updatedAt):\(url?.lastPathComponent ?? "")")
        }
        let sig = sigParts.joined(separator: "|")
        if let cached, cached.signature == sig {
            return cached
        }
        let stops = IllustrationJourneyStop.group(items: items)
        let legs = IllustrationJourneyLeg.make(stops: stops, allItems: items)
        let built = JourneyDaySnapshot(
            day: day,
            signature: sig,
            items: items,
            stops: stops,
            legs: legs,
            artworkURLs: urls
        )
        cached = built
        return built
    }
}

private enum JourneyPalette {
    static func cardFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.148, green: 0.143, blue: 0.136).opacity(0.95)
            : Color(red: 0.992, green: 0.988, blue: 0.976).opacity(0.96)
    }

    static func cardBorder(for scheme: ColorScheme, selected: Bool) -> Color {
        if scheme == .dark {
            return Color(red: 0.94, green: 0.92, blue: 0.88).opacity(selected ? 0.38 : 0.14)
        }
        return Color(red: 0.14, green: 0.13, blue: 0.11).opacity(selected ? 0.34 : 0.13)
    }

    static func cardInk(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.965, green: 0.953, blue: 0.930)
            : Color(red: 0.105, green: 0.100, blue: 0.094)
    }

    static func cardBody(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.83, green: 0.81, blue: 0.77)
            : Color(red: 0.24, green: 0.23, blue: 0.21)
    }

    static func cardMuted(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.64, green: 0.61, blue: 0.57)
            : Color(red: 0.45, green: 0.43, blue: 0.39)
    }

    static func cardShadow(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.black.opacity(0.42)
            : Color(red: 0.12, green: 0.10, blue: 0.08).opacity(0.11)
    }
}

#if os(iOS)
private extension View {
    @ViewBuilder func lifeIllustrationHideTopScrollEdge() -> some View {
        if #available(iOS 26, *) {
            scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
    }
}

/// Native UIKit segmented control so iOS 26+ renders the real interactive Liquid Glass
/// refraction droplet when tapping or sliding between 贴纸 and 地图, while exposing
/// deterministic accessibility identifiers for each segment.
private struct NativeGlassModeSegmentedControl: UIViewRepresentable {
    @Binding var selection: LifeIllustrationDisplayMode
    let stickersTitle: String
    let mapTitle: String

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeUIView(context: Context) -> ModeSegmentedControl {
        let control = ModeSegmentedControl(items: [stickersTitle, mapTitle])
        control.stickersTitle = stickersTitle
        control.mapTitle = mapTitle
        control.selectedSegmentIndex = selection == .map ? 1 : 0
        control.apportionsSegmentWidthsByContent = false
        control.addTarget(
            context.coordinator,
            action: #selector(Coordinator.valueChanged(_:)),
            for: .valueChanged
        )
        return control
    }

    func updateUIView(_ uiView: ModeSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        if uiView.titleForSegment(at: 0) != stickersTitle {
            uiView.setTitle(stickersTitle, forSegmentAt: 0)
        }
        if uiView.titleForSegment(at: 1) != mapTitle {
            uiView.setTitle(mapTitle, forSegmentAt: 1)
        }
        uiView.stickersTitle = stickersTitle
        uiView.mapTitle = mapTitle
        let desiredIndex = selection == .map ? 1 : 0
        if uiView.selectedSegmentIndex != desiredIndex {
            uiView.selectedSegmentIndex = desiredIndex
        }
        uiView.applySegmentAccessibilityIdentifiers()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ModeSegmentedControl, context: Context) -> CGSize? {
        let intrinsic = uiView.intrinsicContentSize
        let width = proposal.width ?? max(152, intrinsic.width)
        let height = intrinsic.height > 0 ? intrinsic.height : 36
        return CGSize(width: width, height: height)
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<LifeIllustrationDisplayMode>

        init(selection: Binding<LifeIllustrationDisplayMode>) {
            self.selection = selection
        }

        @objc func valueChanged(_ sender: UISegmentedControl) {
            let next: LifeIllustrationDisplayMode = sender.selectedSegmentIndex == 1 ? .map : .stickers
            if selection.wrappedValue != next {
                selection.wrappedValue = next
            }
        }
    }

    final class ModeSegmentedControl: UISegmentedControl {
        var stickersTitle = ""
        var mapTitle = ""

        override func layoutSubviews() {
            super.layoutSubviews()
            applySegmentAccessibilityIdentifiers()
        }

        func applySegmentAccessibilityIdentifiers() {
            var segments: [UIView] = []
            func collect(in view: UIView) {
                for subview in view.subviews {
                    let className = String(describing: type(of: subview))
                    if className.contains("Segment") && !className.contains("Image") && !className.contains("Label") {
                        segments.append(subview)
                    } else {
                        collect(in: subview)
                    }
                }
            }
            collect(in: self)
            let ordered = segments.sorted { $0.frame.minX < $1.frame.minX }
            if ordered.count >= 2 {
                ordered[0].accessibilityIdentifier = "lifeIllustration.mode.stickers"
                ordered[1].accessibilityIdentifier = "lifeIllustration.mode.map"
            }
        }
    }
}
#endif

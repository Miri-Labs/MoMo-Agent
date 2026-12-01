import CoreLocation
import MapKit
import MoMoAgentClient
import SwiftUI

struct LifeIllustrationJourneyMapView: View {
    let store: LifeIllustrationStore
    let initialID: String
    var referenceDay: String? = nil
    var close: (() -> Void)? = nil
    let showSource: (LifeIllustration) -> Void
    @State private var detail: LifeIllustration?
    @State private var projection = JourneyProjection()
    @State private var resolvedPlaces: [String: String] = [:]
    @State private var mapCommand: JourneyMapCommand?
    @State private var failure: String?
    @State private var selectedRecordID: String?
    @State private var layoutCache = JourneyDayLayoutCache()
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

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
    private var stops: [IllustrationJourneyStop] { resolvedDay.stops }

    private var dayTimeSpan: String? {
        guard let first = stops.first, let last = stops.last else { return nil }
        return "\(first.primary.clock(first.startTime))–\(last.primary.clock(last.endTime))"
    }

    var body: some View {
        let snapshot = resolvedDay
        let featured = featuredItem(in: snapshot.items)
        page(snapshot: snapshot, featured: featured)
            .accessibilityIdentifier("lifeIllustration.map")
            .task(id: snapshot.stops.map { "\($0.id):\($0.place ?? "")" }.joined(separator: "|")) {
                await resolveMissingPlaceNames(stops: snapshot.stops)
            }
            .task(id: "\(snapshot.signature)|\(colorScheme == .dark ? 1 : 0)") {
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
                _ = await LifeIllustrationImageCache.shared.load(fullURL)
            }
            #if os(iOS)
            .fullScreenCover(item: $detail) { item in
                LifeIllustrationViewer(store: store, initialID: item.id, referenceDay: referenceDay) { source in
                    detail = nil
                    closeMap()
                    showSource(source)
                }
            }
            #else
            .sheet(item: $detail) { item in
                LifeIllustrationViewer(store: store, initialID: item.id, referenceDay: referenceDay,
                    close: { detail = nil }) { source in
                    detail = nil
                    closeMap()
                    showSource(source)
                }
                .frame(minWidth: 420, idealWidth: 640, minHeight: 520, idealHeight: 740)
            }
            #endif
            .onChange(of: items.map(\.id)) { _, ids in
                if ids.isEmpty { closeMap() }
                if let detail, !ids.contains(detail.id) { self.detail = nil }
            }
            .alert("操作未完成", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("好", role: .cancel) { failure = nil }
            } message: { Text(failure ?? "") }
    }

    @ViewBuilder
    private func page(snapshot: JourneyDaySnapshot, featured: LifeIllustration?) -> some View {
        let span: String? = {
            guard let first = snapshot.stops.first, let last = snapshot.stops.last else { return nil }
            return "\(first.primary.clock(first.startTime))–\(last.primary.clock(last.endTime))"
        }()
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: closeMap) {
                    Image(systemName: "chevron.left")
                        .frame(minWidth: controlSize, minHeight: controlSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("返回")
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .help("返回")
                .accessibilityIdentifier("lifeIllustration.map.close")
                Text(dayTitle(day: snapshot.day))
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let span {
                    Text(span)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .frame(height: 44)
            Divider()
            GeometryReader { geometry in
                mapContent(snapshot: snapshot, featured: featured, size: geometry.size)
            }
        }
        .background(MoMoPalette.pane)
        .accessibilityElement(children: .contain)
    }

    private func closeMap() {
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

    @ViewBuilder
    private func mapContent(snapshot: JourneyDaySnapshot, featured: LifeIllustration?, size: CGSize) -> some View {
        let geographic = snapshot.stops.contains { $0.coordinate != nil }
        if !geographic {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("未记录位置").font(.subheadline).foregroundStyle(.secondary)
                    ForEach(snapshot.items) { item in
                        Button { detail = item } label: {
                            HStack(spacing: 14) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(item.clock(item.windowStart) + "–" + item.clock(item.windowEnd))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(JourneyPalette.cardMuted(for: colorScheme))
                                    Text(item.summary ?? item.caption)
                                        .font(.system(size: 13))
                                        .foregroundStyle(JourneyPalette.cardInk(for: colorScheme))
                                        .lineSpacing(3)
                                        .multilineTextAlignment(.leading)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                if let url = snapshot.artworkURLs[item.id] {
                                    LifeIllustrationImageView(url: url)
                                        .frame(width: 68, height: 68)
                                        .rotationEffect(.degrees(item.stickerAngle))
                                }
                            }
                            .padding(14)
                            .modifier(JourneyCardSurface(selected: item.id == initialID))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("lifeIllustration.map.card.\(item.id)")
                    }
                }
                .padding(20)
            }
            .background(JourneyPalette.canvas(for: colorScheme))
        } else {
            VStack(spacing: 0) {
                mapScene(snapshot: snapshot, featured: featured)
                Divider()
                recordReader(snapshot: snapshot, featured: featured, width: size.width)
            }
        }
    }

    private func mapScene(snapshot: JourneyDaySnapshot, featured: LifeIllustration?) -> some View {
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
            onSelectStop: { stop in
                if let featured, stop.contains(id: featured.id) {
                    detail = featured
                } else {
                    selectedRecordID = stop.primary.id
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
        .clipped()
        .overlay(alignment: .topTrailing) {
            if !projection.mapLoaded && !projection.mapFailed {
                ProgressView("载入地图").labelStyle(.iconOnly)
                    .padding(12).background(.regularMaterial, in: Circle()).padding(12)
                    .accessibilityIdentifier("lifeIllustration.map.loading")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            mapZoomControls
                .padding(.trailing, 14)
                .padding(.bottom, 16)
        }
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

    @ViewBuilder
    private func recordReader(snapshot: JourneyDaySnapshot, featured: LifeIllustration?, width: CGFloat) -> some View {
        let records = snapshot.items
        if let item = featured, let index = records.firstIndex(where: { $0.id == item.id }),
           let stop = snapshot.stops.first(where: { $0.contains(id: item.id) }) {
            let place = displayPlace(for: stop)
            let time = item.clock(item.windowStart) + "–" + item.clock(item.windowEnd)
            let narrow = width < 480
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(time).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    if stop.coordinate == nil {
                        Text("未记录位置").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if records.count > 1 {
                        recordArrow(previous: true, disabled: index == 0) { selectRecord(records[index - 1], stops: snapshot.stops) }
                        Text("\(index + 1) / \(records.count)")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        recordArrow(previous: false, disabled: index == records.count - 1) { selectRecord(records[index + 1], stops: snapshot.stops) }
                    }
                }
                Button { detail = item } label: {
                    HStack(spacing: 12) {
                        if stop.coordinate == nil, let url = snapshot.artworkURLs[item.id] {
                            JourneyRecordArtwork(url: url)
                                .id(url).frame(width: 52, height: 52)
                                .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            if let place {
                                Text(place).font(.headline).lineLimit(narrow ? 2 : 1)
                            }
                            if let summary = item.summary, !summary.isEmpty {
                                Text(summary).font(.body).lineLimit(2)
                                    .foregroundStyle(place == nil ? .primary : .secondary)
                            } else if place == nil {
                                Text("查看详情").font(.body)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right")
                            .font(.caption).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("查看详情")
                .accessibilityIdentifier("lifeIllustration.map.card.\(item.id)")
                .contextMenu {
                    Button("查看转录", systemImage: "text.alignleft") { closeMap(); showSource(item) }
                    Button("删除", systemImage: "trash", role: .destructive) { delete(item) }
                }
            }
            .padding(.horizontal, narrow ? 16 : 22)
            .padding(.vertical, 8)
            #if os(iOS)
            .frame(minHeight: narrow ? 154 : 140, alignment: .top)
            #else
            .frame(height: narrow ? 118 : 108, alignment: .top)
            #endif
        }
    }

    private func recordArrow(previous: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: previous ? "chevron.left" : "chevron.right")
                .font(.caption.weight(.medium))
                .frame(width: controlSize, height: controlSize).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .keyboardShortcut(previous ? .leftArrow : .rightArrow, modifiers: [])
        .disabled(disabled)
        .accessibilityLabel(previous ? Text("上一幅") : Text("下一幅"))
        .accessibilityIdentifier(previous ? "lifeIllustration.map.previous" : "lifeIllustration.map.next")
    }

    private func selectRecord(_ item: LifeIllustration, stops: [IllustrationJourneyStop]) {
        selectedRecordID = item.id
        if let stop = stops.first(where: { $0.contains(id: item.id) }), stop.coordinate != nil {
            sendMapCommand(.revealStop(stop.id))
        }
    }

    private func featuredItem(in items: [LifeIllustration]) -> LifeIllustration? {
        items.first { $0.id == (selectedRecordID ?? initialID) } ?? items.first
    }

    private var controlSize: CGFloat {
        #if os(iOS)
        44
        #else
        24
        #endif
    }

    private var mapZoomControls: some View {
        VStack(spacing: 0) {
            Button {
                sendMapCommand(.zoomIn)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(JourneyPalette.cardInk(for: colorScheme))
                    .frame(width: max(34, controlSize), height: max(34, controlSize))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("放大地图")
            .accessibilityIdentifier("lifeIllustration.map.zoomIn")

            Rectangle()
                .fill(JourneyPalette.cardBorder(for: colorScheme, selected: false))
                .frame(width: 22, height: 0.7)

            Button {
                sendMapCommand(.zoomOut)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(JourneyPalette.cardInk(for: colorScheme))
                    .frame(width: max(34, controlSize), height: max(34, controlSize))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("缩小地图")
            .accessibilityIdentifier("lifeIllustration.map.zoomOut")

            Rectangle()
                .fill(JourneyPalette.cardBorder(for: colorScheme, selected: false))
                .frame(width: 22, height: 0.7)

            Button {
                sendMapCommand(.fitAll)
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(JourneyPalette.cardInk(for: colorScheme))
                    .frame(width: max(34, controlSize), height: max(34, controlSize))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!projection.cameraCustomized)
            .accessibilityLabel("适应全天行程")
            .accessibilityIdentifier("lifeIllustration.map.fitAll")
        }
        .background(JourneyPalette.cardFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(JourneyPalette.cardBorder(for: colorScheme, selected: false), lineWidth: 0.8)
        }
        .shadow(color: JourneyPalette.cardShadow(for: colorScheme), radius: 8, y: 2)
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

private struct JourneyRecordArtwork: View {
    let url: URL
    @State private var artwork: PlatformIllustrationImage?

    private var resolvedArtwork: PlatformIllustrationImage? {
        artwork ?? LifeIllustrationImageCache.shared.cachedArtwork(url)
    }

    var body: some View {
        Color.clear.overlay {
            if let resolvedArtwork {
                Image(illustration: resolvedArtwork).resizable().scaledToFit()
            }
        }
        .task(id: url) {
            if let hit = LifeIllustrationImageCache.shared.cachedArtwork(url) {
                artwork = hit
                return
            }
            let image = await LifeIllustrationImageCache.shared.loadArtwork(url)
            if !Task.isCancelled { artwork = image }
        }
    }
}

private struct JourneyCardSurface: ViewModifier {
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(JourneyPalette.cardFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(JourneyPalette.cardBorder(for: colorScheme, selected: selected), lineWidth: selected ? 1.2 : 0.8)
            }
            .shadow(color: JourneyPalette.cardShadow(for: colorScheme), radius: 10, y: 3)
            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
    }
}

private enum JourneyPalette {
    static func canvas(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.114, green: 0.110, blue: 0.104)
            : Color(red: 0.969, green: 0.961, blue: 0.941)
    }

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
            ? Color.black.opacity(0.36)
            : Color(red: 0.12, green: 0.10, blue: 0.08).opacity(0.09)
    }

}

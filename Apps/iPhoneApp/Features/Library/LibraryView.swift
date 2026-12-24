import SwiftUI
import Observation
import MoMoArchive
import MoMoContracts
import MoMoAgentClient

private struct TimelineDestination: Hashable {
    let windowID: TimelineWindowID
    var markID: UUID? = nil
    var spanID: UUID? = nil
    var revealInTimeline = false
}

private struct IllustrationPresentation: Identifiable {
    let item: LifeIllustration
    let mode: LifeIllustrationDisplayMode
    var id: String { "\(item.id)|\(mode.rawValue)" }
}

struct LibraryView: View {
    @Bindable var model: LibraryModel
    let playback: AudioPlaybackController
    var searchClient: AgentClient? = nil
    var uploader: AudioUploadCoordinator? = nil
    let delete: (UUID) async throws -> Void
    let refresh: () async -> Void
    var onAppearRefresh: (() async -> Void)? = nil
    let canDiscuss: Bool
    var isMacDisconnected: Bool = false
    let discuss: (SourceReference) -> Void
    var illustrations: LifeIllustrationStore? = nil
    var dayContext: TimelineDayContextStore? = nil
    var discussSources: (([SourceReference], TimelineWindow) -> Void)? = nil
    var requestWatchStatus: ((Bool) -> Void)? = nil
    var onSpeakersChanged: (() async -> Void)? = nil
    var resolveFiles: ((RecordingFileIssue, RecordingFileRecoveryAction) async throws -> Void)? = nil
    var isTabSelected: Bool = true
    @State private var resolvingDayFiles = false
    @State private var fileResolutionFailure: String?
    @State private var query = ""
    @State private var remoteHits: [RecordingSearchMatch] = []
    @State private var remoteSelection: RecordingSearchMatch?
    @State private var searching = false
    @State private var choosingDate = false
    @State private var sharingDay: TimelineDay?
    @State private var selectedIllustration: IllustrationPresentation?
    @State private var dateDraft = Date()
    @State private var pendingDay: TimelineDay?
    @State private var page = ScrollPosition(idType: TimelineDay.self)
    @State private var isPagerStuck = false
    @State private var selectedWindow: TimelineDestination?
    @State private var recordingID: UUID?
    @State private var navigationFailure: String?
    @State private var readingStates = TimelineDayReadingStates()
    @State private var pendingClockTick = 0
    @AppStorage(TranscriptReadingBoundary.defaultsKey) private var earlyHour = TranscriptReadingBoundary.defaultHour
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var timeline: TimelineModel { model.timeline }
    private var dateRange: TimelineDateRange {
        TimelineDateRange(earliestDay: timeline.earliestDay, hasLoaded: timeline.hasLoadedDateRange, latestDay: timeline.latestDay)
    }

    var body: some View {
        let _ = pendingClockTick
        let selectedProjection = TimelinePresentation.projectDay(
            windows: timeline.listWindows[timeline.selectedDay] ?? [],
            earlyHour: earlyHour,
            isMacDisconnected: isMacDisconnected
        )
        let pendingDeadlineKey: String = if isTabSelected, let deadline = selectedProjection.nextPendingDeadline {
            "\(timeline.selectedDay.id):\(Int(deadline.timeIntervalSince1970.rounded())):\(pendingClockTick)"
        } else {
            ""
        }
        VStack(spacing: 8) {
            if !searching, !selectedDayFileIssues.isEmpty {
                fileIssueBanner(selectedDayFileIssues).padding(.horizontal, 24)
            }
            if !searching, let alertBanner = selectedProjection.alertBanner {
                timelineAlertBanner(alertBanner).padding(.horizontal, 24)
            }
            if searching { searchField.padding(.horizontal, 24).padding(.top, 6) }
            if searching && !query.isEmpty { searchResults }
            else { dayPager }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .phonePageSurface()
        .watchStatusRefresh(requestWatchStatus, active: isTabSelected, initialViewing: true, continuousViewing: false, intervalSeconds: 6)
        .task(id: pendingDeadlineKey) {
            guard isTabSelected, let deadline = selectedProjection.nextPendingDeadline else { return }
            let waitSeconds = max(0.1, deadline.timeIntervalSinceNow + 0.25)
            do {
                try await Task.sleep(for: .seconds(waitSeconds))
                guard !Task.isCancelled else { return }
                pendingClockTick &+= 1
            } catch {}
        }
        .navigationTitle("转录")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if playback.activeTarget != nil {
                AudioMiniPlayer(playback: playback, openRecording: { id in openRecording(id) },
                    openWindow: { recordingID = nil; selectedWindow = TimelineDestination(windowID: $0) })
                    .padding(.horizontal, 12).padding(.vertical, 8).background(MoMoPalette.canvas)
            }
        }
        .navigationDestination(item: $selectedWindow) { destination in
            TimelineDetailView(id: destination.windowID, library: model, playback: playback,
                canDiscuss: canDiscuss, discuss: { sources, window in
                    if let discussSources { discussSources(sources, window) }
                    else if let first = sources.first { discuss(first) }
                }, initialMarkID: destination.markID, initialSpanID: destination.spanID, onSpeakersChanged: onSpeakersChanged,
                resolveFiles: resolveFiles, openRecording: { openRecording($0) },
                requestWatchStatus: requestWatchStatus,
                onAppearSync: uploader.map { u in { await u.syncRemoteTranscriptsFromMac() } })
        }
        .navigationDestination(item: $recordingID) { id in
            RecordingDetailView(sessionID: id, library: model, playback: playback,
                delete: delete, canDiscuss: canDiscuss, discuss: discuss,
                onSpeakersChanged: onSpeakersChanged, resolveFiles: resolveFiles,
                requestWatchStatus: requestWatchStatus)
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarLeading) {
                Button { select(timeline.selectedDay.adding(days: -1)) } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!dateRange.canRequest(timeline.selectedDay.adding(days: -1)))
                .accessibilityLabel("前一天")
                .accessibilityIdentifier("timeline.previousDay")

                Button { select(timeline.selectedDay.adding(days: 1)) } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!dateRange.canRequest(timeline.selectedDay.adding(days: 1)))
                .accessibilityLabel("后一天")
                .accessibilityIdentifier("timeline.nextDay")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    searching.toggle()
                    if !searching { query = "" }
                } label: {
                    Image(systemName: searching ? "xmark" : "magnifyingglass")
                }
                .accessibilityLabel(searching ? String(localized: "关闭搜索") : String(localized: "搜索全部转录"))
                .accessibilityIdentifier("timeline.search.toggle")

                Button { sharingDay = timeline.selectedDay } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("分享")
                .accessibilityIdentifier("timeline.share")
            }
        }
        .sheet(item: $remoteSelection) { hit in
            if let searchClient { RemoteRecordingExcerpt(hit: hit, client: searchClient) }
        }
        .sheet(isPresented: $choosingDate) { datePicker }
        .sheet(item: $sharingDay) { day in
            TimelineShareView(day: day, archive: model.archive, configurationFingerprint: timeline.configurationFingerprint)
        }
        .fullScreenCover(item: $selectedIllustration) { presentation in
            illustrationViewer(presentation)
        }
        .alert("资料暂不可用", isPresented: Binding(get: { navigationFailure != nil }, set: { if !$0 { navigationFailure = nil } })) {
            Button("好", role: .cancel) { navigationFailure = nil }
        } message: { Text(navigationFailure ?? "") }
        .task {
            syncPagerToSelectedDayIfNeeded()
            await (onAppearRefresh ?? refresh)()
        }
        .task(id: timeline.selectedDay) {
            await timeline.load(timeline.selectedDay)
            guard !Task.isCancelled else { return }
            timeline.preloadAdjacentDays(around: timeline.selectedDay)
        }
        .task(id: timeline.selectedDay) {
            await dayContext?.load(day: timeline.selectedDay)
        }
        .task(id: "\(dayKey(timeline.selectedDay))|\(illustrations(for: timeline.selectedDay).map(\.id).joined(separator: ","))") {
            let dayItems = illustrations(for: timeline.selectedDay)
            guard dayItems.contains(where: { $0.coordinate != nil }) else { return }
            await JourneyRoadRouteCache.shared.prewarm(items: dayItems)
        }
        .onChange(of: selectedWindow) { _, destination in
            guard let destination, destination.revealInTimeline else { return }
            let state = readingStates.state(for: destination.windowID.day)
            if TranscriptReadingBoundary.isEarly(destination.windowID.start,
                offset: destination.windowID.timezoneOffset, hour: TranscriptReadingBoundary.resolvedHour()) {
                state.earlyExpanded = true
            }
            state.positioned = true
            state.position.scrollTo(id: TimelineScrollItemID.window(destination.windowID), anchor: .top)
        }
        .onChange(of: page.viewID(type: TimelineDay.self)) { _, day in
            guard readingStates.isPagerSettled, page.isPositionedByUser,
                  let day, readingStates.alignedDay(in: timeline.days) == day else { return }
            timeline.select(day)
        }
        .onChange(of: dateRange) {
            if let pendingDay, !dateRange.isUnknown { select(pendingDay) }
        }
        .task(id: query) {
            remoteHits = []
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, let searchClient else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let hits = try await searchClient.searchRecordings(term)
                try Task.checkCancellation()
                remoteHits = hits
            } catch { /* Offline and legacy Macs use the on-device results. */ }
        }
        .task(id: LibraryTimelineSearch(query: query, revision: model.searchRevision)) {
            do { if !query.isEmpty { try await Task.sleep(for: .milliseconds(250)) } }
            catch { return }
            await model.search(query)
        }
    }

    @ViewBuilder
    private func illustrationViewer(_ presentation: IllustrationPresentation) -> some View {
        if let store = illustrations {
            let key = dayKey(timeline.selectedDay)
            LifeIllustrationJourneyMapView(
                store: store,
                initialID: presentation.item.id,
                referenceDay: key,
                initialMode: presentation.mode
            ) { source in
                selectedIllustration = nil
                showIllustrationSource(source)
            }
        }
    }

    private func dayKey(_ day: TimelineDay) -> String {
        String(format: "%04d-%02d-%02d", day.year, day.month, day.day)
    }

    private func illustrations(for day: TimelineDay) -> [LifeIllustration] {
        guard !searching, let illustrations else { return [] }
        return illustrations.readyItems(forDay: dayKey(day))
    }

    private func showIllustrationSource(_ source: LifeIllustration) {
        Task {
            let referenceKey = source.belongs(to: dayKey(timeline.selectedDay)) ? dayKey(timeline.selectedDay) : source.primaryDay
            let anchor = source.transcriptAnchor(on: referenceKey)
            let key = anchor?.day ?? referenceKey
            let parts = key.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3,
                  let date = TimelineDay.calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else {
                navigationFailure = String(localized: "来源日期待确认，原图已保留。")
                return
            }
            let sourceDay = TimelineDay(calendarDate: date, calendar: TimelineDay.calendar)
            await timeline.load(sourceDay)
            let windows = timeline.listWindows[sourceDay] ?? []
            let sourceSessions = Set(source.sourceIds.compactMap { UUID(uuidString: String($0.split(separator: "/").last ?? "")) })
            let spanID = anchor?.spanId.flatMap(UUID.init(uuidString:))
            let window = windows.first { window in
                if let spanID { return window.paragraphs.contains { $0.id == spanID } }
                return window.sources.contains { sourceSessions.contains($0.sessionID) }
                    && window.id.start.timeIntervalSince1970 < source.windowEnd
                    && window.end.timeIntervalSince1970 > source.windowStart
            }
            if let window {
                select(sourceDay)
                let paragraph = window.paragraphs.first { paragraph in
                    sourceSessions.contains(paragraph.source.sessionID)
                        && paragraph.recordedAt.timeIntervalSince1970 >= (anchor?.recordedAt ?? source.windowStart)
                }
                selectedWindow = TimelineDestination(windowID: window.id, spanID: spanID ?? paragraph?.id, revealInTimeline: true)
            } else { navigationFailure = String(localized: "这段转录已不可用，请刷新后重试。") }
        }
    }

    private func timelineAlertBanner(_ banner: TimelineDayAlertBanner) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: banner.isDisconnected ? "wifi.slash" : "exclamationmark.circle")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(TimelineAccentColors.orange)
                .accessibilityHidden(true)
            Text(banner.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(MoMoPalette.ink)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 8)
            if let duration = banner.durationLabel, !duration.isEmpty {
                Text(duration)
                    .font(.system(size: 12.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(MoMoPalette.muted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(TimelineAccentColors.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(TimelineAccentColors.orange.opacity(0.26), lineWidth: 0.75)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("timeline.alertBanner")
    }

    private var selectedDayFileIssues: [RecordingFileIssue] {
        guard !model.fileIssues.isEmpty else { return [] }
        let day = timeline.selectedDay
        var sessionIDs = Set((timeline.listWindows[day] ?? []).flatMap { $0.sources.map(\.sessionID) })
        for summary in model.recordings where TimelineDay(summary.recordedAt) == day {
            sessionIDs.insert(summary.id)
        }
        return sessionIDs.compactMap { model.fileIssues[$0] }.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
    }

    private func fileIssueBanner(_ issues: [RecordingFileIssue]) -> some View {
        let restorable = issues.filter { $0.availableActions.contains(.restoreDatabase) }
        return VStack(alignment: .leading, spacing: 8) {
            Text(issues.count == 1
                ? String(localized: "有 1 段录音的本地导出文件与记录不一致，暂未继续更新转录。")
                : String(localized: "有 \(issues.count) 段录音的本地导出文件与记录不一致，暂未继续更新转录。"))
                .phoneText(.metadata).foregroundStyle(MoMoPalette.ink)
            HStack(spacing: 16) {
                if let resolveFiles, !restorable.isEmpty {
                    Button {
                        resolvingDayFiles = true
                        fileResolutionFailure = nil
                        Task {
                            defer { resolvingDayFiles = false }
                            do {
                                for issue in restorable {
                                    try await resolveFiles(issue, .restoreDatabase)
                                }
                            } catch {
                                fileResolutionFailure = String(localized: "导出文件恢复未完成，请打开录音详情检查。")
                            }
                        }
                    } label: {
                        Label(resolvingDayFiles ? String(localized: "正在恢复…") : String(localized: "以应用内记录恢复并继续整理"),
                              systemImage: "arrow.clockwise.circle")
                            .phoneText(.metadata).frame(minHeight: 44)
                    }
                    .disabled(resolvingDayFiles)
                    .accessibilityIdentifier("timeline.fileIssues.restore")
                }
                if let first = issues.first {
                    Button { openRecording(first.sessionID) } label: {
                        Text("查看录音").phoneText(.metadata).frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("timeline.fileIssues.openRecording")
                }
            }
            if let fileResolutionFailure {
                Text(fileResolutionFailure).phoneText(.caption).foregroundStyle(MoMoPalette.failure)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("timeline.fileIssues")
    }

    private var dayPager: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 0) {
                    ForEach(timeline.days) { day in
                        let currentDayContext = dayContext?.context(for: day)
                        TimelineDayPage(day: day, timeline: timeline, reading: readingStates.state(for: day),
                            isSelectedDay: day == timeline.selectedDay,
                            isMacDisconnected: isMacDisconnected,
                            pendingClockTick: pendingClockTick,
                            dateRange: dateRange,
                            dayContext: currentDayContext,
                            illustrations: illustrations, dayIllustrations: illustrations(for: day),
                            refresh: {
                                let contextTask = Task { @MainActor in
                                    await dayContext?.load(day: day, forceRefresh: true)
                                }
                                await withTaskCancellationHandler {
                                    await refresh()
                                    await contextTask.value
                                } onCancel: {
                                    contextTask.cancel()
                                }
                            },
                            openDatePicker: {
                                pendingDay = nil
                                dateDraft = timeline.selectedDay.date()
                                choosingDate = true
                            },
                            open: { selectedWindow = $0 },
                            openIllustration: { selectedIllustration = IllustrationPresentation(item: $0, mode: .stickers) },
                            openIllustrationMap: { selectedIllustration = IllustrationPresentation(item: $0, mode: .map) },
                            showIllustrationSource: showIllustrationSource,
                            illustrationFailure: { navigationFailure = $0 })
                            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                            .id(day)
                            .accessibilityHidden(day != timeline.selectedDay)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            // Keep date navigation scoped to this scroll view, outside each day's reading position.
            .scrollPosition($page, anchor: .leading)
            .scrollIndicators(.hidden)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .accessibilityIdentifier("timeline.dayPager")
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting {
                    readingStates.pagerPhase = phase
                    readingStates.pagerInteracted = true
                } else if phase == .idle {
                    commitSettledDay()
                    readingStates.pagerPhase = .idle
                } else {
                    readingStates.pagerPhase = phase
                }
                updatePagerStuckState()
            }
            .onScrollGeometryChange(for: TimelinePagerSnapshot.self) {
                TimelinePagerSnapshot($0)
            } action: { old, snapshot in
                readingStates.snapshot = snapshot
                let layoutChanged = abs(old.viewportWidth - snapshot.viewportWidth) > 0.5
                    || abs(old.contentWidth - snapshot.contentWidth) > 0.5
                if (layoutChanged || readingStates.pendingDaysSync),
                   snapshot.viewportWidth > 0, snapshot.contentWidth >= snapshot.viewportWidth {
                    // Defer scrollTo outside the active onScrollGeometryChange transaction so SwiftUI
                    // never drops the scroll update or stalls LazyHStack materialization on day prepends.
                    Task { @MainActor in
                        syncPagerToSelectedDayIfNeeded()
                    }
                }
                updatePagerStuckState()
            }
            .onChange(of: timeline.days, initial: true) {
                // Older dates can be inserted before the current page after the archive loads.
                syncPagerToSelectedDayIfNeeded()
            }
            .onChange(of: isTabSelected) { _, selected in
                if selected {
                    if readingStates.pendingDaysSync || !isPagerAligned(to: timeline.selectedDay) {
                        Task { @MainActor in
                            syncPagerToSelectedDayIfNeeded()
                        }
                    }
                    if timeline.snapshots[timeline.selectedDay] == nil && !timeline.loading.contains(timeline.selectedDay) {
                        Task { @MainActor in
                            await timeline.load(timeline.selectedDay)
                        }
                    }
                } else {
                    isPagerStuck = false
                }
            }
            .task(id: isPagerStuck) {
                guard isPagerStuck, isTabSelected else { return }
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard isTabSelected, readingStates.isMisalignedWhileIdle else {
                    isPagerStuck = false
                    return
                }
                snapMisalignedPager()
            }
        }
    }

    private var datePicker: some View {
        NavigationStack {
            VStack(spacing: 16) {
                switch dateRange {
                case .unknown:
                    if let failure = timeline.failures[timeline.selectedDay], !timeline.loading.contains(timeline.selectedDay) {
                        Text(failure).phoneText(.metadata).foregroundStyle(MoMoPalette.failure)
                        Button("重试读取日期范围") { Task { await timeline.load(timeline.selectedDay) } }
                            .frame(minHeight: 44).accessibilityIdentifier("timeline.calendar.retry")
                    } else {
                        ProgressView("正在读取日期范围")
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .accessibilityIdentifier("timeline.calendar.loading")
                    }
                case .empty:
                    Text("还没有录音记录").phoneText(.body)
                        .accessibilityIdentifier("timeline.calendar.empty")
                    Button("今天") { choose(TimelineDay(Date())) }.frame(minHeight: 44)
                case .known(let bounds):
                    let upperDate = Calendar.current.date(bySettingHour: 23, minute: 59, second: 59, of: bounds.upperBound.date()) ?? bounds.upperBound.date()
                    let dates = bounds.lowerBound.date()...upperDate
                    DatePicker(String(localized: "选择日期"), selection: Binding(get: {
                        min(max(dateDraft, dates.lowerBound), dates.upperBound)
                    }, set: { dateDraft = $0 }), in: dates, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .accessibilityIdentifier("timeline.calendar")
                    HStack {
                        Button("今天") { choose(TimelineDay(Date())) }
                        Spacer()
                        Button("昨天") { choose(TimelineDay(Date()).adding(days: -1)) }
                            .disabled(!dateRange.canRequest(TimelineDay(Date()).adding(days: -1)))
                    }.frame(minHeight: 44)
                }
            }
            .padding(24).navigationTitle("选择日期").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { pendingDay = nil; choosingDate = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        if case .known(let bounds) = dateRange {
                            choose(min(max(TimelineDay(calendarDate: dateDraft), bounds.lowerBound), bounds.upperBound))
                        } else { choose(TimelineDay(Date())) }
                    }.disabled(dateRange.isUnknown).accessibilityIdentifier("timeline.calendar.done")
                }
            }
        }
        .task { if !timeline.hasLoadedDateRange { await timeline.load(timeline.selectedDay) } }
        .presentationDetents([.height(540), .large])
    }

    private var searchField: some View {
        TextField("搜索全部转录内容", text: $query).phoneText(.menu).submitLabel(.search)
            .padding(12).background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 16))
            .accessibilityIdentifier("library.search")
    }

    private var searchResults: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                ForEach(remoteHits) { hit in
                    Button {
                        Task {
                            if let url = hit.citationURL, let source = RecordingSourceURL.source(for: url),
                               let window = try? await model.archive.timelineWindow(containing: source, configurationFingerprint: model.configurationFingerprint) {
                                await timeline.load(window.id.day)
                                select(window.id.day)
                                selectedWindow = TimelineDestination(windowID: window.id, spanID: source.spanID, revealInTimeline: true)
                            } else { remoteSelection = hit }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                if let time = hit.recordedAt { Text(Date(timeIntervalSince1970: time), format: .dateTime.month().day().hour().minute()) }
                                if let speaker = hit.speaker { Text(speaker) }
                            }.phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                            Text(hit.text).phoneText(.body).lineLimit(3)
                        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                }
                ForEach(model.searchResults.filter { result in
                    !remoteHits.contains { $0.citationURL.flatMap(RecordingSourceURL.source(for:)) == result.hit.source }
                }) { result in
                    Button {
                        Task {
                            do {
                                if let window = try await model.archive.timelineWindow(containing: result.hit.source,
                                    configurationFingerprint: model.configurationFingerprint) {
                                    await timeline.load(window.id.day)
                                    select(window.id.day); selectedWindow = TimelineDestination(windowID: window.id, spanID: result.hit.source.spanID, revealInTimeline: true)
                                } else { openRecording(result.recording.id) }
                            } catch { navigationFailure = String(localized: "这条转录已更新或删除，请重新搜索。") }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(RecordingDatePresentation.title(result.recordedAt ?? result.recording.recordedAt, offset: result.timezoneOffset ?? 0)).phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                            Text(result.hit.text).phoneText(.body).foregroundStyle(MoMoPalette.ink).lineLimit(3)
                        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }.accessibilityIdentifier("library.search.result.\(result.id)")
                }
                if let failure = model.searchFailure { Text(failure).phoneText(.metadata).foregroundStyle(MoMoPalette.failure) }
                else if model.isSearching, !model.searchResults.isEmpty {
                    ProgressView("正在搜索…").frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                else if !model.isSearching, model.searchResults.isEmpty, remoteHits.isEmpty { Text("没有找到相关转录，试试其他关键词。").phoneText(.metadata) }
                if model.hasMoreSearchResults {
                    Button("查看更多搜索结果") { Task { await model.search(query, loadMore: true) } }.frame(minHeight: 44)
                }
            }.padding(.horizontal, 24)
        }
        .modifier(TimelineReadingEdge())
        .overlay {
            if model.isSearching, model.searchResults.isEmpty, remoteHits.isEmpty, model.searchFailure == nil {
                ProgressView("正在搜索…")
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("library.search.loading")
                    .allowsHitTesting(false)
            }
        }
    }

    private func isPagerAligned(to day: TimelineDay) -> Bool {
        guard timeline.days.count > 1 else { return true }
        let width = readingStates.snapshot.viewportWidth
        let expectedContentWidth = CGFloat(timeline.days.count) * width
        return width > 1
            && abs(readingStates.snapshot.contentWidth - expectedContentWidth) <= 1.5
            && readingStates.snapshot.isAligned
            && readingStates.nearestDay(in: timeline.days) == day
    }

    private func scrollPager(to day: TimelineDay, animated: Bool = false) {
        let days = timeline.days
        let width = readingStates.snapshot.viewportWidth
        let contentWidth = readingStates.snapshot.contentWidth
        let applyScroll: () -> Void
        if width > 1,
           let index = days.firstIndex(of: day),
           contentWidth >= CGFloat(days.count) * width - 1.5 {
            readingStates.pendingDaysSync = false
            let targetX = CGFloat(index) * width
            if let currentX = page.point?.x, abs(currentX - targetX) <= 0.5 {
                applyScroll = { page.scrollTo(id: day, anchor: .leading) }
            } else {
                applyScroll = { page.scrollTo(x: targetX) }
            }
        } else {
            readingStates.pendingDaysSync = true
            applyScroll = { page.scrollTo(id: day, anchor: .leading) }
        }
        if animated && !reduceMotion {
            withAnimation(.smooth(duration: 0.25)) { applyScroll() }
        } else {
            applyScroll()
        }
    }

    private func syncPagerToSelectedDayIfNeeded() {
        guard timeline.days.count > 1 else {
            readingStates.pendingDaysSync = false
            return
        }
        guard isTabSelected, readingStates.isPagerSettled else {
            readingStates.pendingDaysSync = true
            return
        }
        guard !isPagerAligned(to: timeline.selectedDay) else {
            readingStates.pendingDaysSync = false
            return
        }
        scrollPager(to: timeline.selectedDay)
    }

    private func updatePagerStuckState() {
        let stuck = isTabSelected && readingStates.isMisalignedWhileIdle
        if isPagerStuck != stuck { isPagerStuck = stuck }
    }

    private func commitSettledDay() {
        let wasUserSwipe = readingStates.pagerInteracted
        readingStates.pagerInteracted = false
        if wasUserSwipe {
            let target = readingStates.nearestDay(in: timeline.days)
                ?? page.viewID(type: TimelineDay.self).flatMap({ timeline.days.contains($0) ? $0 : nil })
                ?? timeline.selectedDay
            timeline.select(target)
        }
        if readingStates.pendingDaysSync {
            scrollPager(to: timeline.selectedDay)
        }
    }

    private func snapMisalignedPager() {
        let target: TimelineDay
        if readingStates.pagerInteracted || page.isPositionedByUser {
            readingStates.pagerInteracted = false
            target = readingStates.nearestDay(in: timeline.days)
                ?? page.viewID(type: TimelineDay.self).flatMap({ timeline.days.contains($0) ? $0 : nil })
                ?? timeline.selectedDay
            timeline.select(target)
        } else {
            target = timeline.selectedDay
        }
        readingStates.pendingDaysSync = false
        isPagerStuck = false
        scrollPager(to: target, animated: true)
    }

    private func select(_ day: TimelineDay) {
        guard dateRange.canRequest(day) else { pendingDay = nil; return }
        guard !dateRange.isUnknown else {
            pendingDay = day
            Task { await timeline.load(timeline.selectedDay) }
            return
        }
        pendingDay = nil
        let adjacent = day == timeline.selectedDay.adding(days: 1) || day == timeline.selectedDay.adding(days: -1)
        readingStates.pagerInteracted = false
        timeline.select(day)
        scrollPager(to: day, animated: adjacent)
    }
    private func choose(_ day: TimelineDay) { select(day); choosingDate = false }
    private func openRecording(_ id: UUID) {
        Task {
            do {
                try await model.ensureRecording(id)
                selectedWindow = nil
                recordingID = id
            } catch {
                navigationFailure = String(localized: "这次录音已不可用，请刷新转录。")
            }
        }
    }


}

private struct LibraryTimelineSearch: Equatable { let query: String; let revision: UInt64 }

private struct TimelinePagerSnapshot: Equatable {
    var viewportWidth: CGFloat = 0
    var contentWidth: CGFloat = 0
    var nearestIndex: Int = 0
    var isAligned = true

    init() {}

    init(_ geometry: ScrollGeometry) {
        let width = geometry.containerSize.width
        let content = geometry.contentSize.width
        self.viewportWidth = width
        self.contentWidth = content
        guard width > 1, content >= width else {
            self.nearestIndex = 0
            self.isAligned = true
            return
        }
        let offset = geometry.contentOffset.x + geometry.contentInsets.leading
        let maxOffset = max(0, content - width)
        let clampedIndex = max(0, Int((min(max(offset, 0), maxOffset) / width).rounded()))
        let alignedOffset = CGFloat(clampedIndex) * width
        self.nearestIndex = clampedIndex
        self.isAligned = offset >= -1.5 && offset <= maxOffset + 1.5 && abs(offset - alignedOffset) <= 1.5
    }
}

// Each mounted day observes only its own scroll position. The store keeps positions when pages unmount.
@MainActor private final class TimelineDayReadingStates {
    private var values: [TimelineDay: TimelineDayReadingState] = [:]
    var pagerPhase: ScrollPhase = .idle
    var pagerInteracted = false
    var pendingDaysSync = false
    var snapshot = TimelinePagerSnapshot()

    var isPagerSettled: Bool {
        pagerPhase == .idle && !pagerInteracted
    }

    var isMisalignedWhileIdle: Bool {
        pagerPhase == .idle
            && snapshot.viewportWidth > 1
            && snapshot.contentWidth >= snapshot.viewportWidth
            && !snapshot.isAligned
    }

    func state(for day: TimelineDay) -> TimelineDayReadingState {
        if let state = values[day] { return state }
        let state = TimelineDayReadingState()
        values[day] = state
        return state
    }

    func nearestDay(in days: [TimelineDay]) -> TimelineDay? {
        guard !days.isEmpty, snapshot.viewportWidth > 1 else { return nil }
        let index = min(max(snapshot.nearestIndex, 0), days.count - 1)
        return days[index]
    }

    func alignedDay(in days: [TimelineDay]) -> TimelineDay? {
        guard snapshot.isAligned else { return nil }
        return nearestDay(in: days)
    }
}

private enum TimelineScrollItemID: Hashable {
    case top
    case early
    case window(TimelineWindowID)

    var windowID: TimelineWindowID? {
        if case .window(let id) = self { return id }
        return nil
    }
}

@MainActor @Observable private final class TimelineDayReadingState {
    var position = ScrollPosition(idType: TimelineScrollItemID.self)
    var positioned = false
    var userScrolled = false
    var earlyExpanded: Bool?
}

private struct TimelineDayPage: View {
    let day: TimelineDay
    let timeline: TimelineModel
    @Bindable var reading: TimelineDayReadingState
    let isSelectedDay: Bool
    let isMacDisconnected: Bool
    let pendingClockTick: Int
    let dateRange: TimelineDateRange
    let dayContext: TimelineDayContext?
    let illustrations: LifeIllustrationStore?
    let dayIllustrations: [LifeIllustration]
    let refresh: () async -> Void
    let openDatePicker: () -> Void
    let open: (TimelineDestination) -> Void
    let openIllustration: (LifeIllustration) -> Void
    let openIllustrationMap: (LifeIllustration) -> Void
    let showIllustrationSource: (LifeIllustration) -> Void
    let illustrationFailure: (String) -> Void

    @AppStorage(TranscriptReadingBoundary.defaultsKey) private var earlyHour = TranscriptReadingBoundary.defaultHour
    @State private var sunClockTick = 0
    @State private var expandedAlertGroupIDs: Set<String> = []

    private var isToday: Bool { day == TimelineDay(Date()) }
    private var hasIllustrations: Bool { illustrations != nil && !dayIllustrations.isEmpty }

    private func scrollToTop() {
        reading.positioned = true
        var position = ScrollPosition(idType: TimelineScrollItemID.self)
        position.scrollTo(id: TimelineScrollItemID.top, anchor: .top)
        reading.position = position
    }

    private func windowItem(
        _ window: TimelineWindow,
        connected: Bool,
        continuesFromPrevious: Bool,
        repeatedClockRanges: Set<TimelineWindowID>,
        now: Date
    ) -> some View {
        Button { open(TimelineDestination(windowID: window.id)) } label: {
            TimelineRow(
                window: window,
                summary: timeline.displaySummary(for: window),
                status: TimelinePresentation.status(window),
                connected: connected,
                continuesFromPrevious: continuesFromPrevious,
                includeUTCOffset: repeatedClockRanges.contains(window.id),
                isMacDisconnected: isMacDisconnected,
                now: now
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("timeline.window.\(window.id.key)")
        .id(TimelineScrollItemID.window(window.id))
    }

    var body: some View {
        let _ = sunClockTick
        let _ = pendingClockTick
        let now = Date()
        let windows = timeline.listWindows[day] ?? []
        let repeatedClockRanges = timeline.repeatedClockRanges[day] ?? []
        let projection = TimelinePresentation.projectDay(
            windows: windows,
            earlyHour: earlyHour,
            isMacDisconnected: isMacDisconnected,
            now: now
        )
        let early = projection.earlyWindows
        let daytime = projection.daytimeWindows
        let expanded = reading.earlyExpanded ?? TranscriptReadingBoundary.initiallyExpanded(
            hasDaytime: !daytime.isEmpty, isToday: isToday, hour: earlyHour)
        let visible = expanded ? projection.visibleWindows : daytime
        let renderedSunCount = dayContext?.sun?.occurredEvents(by: now).count ?? 0
        let spineEntries = TimelinePresentation.spineEntries(
            windows: visible,
            dayContext: dayContext,
            isMacDisconnected: isMacDisconnected,
            hasAnyWindows: !projection.visibleWindows.isEmpty,
            anchorEnd: projection.anchorEnd,
            now: now
        )
        let hasEarlyRow = !early.isEmpty

        return VStack(alignment: .leading, spacing: 0) {
            TimelineEditorialMastheadView(
                dayNumber: day.day,
                monthWeekdayText: TimelineDate.monthWeekday(day),
                isToday: isToday,
                accessibilityDayLabel: TimelineDate.day(day),
                weather: dayContext?.weather,
                datePickerAccessibilityID: isSelectedDay ? "timeline.datePicker" : nil,
                onPickDate: openDatePicker
            )
            .background(MoMoPalette.canvas)
            .zIndex(1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear
                        .frame(height: 1)
                        .id(TimelineScrollItemID.top)
                        .accessibilityHidden(true)

                    if let illustrations, !dayIllustrations.isEmpty {
                        LifeIllustrationStripView(
                            items: dayIllustrations,
                            store: illustrations,
                            horizontalMargin: 0,
                            open: openIllustration,
                            openMap: openIllustrationMap,
                            showSource: showIllustrationSource,
                            failure: illustrationFailure
                        )
                        .padding(.top, 3)
                        .padding(.bottom, 16)
                    } else {
                        Color.clear
                            .frame(height: 5)
                            .accessibilityHidden(true)
                    }

                    if hasEarlyRow {
                        TimelineEarlySpineRow(
                            count: early.count,
                            rangeLabel: "00:00–" + TranscriptReadingBoundary.label(for: earlyHour),
                            isExpanded: expanded,
                            connected: !spineEntries.isEmpty,
                            canvasColor: MoMoPalette.canvas
                        ) {
                            reading.earlyExpanded = !expanded
                        }
                        .id(TimelineScrollItemID.early)
                    }

                    ForEach(Array(spineEntries.enumerated()), id: \.element.id) { index, entry in
                        let continues = hasEarlyRow || index > 0
                        let connected = index < spineEntries.count - 1
                        switch entry {
                        case .window(let window):
                            windowItem(
                                window,
                                connected: connected,
                                continuesFromPrevious: continues,
                                repeatedClockRanges: repeatedClockRanges,
                                now: now
                            )
                        case .alertPendingGroup(let groupID, let alertWindows, let timeLabel, let endTimeLabel, let statusLabel, let trailingLabel, _):
                            let isGroupExpanded = alertWindows.count > 1 && expandedAlertGroupIDs.contains(groupID)
                            Button {
                                if alertWindows.count <= 1, let only = alertWindows.first {
                                    open(TimelineDestination(windowID: only.id))
                                } else if expandedAlertGroupIDs.contains(groupID) {
                                    expandedAlertGroupIDs.remove(groupID)
                                } else {
                                    expandedAlertGroupIDs.insert(groupID)
                                }
                            } label: {
                                TimelineTranscriptSpineRow(
                                    timeLabel: timeLabel,
                                    endTimeLabel: endTimeLabel,
                                    title: nil,
                                    lead: "",
                                    statusLabel: statusLabel,
                                    statusTone: .alert,
                                    trailingLabel: trailingLabel,
                                    isStatusTrailing: false,
                                    speakersText: nil,
                                    markCount: 0,
                                    connected: connected || isGroupExpanded,
                                    continuesFromPrevious: continues,
                                    canvasColor: MoMoPalette.canvas,
                                    bottomSpacing: isGroupExpanded ? 12 : 22
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("timeline.alertPending.\(alertWindows.first?.id.key ?? groupID)")
                            if isGroupExpanded {
                                ForEach(Array(alertWindows.enumerated()), id: \.element.id) { subIdx, alertWindow in
                                    windowItem(
                                        alertWindow,
                                        connected: subIdx < alertWindows.count - 1 || connected,
                                        continuesFromPrevious: true,
                                        repeatedClockRanges: repeatedClockRanges,
                                        now: now
                                    )
                                }
                            }
                        case .sun(let kind, let timeLabel, _):
                            TimelineAmbientSpineRow(
                                timeLabel: timeLabel,
                                symbolName: kind.symbolName,
                                symbolColor: kind.symbolColor,
                                title: kind.displayTitle,
                                trailingLabel: nil,
                                connected: connected,
                                continuesFromPrevious: continues,
                                canvasColor: MoMoPalette.canvas,
                                accessibilityID: kind.accessibilityID
                            )
                        case .workout(_, let timeLabel, _, let symbolName, let title, let durationMinutes):
                            TimelineAmbientSpineRow(
                                timeLabel: timeLabel,
                                symbolName: symbolName,
                                symbolColor: TimelineAccentColors.green,
                                title: title,
                                trailingLabel: TimelineDate.compactMinutes(durationMinutes),
                                connected: connected,
                                continuesFromPrevious: continues,
                                canvasColor: MoMoPalette.canvas,
                                accessibilityID: "timeline.ambient.workout"
                            )
                        case .exercise(let minutes, _):
                            TimelineAmbientSpineRow(
                                timeLabel: String(localized: "全天"),
                                symbolName: "figure.run",
                                symbolColor: TimelineAccentColors.green,
                                title: String(localized: "锻炼"),
                                trailingLabel: TimelineDate.compactMinutes(minutes),
                                connected: connected,
                                continuesFromPrevious: continues,
                                canvasColor: MoMoPalette.canvas,
                                accessibilityID: "timeline.ambient.exercise"
                            )
                        }
                    }

                    if !early.isEmpty, daytime.isEmpty {
                        Text("当天暂无 \(TranscriptReadingBoundary.label(for: earlyHour)) 后记录")
                            .phoneText(.caption).foregroundStyle(MoMoPalette.muted)
                            .padding(.top, 4)
                            .accessibilityIdentifier("timeline.early.only")
                    }
                    if let failure = timeline.failures[day] {
                        Text(failure).phoneText(.metadata).foregroundStyle(MoMoPalette.failure)
                        Button("重试") { Task { await timeline.load(day) } }.frame(minHeight: 44)
                    } else if projection.visibleWindows.isEmpty, timeline.snapshots[day] != nil,
                              !timeline.loading.contains(day), !dateRange.isUnknown {
                        ContentUnavailableView(timeline.earliestDay == nil ? String(localized: "还没有可读的转录") : String(localized: "这一天没有可读的转录"),
                            systemImage: "waveform", description: Text(timeline.earliestDay == nil
                                ? String(localized: "在 Apple Watch 上开始录音，内容会自动出现在这里。")
                                : String(localized: "有说话的时段会显示在这里，长时间安静不会占据时间线。")))
                            .accessibilityIdentifier("timeline.day.empty")
                    }
                }
                .scrollTargetLayout()
                .padding(.bottom, 24)
            }
            .overlay {
                if projection.visibleWindows.isEmpty, timeline.failures[day] == nil,
                   timeline.snapshots[day] == nil || timeline.loading.contains(day) || dateRange.isUnknown {
                    ProgressView("正在读取记录")
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("timeline.day.loading")
                        .allowsHitTesting(false)
                }
            }
            .defaultScrollAnchor(.top, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .scrollPosition(Binding(get: {
                reading.position
            }, set: { position in
                // Offscreen pages must not replace this day's saved reading position.
                guard day == timeline.selectedDay else { return }
                reading.position = position
            }))
            .onScrollPhaseChange { _, phase in
                guard day == timeline.selectedDay, phase == .tracking || phase == .interacting else { return }
                // A delayed first load must not take control back after the reader starts scrolling.
                reading.positioned = true
                reading.userScrolled = true
            }
            .onChange(of: timeline.currentID(reading.position.viewID(type: TimelineScrollItemID.self)?.windowID)) { _, replacement in
                guard let previous = reading.position.viewID(type: TimelineScrollItemID.self)?.windowID,
                      let replacement, replacement != previous else { return }
                reading.position.scrollTo(id: TimelineScrollItemID.window(replacement))
            }
            .onChange(of: projection.visibleWindows.isEmpty, initial: true) { _, empty in
                guard !empty else { return }
                if reading.earlyExpanded == nil { reading.earlyExpanded = expanded }
                guard day == timeline.selectedDay, !reading.positioned else { return }
                scrollToTop()
            }
            .onChange(of: earlyHour) {
                reading.earlyExpanded = TranscriptReadingBoundary.initiallyExpanded(
                    hasDaytime: !daytime.isEmpty, isToday: isToday, hour: earlyHour)
            }
            .refreshable { await refresh() }
            .modifier(TimelineReadingEdge())
            .clipped()
        }
        // Keep the gutter outside the scrollable coordinate space. When archive
        // regrouping replaces a row ID, scrollTo(id:) can otherwise align that
        // inset target horizontally and consume the 24pt page margin.
        .padding(.horizontal, 24)
        .observeSunTransitions(sun: dayContext?.sun, renderedCount: renderedSunCount) {
            sunClockTick &+= 1
        }
    }
}

// The date masthead stays pinned above each day's vertical scroll view so scrolling
// or pulling to refresh never drags the date header off-screen. Soften content crossing its bottom edge.
private struct TimelineReadingEdge: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pastTop = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > 1
            } action: { _, pastTop in
                self.pastTop = pastTop
            }
            .overlay(alignment: .top) {
                if !reduceTransparency {
                    LinearGradient(
                        stops: [
                            .init(color: MoMoPalette.canvas, location: 0),
                            .init(color: MoMoPalette.canvas.opacity(0.88), location: 0.35),
                            .init(color: MoMoPalette.canvas.opacity(0), location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 22)
                    .opacity(pastTop ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: pastTop)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}

private struct RemoteRecordingExcerpt: View {
    let hit: RecordingSearchMatch
    let client: AgentClient
    @State private var text: String?
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                if let text { Text(text).textSelection(.enabled) }
                else if let failure { Text(failure) }
                else { ProgressView("读取原文") }
            }.padding().navigationTitle("原文")
            .toolbar { Button("完成") { dismiss() } }
            .task {
                do { text = try await client.readSearchMatch(hit) }
                catch { if !Task.isCancelled { failure = String(localized: "暂时无法核对这段原文，请重新搜索。") } }
            }
        }
    }
}

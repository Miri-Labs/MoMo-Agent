import CoreLocation
import Foundation
import Observation
import OSLog
import MoMoAgentClient
import MoMoArchive
#if canImport(WeatherKit)
import WeatherKit
#endif

struct WeatherAttributionInfo: Equatable, Sendable {
    let markLightURL: URL?
    let markDarkURL: URL?
    let legalURL: URL

    static let fallbackLegalURL = URL(string: "https://weatherkit.apple.com/legal-attribution.html")!
}

/// Manages per-day timeline ambient context (WeatherKit daily weather, WeatherKit/NOAA sunrise & sunset,
/// and HealthKit daily exercise), disk caching with TTL, and best-effort read-only sync to Mac.
@MainActor @Observable
final class TimelineDayContextStore {
    private(set) var contexts: [String: TimelineDayContext] = [:]
    private(set) var weatherAttribution: WeatherAttributionInfo?

    @ObservationIgnored private let cacheURL: URL
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let healthProvider: @MainActor () -> PhoneHealthSync?
    @ObservationIgnored private let sourcesProvider: @MainActor () -> PhoneSourcesSync?
    @ObservationIgnored private let illustrationsProvider: @MainActor () -> LifeIllustrationStore?
    @ObservationIgnored private let clientProvider: @MainActor () -> AgentClient?
    @ObservationIgnored private var inFlightDays: Set<String> = []
    @ObservationIgnored private var pendingForceRefreshDays: Set<String> = []
    @ObservationIgnored private var lastWeatherReadAt: [String: Date] = [:]
    @ObservationIgnored private var lastExerciseReadAt: [String: Date] = [:]
    @ObservationIgnored private var dirtyDayKeys: Set<String> = []
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var diskSaveTask: Task<Void, Never>?
    @ObservationIgnored private var weatherKitBlockedForSession = false
    @ObservationIgnored private var weatherBackoffUntil: Date?
    @ObservationIgnored private var syncUnsupportedOnMac = false
    @ObservationIgnored private var attributionLoaded = false
    @ObservationIgnored private let logger = Logger(subsystem: "com.momoagent.ios", category: "TimelineDayContext")

    private static let todayWeatherTTL: TimeInterval = 60 * 60
    private static let todayExerciseTTL: TimeInterval = 5 * 60
    private static let historicalRetryCooldown: TimeInterval = 15 * 60
    private static let weatherTransientBackoff: TimeInterval = 10 * 60
    private static let maxCachedDays = 180

    private struct DiskPayload: Codable, Sendable {
        let schemaVersion: Int
        let items: [TimelineDayContext]
        let dirtyDayKeys: [String]?

        init(schemaVersion: Int, items: [TimelineDayContext], dirtyDayKeys: [String] = []) {
            self.schemaVersion = schemaVersion
            self.items = items
            self.dirtyDayKeys = dirtyDayKeys
        }
    }

    init(
        rootURL: URL,
        deviceID: UUID,
        healthProvider: @escaping @MainActor () -> PhoneHealthSync?,
        sourcesProvider: @escaping @MainActor () -> PhoneSourcesSync?,
        illustrationsProvider: @escaping @MainActor () -> LifeIllustrationStore?,
        clientProvider: @escaping @MainActor () -> AgentClient?
    ) {
        self.cacheURL = rootURL.appendingPathComponent("Library/Caches/MoMoAgent/timeline-day-context-v1.json")
        self.deviceID = deviceID
        self.healthProvider = healthProvider
        self.sourcesProvider = sourcesProvider
        self.illustrationsProvider = illustrationsProvider
        self.clientProvider = clientProvider
        loadCacheFromDisk()
        #if DEBUG
        seedUITestContextIfRequested()
        #endif
    }

    func context(for day: TimelineDay) -> TimelineDayContext? {
        contexts[Self.dayKey(for: day)]
    }

    func context(forDayKey key: String) -> TimelineDayContext? {
        contexts[key]
    }

    func resetSessionWeatherAvailability() {
        weatherKitBlockedForSession = false
        weatherBackoffUntil = nil
        syncUnsupportedOnMac = false
    }

    func handleHealthDisabled() {
        stripCachedExerciseWhenHealthDisabled()
    }

    func load(day: TimelineDay, forceRefresh: Bool = false) async {
        let key = Self.dayKey(for: day)
        if inFlightDays.contains(key) {
            if forceRefresh {
                pendingForceRefreshDays.insert(key)
            }
            return
        }
        inFlightDays.insert(key)
        do {
            defer { inFlightDays.remove(key) }
            await performLoad(day: day, key: key, forceRefresh: forceRefresh)
        }

        // If an explicit pull-to-refresh arrived while an automatic load was in flight, execute it once now.
        if pendingForceRefreshDays.remove(key) != nil, !Task.isCancelled {
            await load(day: day, forceRefresh: true)
        }
    }

    private func performLoad(day: TimelineDay, key: String, forceRefresh: Bool) async {

        let healthEnabled = healthProvider()?.enabled == true
        if !healthEnabled {
            stripCachedExerciseWhenHealthDisabled()
        }

        let calendar = Calendar.current
        let today = TimelineDay(Date(), calendar: calendar)
        guard day <= today else { return }
        let isToday = day == today
        let now = Date()
        let existing = contexts[key]

        // Finalized historical days already carry verified weather; only re-check exercise if Health was enabled later
        // or a cached day recorded workouts before timed workout entries were populated.
        let missingTimedWorkouts = existing?.exercise.map { $0.workoutCount > 0 && $0.workouts.isEmpty } ?? false
        let needsLateHealthBackfill = healthEnabled && (existing?.exercise == nil || missingTimedWorkouts) && lastExerciseReadAt[key] == nil
        if !forceRefresh, !isToday, let existing, existing.isFinalized, !needsLateHealthBackfill {
            return
        }

        let coordinate = resolveCoordinate(forDayKey: key, calendar: calendar)
        let coarse = coordinate.map { Self.coarsenCoordinate(latitude: $0.latitude, longitude: $0.longitude) }

        let weatherInBackoff = weatherBackoffUntil.map { now < $0 } ?? false
        let shouldQueryWeather: Bool = {
            guard coarse != nil, !weatherKitBlockedForSession else { return false }
            if forceRefresh { return true }
            guard !weatherInBackoff else { return false }
            if !isToday {
                guard existing?.weather == nil else { return false }
                if let last = lastWeatherReadAt[key], now.timeIntervalSince(last) < Self.historicalRetryCooldown {
                    return false
                }
                return true
            }
            guard existing?.weather != nil else { return true }
            let lastRead = lastWeatherReadAt[key] ?? existing?.updatedAt ?? .distantPast
            return now.timeIntervalSince(lastRead) >= Self.todayWeatherTTL
        }()

        let shouldQueryExercise: Bool = {
            guard healthEnabled else { return false }
            if forceRefresh { return true }
            if !isToday {
                if existing?.exercise != nil && !missingTimedWorkouts { return false }
                if let last = lastExerciseReadAt[key], now.timeIntervalSince(last) < Self.historicalRetryCooldown {
                    return false
                }
                return true
            }
            if let last = lastExerciseReadAt[key], now.timeIntervalSince(last) < Self.todayExerciseTTL {
                return false
            }
            return true
        }()

        var nextWeather = existing?.weather
        var nextSun = existing?.sun
        var nextExercise = healthEnabled ? existing?.exercise : nil

        if shouldQueryExercise {
            do {
                let fetchedExercise = try await healthProvider()?.readDayExercise(for: key, calendar: calendar)
                guard !Task.isCancelled else { return }
                lastExerciseReadAt[key] = now
                if let fetchedExercise {
                    nextExercise = fetchedExercise
                } else if isToday || forceRefresh {
                    nextExercise = nil
                }
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                // Keep existing exercise intact on transient HealthKit errors (e.g. locked-device database inaccessible).
                logger.debug("HealthKit day exercise unavailable for \(key, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        guard !Task.isCancelled else { return }

        if shouldQueryWeather, let coarse {
            let fetched = await fetchWeatherKitDay(day: day, latitude: coarse.latitude, longitude: coarse.longitude, calendar: calendar)
            guard !Task.isCancelled else { return }
            lastWeatherReadAt[key] = now
            if let fetched {
                nextWeather = fetched.weather
                if let sun = fetched.sun {
                    nextSun = sun
                }
            }
        }

        guard !Task.isCancelled else { return }

        // Offline / Personal-Team / quota-exhausted fallback: compute local NOAA sunrise & sunset from coordinates.
        if nextSun?.sunset == nil, let coarse,
           let solar = SolarCalculator.solarTimes(
            year: day.year,
            month: day.month,
            day: day.day,
            latitude: coarse.latitude,
            longitude: coarse.longitude,
            timeZone: calendar.timeZone
           ),
           solar.sunrise != nil || solar.sunset != nil {
            let noon = day.date(calendar: calendar).addingTimeInterval(12 * 3600)
            nextSun = DaySunSummary(
                sunrise: solar.sunrise,
                sunset: solar.sunset,
                timezoneOffsetSeconds: calendar.timeZone.secondsFromGMT(for: noon),
                source: "local_noaa"
            )
        }

        // Only mark a historical day permanently finalized once WeatherKit weather has actually been stored.
        // Weatherless fallback days (Personal Team build, offline, or missing coordinates) stay non-finalized
        // so upgrading builds or arriving location visits can enrich them later.
        let finalized = !isToday && nextWeather != nil

        let updated = TimelineDayContext(
            dayKey: key,
            weather: nextWeather,
            sun: nextSun,
            exercise: nextExercise,
            updatedAt: now,
            isFinalized: finalized
        )

        let materiallyChanged =
            existing?.weather != updated.weather
            || existing?.sun != updated.sun
            || existing?.exercise != updated.exercise
            || existing?.isFinalized != updated.isFinalized

        if materiallyChanged || (existing == nil && !updated.isEmpty) {
            if updated.isEmpty {
                contexts.removeValue(forKey: key)
            } else {
                contexts[key] = updated
                dirtyDayKeys.insert(key)
            }
            scheduleDiskSave()
            if !dirtyDayKeys.isEmpty {
                scheduleRemoteSync()
            }
        }
    }

    func flushPendingSyncToMac() {
        syncUnsupportedOnMac = false
        guard !dirtyDayKeys.isEmpty else { return }
        scheduleRemoteSync(delayNanoseconds: 300_000_000)
    }

    func ensureWeatherAttributionLoaded() async {
        guard !attributionLoaded else { return }
        #if canImport(WeatherKit)
        do {
            let attr = try await WeatherService.shared.attribution
            weatherAttribution = WeatherAttributionInfo(
                markLightURL: attr.combinedMarkLightURL,
                markDarkURL: attr.combinedMarkDarkURL,
                legalURL: attr.legalPageURL
            )
            attributionLoaded = true
        } catch {
            // Keep default Apple WeatherKit legal URL fallback and allow retrying when online.
        }
        #endif
    }

    nonisolated static func coarsenCoordinate(latitude: Double, longitude: Double) -> (latitude: Double, longitude: Double) {
        let lat = (latitude * 100.0).rounded() / 100.0
        let lon = (longitude * 100.0).rounded() / 100.0
        return (min(90.0, max(-90.0, lat)), min(180.0, max(-180.0, lon)))
    }

    static func dayKey(for day: TimelineDay) -> String {
        String(format: "%04d-%02d-%02d", day.year, day.month, day.day)
    }

    private func stripCachedExerciseWhenHealthDisabled() {
        var changed = false
        let now = Date()
        for (key, item) in contexts where item.exercise != nil {
            let cleaned = TimelineDayContext(
                dayKey: item.dayKey,
                weather: item.weather,
                sun: item.sun,
                exercise: nil,
                updatedAt: now,
                isFinalized: item.isFinalized
            )
            if cleaned.isEmpty {
                contexts.removeValue(forKey: key)
                dirtyDayKeys.remove(key)
            } else {
                contexts[key] = cleaned
                dirtyDayKeys.insert(key)
            }
            changed = true
        }
        if changed {
            lastExerciseReadAt.removeAll()
            scheduleDiskSave()
            if !dirtyDayKeys.isEmpty {
                scheduleRemoteSync()
            }
        }
    }

    private func resolveCoordinate(forDayKey key: String, calendar: Calendar) -> (latitude: Double, longitude: Double)? {
        if let visit = sourcesProvider()?.bestVisitCoordinate(forDayKey: key, calendar: calendar) {
            return visit
        }
        if let items = illustrationsProvider()?.readyItems(forDay: key),
           let coord = items.compactMap(\.coordinate).first {
            return (coord.latitude, coord.longitude)
        }
        return nil
    }

    private func fetchWeatherKitDay(
        day: TimelineDay,
        latitude: Double,
        longitude: Double,
        calendar: Calendar
    ) async -> (weather: DayWeatherSummary, sun: DaySunSummary?)? {
        #if canImport(WeatherKit)
        guard let dayStart = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)),
              let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
            return nil
        }
        let location = CLLocation(latitude: latitude, longitude: longitude)
        do {
            let forecast = try await WeatherService.shared.weather(
                for: location,
                including: .daily(startDate: dayStart, endDate: dayEnd)
            )
            let matched = forecast.forecast.first { calendar.isDate($0.date, inSameDayAs: dayStart) }
                ?? forecast.forecast.first
            guard let item = matched else { return nil }
            let rawHigh = Int(item.highTemperature.converted(to: .celsius).value.rounded())
            let rawLow = Int(item.lowTemperature.converted(to: .celsius).value.rounded())
            let clampedHigh = min(100, max(-100, max(rawHigh, rawLow)))
            let clampedLow = min(100, max(-100, min(rawHigh, rawLow)))
            let symbolName = item.symbolName.trimmingCharacters(in: .whitespacesAndNewlines)
            let conditionCode = item.condition.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let weather = DayWeatherSummary(
                symbolName: symbolName.isEmpty ? "cloud.sun.fill" : symbolName,
                conditionCode: conditionCode.isEmpty ? "cloudy" : conditionCode,
                highCelsius: clampedHigh,
                lowCelsius: clampedLow
            )
            let noon = dayStart.addingTimeInterval(12 * 3600)
            let sun: DaySunSummary? = (item.sun.sunrise != nil || item.sun.sunset != nil)
                ? DaySunSummary(
                    sunrise: item.sun.sunrise,
                    sunset: item.sun.sunset,
                    timezoneOffsetSeconds: calendar.timeZone.secondsFromGMT(for: noon),
                    source: "weatherkit"
                )
                : nil
            weatherBackoffUntil = nil
            if !attributionLoaded {
                Task { [weak self] in await self?.ensureWeatherAttributionLoaded() }
            }
            return (weather, sun)
        } catch {
            if error is CancellationError || Task.isCancelled { return nil }
            let ns = error as NSError
            let isAuthOrEntitlementFailure: Bool = {
                if let weatherError = error as? WeatherError, weatherError == .permissionDenied {
                    return true
                }
                if ns.domain.contains("JWT") || ns.domain.contains("WeatherDaemon.WDSJWTAuthenticatorServiceListener") {
                    return true
                }
                if ns.domain.contains("WeatherDaemon") && (ns.code == 1 || ns.code == 2) {
                    return true
                }
                return false
            }()
            if isAuthOrEntitlementFailure {
                // Personal Team local builds without WeatherKit entitlement or unprovisioned simulators fail
                // immediately with an auth/JWT error; back off for the session so paging stays instant.
                weatherKitBlockedForSession = true
            } else {
                // Transient network / 429 / 5xx errors cool down briefly instead of spamming on every swipe.
                weatherBackoffUntil = Date().addingTimeInterval(Self.weatherTransientBackoff)
            }
            logger.debug("WeatherKit unavailable for \(Self.dayKey(for: day), privacy: .public): \(ns.domain, privacy: .public) \(ns.code)")
            return nil
        }
        #else
        return nil
        #endif
    }

    private func loadCacheFromDisk() {
        guard let data = try? Data(contentsOf: cacheURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let payload = try? decoder.decode(DiskPayload.self, from: data),
              payload.schemaVersion == 1 else { return }
        var map: [String: TimelineDayContext] = [:]
        for item in payload.items {
            map[item.dayKey] = item
        }
        contexts = map
        if let pending = payload.dirtyDayKeys {
            dirtyDayKeys = Set(pending.filter { map[$0] != nil })
        }
    }

    private func scheduleDiskSave() {
        diskSaveTask?.cancel()
        let snapshot = Array(
            contexts.values
                .sorted { $0.dayKey > $1.dayKey }
                .prefix(Self.maxCachedDays)
        )
        let keptKeys = Set(snapshot.map(\.dayKey))
        let pendingDirty = Array(dirtyDayKeys.intersection(keptKeys)).sorted(by: >)
        let targetURL = cacheURL
        diskSaveTask = Task.detached(priority: .utility) {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard !Task.isCancelled else { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(DiskPayload(schemaVersion: 1, items: snapshot, dirtyDayKeys: pendingDirty)) else { return }
            let dir = targetURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: targetURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func scheduleRemoteSync(delayNanoseconds: UInt64 = 2_000_000_000) {
        guard !syncUnsupportedOnMac else { return }
        syncTask?.cancel()
        syncTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(nanoseconds: delayNanoseconds) } catch { return }
            guard let self, !Task.isCancelled else { return }
            await self.pushDirtyToMac()
        }
    }

    private func pushDirtyToMac() async {
        guard !syncUnsupportedOnMac else { return }
        // Defensive egress invariant: never POST cached HealthKit exercise after Health has been disabled.
        if healthProvider()?.enabled != true {
            stripCachedExerciseWhenHealthDisabled()
        }
        guard !dirtyDayKeys.isEmpty, let client = clientProvider() else { return }
        let keys = Array(dirtyDayKeys.sorted(by: >).prefix(60))
        let batch = keys.compactMap { contexts[$0] }.filter { !$0.isEmpty }
        let sentVersions = Dictionary(uniqueKeysWithValues: batch.map { ($0.dayKey, $0.updatedAt) })
        guard !batch.isEmpty else {
            for key in keys where contexts[key]?.isEmpty != false {
                dirtyDayKeys.remove(key)
            }
            scheduleDiskSave()
            return
        }
        func clearMatchingVersions() {
            for key in keys {
                guard let current = contexts[key], !current.isEmpty else {
                    dirtyDayKeys.remove(key)
                    continue
                }
                if sentVersions[key] == current.updatedAt {
                    dirtyDayKeys.remove(key)
                }
            }
        }
        do {
            _ = try await client.syncTimelineDayContexts(batch, deviceID: deviceID)
            clearMatchingVersions()
            scheduleDiskSave()
            if !dirtyDayKeys.isEmpty {
                scheduleRemoteSync(delayNanoseconds: 500_000_000)
            }
        } catch let AgentClientError.http(code, _, _, _) where code == 404 {
            // Older Mac server without /v1/timeline-day-context: pause until next reconnect.
            syncUnsupportedOnMac = true
        } catch let AgentClientError.http(code, _, _, _) where code == 400 || code == 413 || code == 422 {
            // Permanent payload rejection (matches PhoneHealthSync): drop matching versions only; keep 401 for re-auth retry.
            clearMatchingVersions()
            scheduleDiskSave()
            logger.debug("Dropped timeline day context batch on permanent HTTP \(code)")
        } catch {
            // Transient error or 401 auth failure: keep dirty keys queued for the next reconnect / re-auth.
        }
    }

    #if DEBUG
    private func seedUITestContextIfRequested() {
        guard ProcessInfo.processInfo.environment["MOMO_UI_TEST_DAY_CONTEXT"] == "1" else { return }
        let calendar = Calendar.current
        let today = TimelineDay(Date(), calendar: calendar)
        let key = Self.dayKey(for: today)
        let dayStart = today.date(calendar: calendar)
        let sunset = calendar.date(bySettingHour: 17, minute: 1, second: 0, of: dayStart)
        let sunrise = calendar.date(bySettingHour: 6, minute: 48, second: 0, of: dayStart)
        let workoutStart = calendar.date(bySettingHour: 18, minute: 30, second: 0, of: dayStart) ?? dayStart
        let sunOffset = calendar.timeZone.secondsFromGMT(for: sunset ?? dayStart)
        let workoutOffset = calendar.timeZone.secondsFromGMT(for: workoutStart)
        contexts[key] = TimelineDayContext(
            dayKey: key,
            weather: DayWeatherSummary(symbolName: "cloud.snow", conditionCode: "snow", highCelsius: 5, lowCelsius: 1),
            sun: DaySunSummary(
                sunrise: sunrise,
                sunset: sunset,
                timezoneOffsetSeconds: sunOffset,
                source: "local_noaa"
            ),
            exercise: DayExerciseSummary(
                totalMinutes: 40,
                workoutCount: 1,
                workouts: [
                    DayWorkoutItem(
                        startAt: workoutStart,
                        durationMinutes: 40,
                        activityType: "running",
                        timezoneOffsetSeconds: workoutOffset
                    )
                ]
            ),
            updatedAt: Date(),
            isFinalized: false
        )
    }
    #endif
}

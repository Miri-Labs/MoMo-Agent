import Foundation
import HealthKit
import MoMoAgentClient

struct PhoneHealthReadResult: Sendable {
    var observations: [HealthSnapshot.Observation] = []
    var sleepSessions: [HealthSnapshot.SleepSession] = []
    var workouts: [HealthSnapshot.WorkoutSummary] = []
    var activitySummaries: [HealthSnapshot.ActivityRingSummary] = []
}

@MainActor
protocol PhoneHealthReading {
    var available: Bool { get }
    func authorize() async throws
    func read(now: Date, start: Date, calendar: Calendar) async throws -> [HealthSnapshot.Observation]
    func readSnapshot(now: Date, start: Date, calendar: Calendar) async throws -> PhoneHealthReadResult
    func readDayExercise(for dayKey: String, calendar: Calendar) async throws -> DayExerciseSummary?
}

extension PhoneHealthReading {
    func readSnapshot(now: Date, start: Date, calendar: Calendar) async throws -> PhoneHealthReadResult {
        PhoneHealthReadResult(observations: try await read(now: now, start: start, calendar: calendar))
    }
    func readDayExercise(for dayKey: String, calendar: Calendar) async throws -> DayExerciseSummary? { nil }
}

@MainActor
final class PhoneHealthReader: PhoneHealthReading {
    private let store = HKHealthStore()
    var available: Bool { HKHealthStore.isHealthDataAvailable() }

    private struct CumulativeSpec: @unchecked Sendable {
        let metric: String; let type: HKQuantityType; let hkUnit: HKUnit; let unitLabel: String
    }
    private struct VitalSpec: @unchecked Sendable {
        let metric: String; let type: HKQuantityType; let hkUnit: HKUnit; let unitLabel: String
        let scale: Double; let includeDailyAverage: Bool
    }
    private struct RawSleepSample: Sendable {
        enum Stage: Sendable { case inBed, awake, deep, core, rem, asleepUnspecified }
        let stage: Stage; let start, end: Double; let sourceName, sourceBundle: String
    }
    private struct DayWindow: Sendable { let start, end: Date }
    private struct HealthStoreBox: @unchecked Sendable { let store: HKHealthStore }

    private nonisolated static var cumulativeSpecs: [CumulativeSpec] {
        [
            .init(metric: "steps", type: HKQuantityType(.stepCount), hkUnit: .count(), unitLabel: "count"),
            .init(metric: "active_energy", type: HKQuantityType(.activeEnergyBurned), hkUnit: .kilocalorie(), unitLabel: "kcal"),
            .init(metric: "distance_walking_running", type: HKQuantityType(.distanceWalkingRunning), hkUnit: .meter(), unitLabel: "m"),
            .init(metric: "flights_climbed", type: HKQuantityType(.flightsClimbed), hkUnit: .count(), unitLabel: "count"),
        ]
    }

    private nonisolated static var vitalSpecs: [VitalSpec] {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        var list: [VitalSpec] = [
            .init(metric: "heart_rate", type: HKQuantityType(.heartRate), hkUnit: bpm, unitLabel: "count/min", scale: 1.0, includeDailyAverage: false),
            .init(metric: "resting_heart_rate", type: HKQuantityType(.restingHeartRate), hkUnit: bpm, unitLabel: "count/min", scale: 1.0, includeDailyAverage: true),
            .init(metric: "hrv_sdnn", type: HKQuantityType(.heartRateVariabilitySDNN), hkUnit: .secondUnit(with: .milli), unitLabel: "ms", scale: 1.0, includeDailyAverage: true),
            .init(metric: "oxygen_saturation", type: HKQuantityType(.oxygenSaturation), hkUnit: .percent(), unitLabel: "%", scale: 100.0, includeDailyAverage: false),
            .init(metric: "respiratory_rate", type: HKQuantityType(.respiratoryRate), hkUnit: bpm, unitLabel: "count/min", scale: 1.0, includeDailyAverage: false),
            .init(metric: "vo2_max", type: HKQuantityType(.vo2Max),
                  hkUnit: HKUnit.literUnit(with: .milli).unitDivided(by: .gramUnit(with: .kilo).unitMultiplied(by: .minute())),
                  unitLabel: "mL/kg/min", scale: 1.0, includeDailyAverage: false),
            .init(metric: "environmental_audio_exposure", type: HKQuantityType(.environmentalAudioExposure), hkUnit: .decibelAWeightedSoundPressureLevel(), unitLabel: "dBASPL", scale: 1.0, includeDailyAverage: false),
            .init(metric: "headphone_audio_exposure", type: HKQuantityType(.headphoneAudioExposure), hkUnit: .decibelAWeightedSoundPressureLevel(), unitLabel: "dBASPL", scale: 1.0, includeDailyAverage: false),
        ]
        if #available(iOS 16.0, *) {
            list.append(.init(metric: "wrist_temperature", type: HKQuantityType(.appleSleepingWristTemperature), hkUnit: .degreeCelsius(), unitLabel: "degC", scale: 1.0, includeDailyAverage: false))
        }
        return list
    }

    private var allReadTypes: Set<HKObjectType> {
        var set = Set<HKObjectType>(Self.cumulativeSpecs.map(\.type) + Self.vitalSpecs.map(\.type))
        set.insert(HKCategoryType(.sleepAnalysis)); set.insert(HKObjectType.workoutType()); set.insert(HKObjectType.activitySummaryType())
        return set
    }

    func authorize() async throws { try await store.requestAuthorization(toShare: [], read: allReadTypes) }
    func read(now: Date, start: Date, calendar: Calendar) async throws -> [HealthSnapshot.Observation] {
        try await readSnapshot(now: now, start: start, calendar: calendar).observations
    }
    func readSnapshot(now: Date, start: Date, calendar: Calendar) async throws -> PhoneHealthReadResult {
        try await Self.readSnapshotOffMain(storeBox: HealthStoreBox(store: store), now: now, start: start, calendar: calendar)
    }
    func readDayExercise(for dayKey: String, calendar: Calendar) async throws -> DayExerciseSummary? {
        guard available else { return nil }
        return try await Self.readDayExerciseOffMain(storeBox: HealthStoreBox(store: store), dayKey: dayKey, calendar: calendar)
    }

    private nonisolated static func sanitizedProvenance(name: String, bundle: String) -> (name: String, bundle: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines), b = bundle.trimmingCharacters(in: .whitespacesAndNewlines)
        return (n.isEmpty ? "Apple Health" : String(n.prefix(256)), b.isEmpty ? "com.apple.Health" : String(b.prefix(256)))
    }

    private nonisolated static func finiteNonNegative(_ value: Double, max upperBound: Double? = nil) -> Double {
        guard value.isFinite, value >= 0 else { return 0 }
        return upperBound.map { min(value, $0) } ?? value
    }

    private nonisolated static func isValidObservationValue(_ value: Double, for metric: String) -> Bool {
        guard value.isFinite else { return false }
        return metric == "wrist_temperature" ? (-25.0...45.0).contains(value) : value >= 0
    }

    private nonisolated static func shouldRethrow(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let hk = error as? HKError { return hk.code == .errorDatabaseInaccessible }
        let ns = error as NSError
        return ns.domain == HKErrorDomain && ns.code == HKError.Code.errorDatabaseInaccessible.rawValue
    }

    private nonisolated static func runHKQuery<T: Sendable>(
        storeBox: HealthStoreBox,
        fallback: T,
        _ build: (CheckedContinuation<T, Error>) -> HKQuery
    ) async throws -> T {
        do {
            return try await withCheckedThrowingContinuation { continuation in
                storeBox.store.execute(build(continuation))
            }
        } catch {
            if Self.shouldRethrow(error) { throw error }
            return fallback
        }
    }

    private nonisolated static func readDayExerciseOffMain(storeBox: HealthStoreBox, dayKey: String, calendar: Calendar) async throws -> DayExerciseSummary? {
        let parts = dayKey.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let dayStart = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return nil }
        async let summariesTask = queryActivitySummaries(storeBox: storeBox, from: dayStart, to: dayStart, calendar: calendar)
        async let workoutsTask = queryWorkouts(storeBox: storeBox, from: dayStart, to: dayEnd)
        let summaries = try await summariesTask, workouts = try await workoutsTask
        try Task.checkCancellation()

        let timedWorkouts: [DayWorkoutItem] = Array(
            workouts.filter { $0.durationSeconds >= 60 }.map { w in
                let startDate = Date(timeIntervalSince1970: w.start)
                return DayWorkoutItem(startAt: startDate, durationMinutes: min(1440, max(1, Int((w.durationSeconds / 60.0).rounded()))),
                                      activityType: w.activityType, timezoneOffsetSeconds: calendar.timeZone.secondsFromGMT(for: startDate))
            }.sorted(by: DayWorkoutItem.chronologicalOrder).prefix(20)
        )
        let ringMinutes = summaries.first(where: { $0.date == dayKey }).map { Int($0.exerciseMinutes.rounded()) } ?? 0
        let totalMinutes = min(1440, ringMinutes > 0 ? ringMinutes : timedWorkouts.reduce(0) { $0 + $1.durationMinutes })
        guard totalMinutes > 0 || !timedWorkouts.isEmpty else { return nil }
        return DayExerciseSummary(totalMinutes: totalMinutes, workoutCount: min(200, timedWorkouts.count), workouts: timedWorkouts)
    }

    private nonisolated static func readSnapshotOffMain(storeBox: HealthStoreBox, now: Date, start: Date, calendar: Calendar) async throws -> PhoneHealthReadResult {
        let dayWindows: [DayWindow] = {
            var windows: [DayWindow] = [], day = start
            while day < now, let next = calendar.date(byAdding: .day, value: 1, to: day) {
                windows.append(DayWindow(start: day, end: min(next, now))); day = next
            }
            return windows
        }()
        let cumulative = cumulativeSpecs, vitals = vitalSpecs

        async let cumulativeObs: [HealthSnapshot.Observation] = withThrowingTaskGroup(of: (Int, [HealthSnapshot.Observation]).self) { group in
            for (idx, spec) in cumulative.enumerated() {
                group.addTask(priority: .utility) {
                    try Task.checkCancellation()
                    let vals = try await queryDailyStatisticsCollection(storeBox: storeBox, type: spec.type, unit: spec.hkUnit, options: .cumulativeSum,
                                                                        dayWindows: dayWindows, from: start, to: now, calendar: calendar, average: false)
                    return (idx, vals.compactMap { e in
                        isValidObservationValue(e.value, for: spec.metric) ? HealthSnapshot.Observation(
                            metric: spec.metric, unit: spec.unitLabel, value: e.value, start: e.window.start, end: e.window.end,
                            sourceName: "Apple Health · 每日合计", sourceBundle: "com.apple.Health"
                        ) : nil
                    })
                }
            }
            var ordered = Array(repeating: [HealthSnapshot.Observation](), count: cumulative.count)
            for try await (idx, obs) in group { ordered[idx] = obs }
            return ordered.flatMap { $0 }
        }

        async let vitalObs: [HealthSnapshot.Observation] = withThrowingTaskGroup(of: (Int, [HealthSnapshot.Observation]).self) { group in
            var nextIdx = 0
            func enqueue() {
                guard nextIdx < vitals.count else { return }
                let idx = nextIdx, spec = vitals[idx]; nextIdx += 1
                group.addTask(priority: .utility) {
                    try Task.checkCancellation()
                    var items: [HealthSnapshot.Observation] = []
                    if let latest = try await queryLatestObservation(storeBox: storeBox, spec: spec, from: start, to: now) { items.append(latest) }
                    if spec.includeDailyAverage {
                        let vals = try await queryDailyStatisticsCollection(storeBox: storeBox, type: spec.type, unit: spec.hkUnit, options: .discreteAverage,
                                                                            dayWindows: dayWindows, from: start, to: now, calendar: calendar, average: true)
                        for e in vals where isValidObservationValue(e.value * spec.scale, for: spec.metric) {
                            items.append(.init(metric: spec.metric, unit: spec.unitLabel, value: e.value * spec.scale, start: e.window.start, end: e.window.end,
                                               sourceName: "Apple Health · 每日均值", sourceBundle: "com.apple.Health.daily_avg"))
                        }
                    }
                    return (idx, items)
                }
            }
            for _ in 0..<min(4, vitals.count) { enqueue() }
            var ordered = Array(repeating: [HealthSnapshot.Observation](), count: vitals.count)
            for try await (idx, obs) in group { ordered[idx] = obs; enqueue() }
            return ordered.flatMap { $0 }
        }

        async let sleep = querySleepSessions(storeBox: storeBox, from: start, to: now)
        async let workouts = queryWorkouts(storeBox: storeBox, from: start, to: now)
        async let rings = queryActivitySummaries(storeBox: storeBox, from: start, to: now, calendar: calendar)

        var seen = Set<String>()
        var observations = (try await cumulativeObs + vitalObs).filter { obs in
            seen.insert("\(obs.metric)|\(Int64((obs.start * 1000.0).rounded()))|\(obs.sourceBundle)").inserted
        }
        try Task.checkCancellation()
        if observations.count > 150 { observations = Array(observations.suffix(150)) }
        return PhoneHealthReadResult(observations: observations, sleepSessions: try await sleep, workouts: try await workouts, activitySummaries: try await rings)
    }

    private nonisolated static func queryDailyStatisticsCollection(
        storeBox: HealthStoreBox, type: HKQuantityType, unit: HKUnit, options: HKStatisticsOptions,
        dayWindows: [DayWindow], from start: Date, to end: Date, calendar: Calendar, average: Bool = false
    ) async throws -> [(window: DayWindow, value: Double)] {
        guard !dayWindows.isEmpty else { return [] }
        nonisolated(unsafe) let unsafeType = type, unsafeUnit = unit
        let anchorDate = calendar.startOfDay(for: start)
        return try await runHKQuery(storeBox: storeBox, fallback: []) { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
            let query = HKStatisticsCollectionQuery(quantityType: unsafeType, quantitySamplePredicate: predicate, options: options, anchorDate: anchorDate, intervalComponents: DateComponents(day: 1))
            query.initialResultsHandler = { executedQuery, collection, error in
                storeBox.store.stop(executedQuery)
                if let error { continuation.resume(throwing: error); return }
                guard let collection else { continuation.resume(returning: []); return }
                let results: [(window: DayWindow, value: Double)] = dayWindows.compactMap { window in
                    guard let stats = collection.statistics(for: window.start),
                          let qty = average ? stats.averageQuantity() : stats.sumQuantity() else { return nil }
                    return (window, qty.doubleValue(for: unsafeUnit))
                }
                continuation.resume(returning: results)
            }
            return query
        }
    }

    private nonisolated static func queryLatestObservation(storeBox: HealthStoreBox, spec: VitalSpec, from start: Date, to end: Date) async throws -> HealthSnapshot.Observation? {
        nonisolated(unsafe) let hkUnit = spec.hkUnit, sampleType = spec.type
        let metric = spec.metric, unitLabel = spec.unitLabel, scale = spec.scale
        return try await runHKQuery(storeBox: storeBox, fallback: nil) { continuation in
            let pred = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate, .strictEndDate])
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
            return HKSampleQuery(sampleType: sampleType, predicate: pred, limit: 1, sortDescriptors: [sort]) { _, samples, error in
                if let error { continuation.resume(throwing: error); return }
                guard let sample = samples?.first as? HKQuantitySample else { continuation.resume(returning: nil); return }
                let rawValue = sample.quantity.doubleValue(for: hkUnit) * scale
                guard Self.isValidObservationValue(rawValue, for: metric) else { continuation.resume(returning: nil); return }
                let s = max(start, min(end, sample.startDate)), e = max(s, min(end, sample.endDate))
                let prov = Self.sanitizedProvenance(name: sample.sourceRevision.source.name, bundle: sample.sourceRevision.source.bundleIdentifier)
                continuation.resume(returning: HealthSnapshot.Observation(metric: metric, unit: unitLabel, value: rawValue, start: s, end: e, sourceName: prov.name, sourceBundle: prov.bundle))
            }
        }
    }

    private nonisolated static func querySleepSessions(storeBox: HealthStoreBox, from start: Date, to end: Date) async throws -> [HealthSnapshot.SleepSession] {
        let rawSamples: [RawSleepSample] = try await runHKQuery(storeBox: storeBox, fallback: []) { continuation in
            let pred = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
            return HKSampleQuery(sampleType: HKCategoryType(.sleepAnalysis), predicate: pred, limit: 2000, sortDescriptors: [sort]) { _, samples, error in
                if let error { continuation.resume(throwing: error); return }
                let mapped: [RawSleepSample] = ((samples as? [HKCategorySample]) ?? []).compactMap { sample in
                    guard let value = HKCategoryValueSleepAnalysis(rawValue: sample.value) else { return nil }
                    let stage: RawSleepSample.Stage = switch value {
                    case .inBed: .inBed; case .awake: .awake; case .asleepDeep: .deep
                    case .asleepCore: .core; case .asleepREM: .rem; default: .asleepUnspecified
                    }
                    return RawSleepSample(stage: stage, start: sample.startDate.timeIntervalSince1970, end: sample.endDate.timeIntervalSince1970,
                                          sourceName: sample.sourceRevision.source.name, sourceBundle: sample.sourceRevision.source.bundleIdentifier)
                }
                continuation.resume(returning: mapped)
            }
        }
        return Self.groupSleepSessions(rawSamples, windowStart: start.timeIntervalSince1970, windowEnd: end.timeIntervalSince1970)
    }

    private nonisolated static func groupSleepSessions(_ samples: [RawSleepSample], windowStart: Double, windowEnd: Double) -> [HealthSnapshot.SleepSession] {
        let clamped = samples.compactMap { s -> RawSleepSample? in
            let a = max(windowStart, s.start), b = min(windowEnd, s.end)
            return (a.isFinite && b.isFinite && b > a) ? RawSleepSample(stage: s.stage, start: a, end: b, sourceName: s.sourceName, sourceBundle: s.sourceBundle) : nil
        }.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        guard !clamped.isEmpty else { return [] }

        var clusters: [[RawSleepSample]] = [], cur: [RawSleepSample] = [], maxEnd = -Double.infinity
        for sample in clamped {
            if cur.isEmpty || sample.start - maxEnd <= 45 * 60 { cur.append(sample); maxEnd = max(maxEnd, sample.end) }
            else { clusters.append(cur); cur = [sample]; maxEnd = sample.end }
        }
        if !cur.isEmpty { clusters.append(cur) }

        var sessions: [HealthSnapshot.SleepSession] = []
        let maxSleep: Double = 3 * 86400
        for cluster in clusters {
            guard let sStart = cluster.map(\.start).min(), let sEnd = cluster.map(\.end).max(), sEnd > sStart else { continue }
            var byStage: [RawSleepSample.Stage: [(Double, Double)]] = [:]
            var weights: [String: (name: String, bundle: String, seconds: Double)] = [:]
            for item in cluster {
                byStage[item.stage, default: []].append((item.start, item.end))
                let w = (item.stage == .inBed || item.stage == .awake) ? (item.end - item.start) * 0.1 : (item.end - item.start)
                let key = "\(item.sourceBundle)|\(item.sourceName)"
                var e = weights[key] ?? (item.sourceName, item.sourceBundle, 0); e.seconds += w; weights[key] = e
            }
            let deep = byStage[.deep] ?? [], core = byStage[.core] ?? [], rem = byStage[.rem] ?? []
            let unspec = byStage[.asleepUnspecified] ?? [], awake = byStage[.awake] ?? [], inBed = byStage[.inBed] ?? []
            let allAsleep = deep + core + rem + unspec
            let asleepSec = Self.finiteNonNegative(mergedDuration(allAsleep), max: maxSleep)
            let inBedSec = Self.finiteNonNegative(mergedDuration(inBed + allAsleep + awake), max: maxSleep)
            guard asleepSec > 0 || inBedSec > 0 else { continue }
            let dom = weights.values.max(by: { $0.seconds < $1.seconds }) ?? (cluster[0].sourceName, cluster[0].sourceBundle, 0)
            let prov = Self.sanitizedProvenance(name: dom.name, bundle: dom.bundle)
            let sid = "sleep-\(Int(sStart))-\(Int(sEnd))"
            if sessions.contains(where: { $0.id == sid }) { continue }
            sessions.append(.init(
                id: sid, start: sStart, end: sEnd, asleepSeconds: asleepSec, inBedSeconds: inBedSec,
                deepSeconds: Self.finiteNonNegative(mergedDuration(deep), max: maxSleep),
                coreSeconds: Self.finiteNonNegative(mergedDuration(core), max: maxSleep),
                remSeconds: Self.finiteNonNegative(mergedDuration(rem), max: maxSleep),
                awakeSeconds: Self.finiteNonNegative(mergedDuration(awake), max: maxSleep),
                sourceName: prov.name, sourceBundle: prov.bundle
            ))
        }
        return sessions.count > 21 ? Array(sessions.suffix(21)) : sessions
    }

    private nonisolated static func mergedDuration(_ intervals: [(Double, Double)]) -> Double {
        let valid = intervals.filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
        guard let first = valid.first else { return 0 }
        var total = 0.0, s = first.0, e = first.1
        for iv in valid.dropFirst() {
            if iv.0 <= e { e = max(e, iv.1) } else { total += e - s; s = iv.0; e = iv.1 }
        }
        return total + (e - s)
    }

    private nonisolated static func queryWorkouts(storeBox: HealthStoreBox, from start: Date, to end: Date) async throws -> [HealthSnapshot.WorkoutSummary] {
        try await runHKQuery(storeBox: storeBox, fallback: []) { continuation in
            let pred = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
            return HKSampleQuery(sampleType: .workoutType(), predicate: pred, limit: 40, sortDescriptors: [sort]) { _, samples, error in
                if let error { continuation.resume(throwing: error); return }
                let energyType = HKQuantityType(.activeEnergyBurned)
                let winStart = start.timeIntervalSince1970, winEnd = end.timeIntervalSince1970
                let summaries: [HealthSnapshot.WorkoutSummary] = ((samples as? [HKWorkout]) ?? []).compactMap { w in
                    let rawStart = w.startDate.timeIntervalSince1970, rawEnd = w.endDate.timeIntervalSince1970
                    guard rawStart.isFinite, rawEnd.isFinite, rawStart > 0 else { return nil }
                    let wStart = min(rawStart, winEnd), wEnd = max(wStart, min(winEnd + 30, rawEnd))
                    guard wEnd >= winStart else { return nil }
                    let energy = w.statistics(for: energyType)?.sumQuantity()?.doubleValue(for: .kilocalorie())
                    let dist = w.totalDistance?.doubleValue(for: .meter())
                    let prov = Self.sanitizedProvenance(name: w.sourceRevision.source.name, bundle: w.sourceRevision.source.bundleIdentifier)
                    return HealthSnapshot.WorkoutSummary(
                        id: w.uuid.uuidString.lowercased(), activityType: Self.workoutActivityIdentifier(w.workoutActivityType),
                        start: wStart, end: wEnd, durationSeconds: Self.finiteNonNegative(w.duration, max: 3 * 86400),
                        activeEnergyKcal: (energy?.isFinite == true && energy! >= 0) ? energy : nil,
                        distanceMeters: (dist?.isFinite == true && dist! > 0) ? dist : nil,
                        sourceName: prov.name, sourceBundle: prov.bundle
                    )
                }
                continuation.resume(returning: summaries.sorted { $0.start < $1.start })
            }
        }
    }

    private nonisolated static func queryActivitySummaries(storeBox: HealthStoreBox, from start: Date, to end: Date, calendar: Calendar) async throws -> [HealthSnapshot.ActivityRingSummary] {
        var greg = Calendar(identifier: .gregorian); greg.timeZone = calendar.timeZone
        var sComps = greg.dateComponents([.era, .year, .month, .day], from: start); sComps.calendar = greg
        var eComps = greg.dateComponents([.era, .year, .month, .day], from: end); eComps.calendar = greg
        let pred = HKQuery.predicate(forActivitySummariesBetweenStart: sComps, end: eComps), queryCal = greg
        return try await runHKQuery(storeBox: storeBox, fallback: []) { continuation in
            HKActivitySummaryQuery(predicate: pred) { _, summaries, error in
                if let error { continuation.resume(throwing: error); return }
                var byDate: [String: HealthSnapshot.ActivityRingSummary] = [:]
                for s in summaries ?? [] {
                    let c = s.dateComponents(for: queryCal)
                    guard let y = c.year, let m = c.month, let d = c.day else { continue }
                    let key = String(format: "%04d-%02d-%02d", y, m, d)
                    byDate[key] = HealthSnapshot.ActivityRingSummary(
                        date: key,
                        activeEnergyKcal: Self.finiteNonNegative(s.activeEnergyBurned.doubleValue(for: .kilocalorie())),
                        activeEnergyGoalKcal: Self.finiteNonNegative(s.activeEnergyBurnedGoal.doubleValue(for: .kilocalorie())),
                        exerciseMinutes: Self.finiteNonNegative(s.appleExerciseTime.doubleValue(for: .minute())),
                        exerciseGoalMinutes: Self.finiteNonNegative(s.exerciseTimeGoal?.doubleValue(for: .minute()) ?? 0),
                        standHours: Self.finiteNonNegative(s.appleStandHours.doubleValue(for: .count())),
                        standGoalHours: Self.finiteNonNegative(s.standHoursGoal?.doubleValue(for: .count()) ?? 0)
                    )
                }
                continuation.resume(returning: Array(byDate.values.sorted { $0.date < $1.date }.suffix(7)))
            }
        }
    }

    private nonisolated static func workoutActivityIdentifier(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .climbing: "climbing"; case .running: "running"; case .walking: "walking"; case .cycling: "cycling"
        case .traditionalStrengthTraining: "traditional_strength_training"
        case .functionalStrengthTraining: "functional_strength_training"; case .coreTraining: "core_training"
        case .yoga: "yoga"; case .pilates: "pilates"; case .swimming: "swimming"; case .hiking: "hiking"
        case .highIntensityIntervalTraining: "high_intensity_interval_training"; case .elliptical: "elliptical"
        case .rowing: "rowing"; case .stairClimbing: "stair_climbing"; case .stairs: "stairs"
        case .stepTraining: "step_training"; case .jumpRope: "jump_rope"
        case .cardioDance, .socialDance: "dance"; case .cooldown: "cooldown"; case .flexibility: "flexibility"
        case .mindAndBody: "mind_and_body"; case .tennis: "tennis"; case .tableTennis: "table_tennis"
        case .badminton: "badminton"; case .pickleball: "pickleball"; case .squash: "squash"
        case .basketball: "basketball"; case .soccer: "soccer"; case .volleyball: "volleyball"
        case .baseball: "baseball"; case .golf: "golf"; case .snowboarding: "snowboarding"
        case .downhillSkiing, .crossCountrySkiing: "skiing"; case .skatingSports: "skating"
        case .surfingSports: "surfing"; case .paddleSports: "paddle_sports"; case .martialArts: "martial_arts"
        case .boxing, .kickboxing: "boxing"; case .mixedCardio: "mixed_cardio"; case .crossTraining: "cross_training"
        default: "other"
        }
    }
}

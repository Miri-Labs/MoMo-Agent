import Foundation

/// Per-day ambient timeline context (weather, sunrise/sunset, and daily exercise).
/// Collected on iPhone, cached locally by calendar day, and synced read-only to Mac.
public struct TimelineDayContext: Codable, Equatable, Sendable {
    public let dayKey: String
    public let weather: DayWeatherSummary?
    public let sun: DaySunSummary?
    public let exercise: DayExerciseSummary?
    public let updatedAt: Date
    public let isFinalized: Bool

    public init(
        dayKey: String,
        weather: DayWeatherSummary? = nil,
        sun: DaySunSummary? = nil,
        exercise: DayExerciseSummary? = nil,
        updatedAt: Date = Date(),
        isFinalized: Bool = false
    ) {
        self.dayKey = dayKey
        self.weather = weather
        self.sun = sun
        self.exercise = exercise
        self.updatedAt = updatedAt
        self.isFinalized = isFinalized
    }

    public var isEmpty: Bool {
        weather == nil
            && sun?.sunset == nil
            && sun?.sunrise == nil
            && (exercise?.totalMinutes ?? 0) <= 0
            && (exercise?.workouts.isEmpty ?? true)
    }
}

public struct DayWeatherSummary: Codable, Equatable, Sendable {
    public enum AccentTone: Equatable, Sendable {
        case sky
        case amber
        case neutral
    }

    public let symbolName: String
    public let conditionCode: String
    public let highCelsius: Int
    public let lowCelsius: Int

    public init(
        symbolName: String,
        conditionCode: String,
        highCelsius: Int,
        lowCelsius: Int
    ) {
        self.symbolName = symbolName
        self.conditionCode = conditionCode
        self.highCelsius = highCelsius
        self.lowCelsius = lowCelsius
    }

    /// Short, calm condition label matching the timeline masthead aesthetic.
    public var shortConditionLabel: String {
        switch conditionCode.lowercased() {
        case "clear", "mostlyclear", "hot":
            return String(localized: "晴")
        case "partlycloudy", "mostlycloudy":
            return String(localized: "多云")
        case "cloudy":
            return String(localized: "阴")
        case "drizzle", "sunshowers":
            return String(localized: "小雨")
        case "rain", "freezingdrizzle", "freezingrain":
            return String(localized: "雨")
        case "heavyrain":
            return String(localized: "大雨")
        case "thunderstorms", "isolatedthunderstorms", "scatteredthunderstorms", "strongstorms", "tropicalstorm", "hurricane":
            return String(localized: "雷雨")
        case "flurries", "snow", "sunflurries":
            return String(localized: "雪")
        case "heavysnow", "blizzard", "blowingsnow":
            return String(localized: "大雪")
        case "sleet", "wintrymix", "hail":
            return String(localized: "雨夹雪")
        case "foggy":
            return String(localized: "雾")
        case "haze", "smoky", "blowingdust":
            return String(localized: "霾")
        case "breezy", "windy":
            return String(localized: "风")
        case "frigid":
            return String(localized: "寒")
        default:
            return String(localized: "多云")
        }
    }

    public var accentTone: AccentTone {
        switch conditionCode.lowercased() {
        case "clear", "mostlyclear", "hot":
            return .amber
        case "drizzle", "rain", "heavyrain", "freezingdrizzle", "freezingrain", "sunshowers",
             "thunderstorms", "isolatedthunderstorms", "scatteredthunderstorms", "strongstorms",
             "flurries", "snow", "heavysnow", "blizzard", "blowingsnow", "sunflurries",
             "sleet", "wintrymix", "hail", "frigid":
            return .sky
        default:
            return .neutral
        }
    }
}

public struct DaySunSummary: Codable, Equatable, Sendable {
    public enum EventKind: String, Equatable, Sendable {
        case sunrise
        case sunset

        public var symbolName: String {
            switch self {
            case .sunrise: return "sunrise.fill"
            case .sunset: return "sunset.fill"
            }
        }

        public var displayTitle: String {
            switch self {
            case .sunrise: return String(localized: "日出")
            case .sunset: return String(localized: "日落")
            }
        }

        public var accessibilityID: String {
            "timeline.ambient.\(rawValue)"
        }
    }

    public struct Event: Equatable, Sendable {
        public let kind: EventKind
        public let timestamp: Date
    }

    public let sunrise: Date?
    public let sunset: Date?
    public let timezoneOffsetSeconds: Int?
    public let source: String

    public init(
        sunrise: Date? = nil,
        sunset: Date? = nil,
        timezoneOffsetSeconds: Int? = nil,
        source: String
    ) {
        self.sunrise = sunrise
        self.sunset = sunset
        self.timezoneOffsetSeconds = timezoneOffsetSeconds
        self.source = source
    }

    /// Chronological solar events (sunrise, sunset) that have already occurred by `now`.
    public func occurredEvents(by now: Date) -> [Event] {
        var events: [Event] = []
        if let sunrise, sunrise <= now {
            events.append(Event(kind: .sunrise, timestamp: sunrise))
        }
        if let sunset, sunset <= now {
            events.append(Event(kind: .sunset, timestamp: sunset))
        }
        return events.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            return $0.kind == .sunrise && $1.kind == .sunset
        }
    }

    /// Chronological solar timestamps on this day, used to schedule lightweight UI transition wakeups.
    public var orderedTimestamps: [Date] {
        [sunrise, sunset].compactMap { $0 }.sorted()
    }
}

public struct DayWorkoutItem: Codable, Equatable, Sendable {
    public let startAt: Date
    public let durationMinutes: Int
    public let activityType: String
    public let timezoneOffsetSeconds: Int?

    public init(
        startAt: Date,
        durationMinutes: Int,
        activityType: String,
        timezoneOffsetSeconds: Int? = nil
    ) {
        self.startAt = startAt
        self.durationMinutes = durationMinutes
        self.activityType = activityType
        self.timezoneOffsetSeconds = timezoneOffsetSeconds
    }

    public var symbolName: String {
        switch activityType.lowercased() {
        case "climbing": return "figure.climbing"
        case "running": return "figure.run"
        case "walking": return "figure.walk"
        case "cycling": return "figure.outdoor.cycle"
        case "traditional_strength_training": return "figure.strengthtraining.traditional"
        case "functional_strength_training": return "figure.strengthtraining.functional"
        case "core_training": return "figure.core.training"
        case "yoga": return "figure.yoga"
        case "pilates": return "figure.pilates"
        case "swimming": return "figure.pool.swim"
        case "hiking": return "figure.hiking"
        case "high_intensity_interval_training": return "figure.highintensity.intervaltraining"
        case "elliptical": return "figure.elliptical"
        case "rowing": return "figure.rower"
        case "stair_climbing", "stairs": return "figure.stairs"
        case "step_training": return "figure.step.training"
        case "jump_rope": return "figure.jumprope"
        case "dance": return "figure.dance"
        case "cooldown": return "figure.cooldown"
        case "flexibility": return "figure.flexibility"
        case "mind_and_body": return "figure.mind.and.body"
        case "tennis": return "figure.tennis"
        case "table_tennis": return "figure.table.tennis"
        case "badminton": return "figure.badminton"
        case "pickleball": return "figure.pickleball"
        case "squash": return "figure.squash"
        case "basketball": return "figure.basketball"
        case "soccer": return "figure.soccer"
        case "volleyball": return "figure.volleyball"
        case "baseball": return "figure.baseball"
        case "golf": return "figure.golf"
        case "snowboarding": return "figure.snowboarding"
        case "skiing": return "figure.skiing.downhill"
        case "skating": return "figure.skating"
        case "surfing", "paddle_sports": return "figure.surfing"
        case "martial_arts": return "figure.martial.arts"
        case "boxing": return "figure.boxing"
        case "mixed_cardio": return "figure.mixed.cardio"
        case "cross_training": return "figure.cross.training"
        default: return "figure.run"
        }
    }

    public var displayTitle: String {
        switch activityType.lowercased() {
        case "climbing": return String(localized: "攀岩")
        case "running": return String(localized: "跑步")
        case "walking": return String(localized: "步行")
        case "cycling": return String(localized: "骑行")
        case "traditional_strength_training", "functional_strength_training": return String(localized: "力量训练")
        case "core_training": return String(localized: "核心训练")
        case "yoga": return String(localized: "瑜伽")
        case "pilates": return String(localized: "普拉提")
        case "swimming": return String(localized: "游泳")
        case "hiking": return String(localized: "徒步")
        case "high_intensity_interval_training": return String(localized: "间歇训练")
        case "elliptical": return String(localized: "椭圆机")
        case "rowing": return String(localized: "划船")
        case "stair_climbing", "stairs": return String(localized: "爬楼")
        case "step_training": return String(localized: "踏步训练")
        case "jump_rope": return String(localized: "跳绳")
        case "dance": return String(localized: "舞蹈")
        case "cooldown", "flexibility": return String(localized: "拉伸放松")
        case "mind_and_body": return String(localized: "身心训练")
        case "tennis": return String(localized: "网球")
        case "table_tennis": return String(localized: "乒乓球")
        case "badminton": return String(localized: "羽毛球")
        case "pickleball": return String(localized: "匹克球")
        case "squash": return String(localized: "壁球")
        case "basketball": return String(localized: "篮球")
        case "soccer": return String(localized: "足球")
        case "volleyball": return String(localized: "排球")
        case "baseball": return String(localized: "棒球")
        case "golf": return String(localized: "高尔夫")
        case "snowboarding": return String(localized: "单板滑雪")
        case "skiing": return String(localized: "滑雪")
        case "skating": return String(localized: "滑冰")
        case "surfing": return String(localized: "冲浪")
        case "paddle_sports": return String(localized: "桨板")
        case "martial_arts": return String(localized: "武术")
        case "boxing": return String(localized: "拳击")
        case "mixed_cardio": return String(localized: "综合有氧")
        case "cross_training": return String(localized: "交叉训练")
        default: return String(localized: "锻炼")
        }
    }
    public static func chronologicalOrder(_ lhs: DayWorkoutItem, _ rhs: DayWorkoutItem) -> Bool {
        if lhs.startAt != rhs.startAt { return lhs.startAt < rhs.startAt }
        if lhs.activityType != rhs.activityType { return lhs.activityType < rhs.activityType }
        return lhs.durationMinutes < rhs.durationMinutes
    }
}

public struct DayExerciseSummary: Codable, Equatable, Sendable {
    public let totalMinutes: Int
    public let workoutCount: Int
    public let workouts: [DayWorkoutItem]

    private enum CodingKeys: String, CodingKey {
        case totalMinutes
        case workoutCount
        case workouts
    }

    public init(totalMinutes: Int, workoutCount: Int = 0, workouts: [DayWorkoutItem] = []) {
        self.totalMinutes = totalMinutes
        self.workoutCount = workoutCount
        self.workouts = workouts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let totalMinutes = try container.decode(Int.self, forKey: .totalMinutes)
        let workouts = try container.decodeIfPresent([DayWorkoutItem].self, forKey: .workouts) ?? []
        let workoutCount = try container.decodeIfPresent(Int.self, forKey: .workoutCount) ?? workouts.count
        self.init(totalMinutes: totalMinutes, workoutCount: workoutCount, workouts: workouts)
    }
}

public struct TimelineDayContextSyncPayload: Codable, Equatable, Sendable {
    public let deviceId: String
    public let items: [TimelineDayContext]

    public init(deviceID: UUID, items: [TimelineDayContext]) {
        self.deviceId = deviceID.uuidString.lowercased()
        self.items = items
    }
}

public struct TimelineDayContextSyncReceipt: Codable, Equatable, Sendable {
    public let stored: Int

    public init(stored: Int) {
        self.stored = stored
    }
}

public struct TimelineDayContextListResponse: Codable, Equatable, Sendable {
    public let items: [TimelineDayContext]

    public init(items: [TimelineDayContext]) {
        self.items = items
    }
}

extension AgentClient {
    private static func makeDayContextEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDayContextDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    public func syncTimelineDayContexts(_ items: [TimelineDayContext], deviceID: UUID) async throws -> TimelineDayContextSyncReceipt {
        let payload = TimelineDayContextSyncPayload(deviceID: deviceID, items: items)
        let body = try Self.makeDayContextEncoder().encode(payload)
        let data = try await request(
            path: ["v1", "timeline-day-context"],
            method: "POST",
            body: body,
            operationID: UUID(),
            timeout: 20
        )
        return try Self.makeDayContextDecoder().decode(TimelineDayContextSyncReceipt.self, from: data)
    }

    public func timelineDayContexts(limit: Int = 90) async throws -> [TimelineDayContext] {
        let bounded = max(1, min(400, limit))
        let data = try await request(
            path: ["v1", "timeline-day-context"],
            method: "GET",
            query: [URLQueryItem(name: "limit", value: String(bounded))],
            timeout: 15
        )
        return try Self.makeDayContextDecoder().decode(TimelineDayContextListResponse.self, from: data).items
    }
}

import Foundation

public struct TimelineDayContext: Codable, Equatable, Sendable {
    public let dayKey: String, weather: DayWeatherSummary?, sun: DaySunSummary?, exercise: DayExerciseSummary?
    public let updatedAt: Date, isFinalized: Bool

    public init(dayKey: String, weather: DayWeatherSummary? = nil, sun: DaySunSummary? = nil,
                exercise: DayExerciseSummary? = nil, updatedAt: Date = Date(), isFinalized: Bool = false) {
        self.dayKey = dayKey; self.weather = weather; self.sun = sun; self.exercise = exercise
        self.updatedAt = updatedAt; self.isFinalized = isFinalized
    }

    public var isEmpty: Bool {
        weather == nil && sun?.sunset == nil && sun?.sunrise == nil
            && (exercise?.totalMinutes ?? 0) <= 0 && (exercise?.workouts.isEmpty ?? true)
    }
}

public struct DayWeatherSummary: Codable, Equatable, Sendable {
    public enum AccentTone: Equatable, Sendable { case sky, amber, neutral }
    public let symbolName, conditionCode: String, highCelsius, lowCelsius: Int

    public init(symbolName: String, conditionCode: String, highCelsius: Int, lowCelsius: Int) {
        self.symbolName = symbolName; self.conditionCode = conditionCode; self.highCelsius = highCelsius; self.lowCelsius = lowCelsius
    }

    public var shortConditionLabel: String {
        switch conditionCode.lowercased() {
        case "clear", "mostlyclear", "hot": String(localized: "晴")
        case "partlycloudy", "mostlycloudy": String(localized: "多云")
        case "cloudy": String(localized: "阴")
        case "drizzle", "sunshowers": String(localized: "小雨")
        case "rain", "freezingdrizzle", "freezingrain": String(localized: "雨")
        case "heavyrain": String(localized: "大雨")
        case "thunderstorms", "isolatedthunderstorms", "scatteredthunderstorms", "strongstorms", "tropicalstorm", "hurricane": String(localized: "雷雨")
        case "flurries", "snow", "sunflurries": String(localized: "雪")
        case "heavysnow", "blizzard", "blowingsnow": String(localized: "大雪")
        case "sleet", "wintrymix", "hail": String(localized: "雨夹雪")
        case "foggy": String(localized: "雾")
        case "haze", "smoky", "blowingdust": String(localized: "霾")
        case "breezy", "windy": String(localized: "风")
        case "frigid": String(localized: "寒")
        default: String(localized: "多云")
        }
    }

    public var accentTone: AccentTone {
        switch conditionCode.lowercased() {
        case "clear", "mostlyclear", "hot": .amber
        case "drizzle", "rain", "heavyrain", "freezingdrizzle", "freezingrain", "sunshowers",
             "thunderstorms", "isolatedthunderstorms", "scatteredthunderstorms", "strongstorms",
             "flurries", "snow", "heavysnow", "blizzard", "blowingsnow", "sunflurries", "sleet", "wintrymix", "hail", "frigid": .sky
        default: .neutral
        }
    }
}

public struct DaySunSummary: Codable, Equatable, Sendable {
    public enum EventKind: String, Equatable, Sendable {
        case sunrise, sunset
        public var symbolName: String { self == .sunrise ? "sunrise.fill" : "sunset.fill" }
        public var displayTitle: String { self == .sunrise ? String(localized: "日出") : String(localized: "日落") }
        public var accessibilityID: String { "timeline.ambient.\(rawValue)" }
    }
    public struct Event: Equatable, Sendable { public let kind: EventKind, timestamp: Date }
    public let sunrise, sunset: Date?, timezoneOffsetSeconds: Int?, source: String

    public init(sunrise: Date? = nil, sunset: Date? = nil, timezoneOffsetSeconds: Int? = nil, source: String) {
        self.sunrise = sunrise; self.sunset = sunset; self.timezoneOffsetSeconds = timezoneOffsetSeconds; self.source = source
    }

    public func occurredEvents(by now: Date) -> [Event] {
        [(EventKind.sunrise, sunrise), (.sunset, sunset)]
            .compactMap { k, t in t.flatMap { $0 <= now ? Event(kind: k, timestamp: $0) : nil } }
            .sorted { $0.timestamp != $1.timestamp ? $0.timestamp < $1.timestamp : ($0.kind == .sunrise && $1.kind == .sunset) }
    }

    public var orderedTimestamps: [Date] { [sunrise, sunset].compactMap { $0 }.sorted() }
}

public struct DayWorkoutItem: Codable, Equatable, Sendable {
    public let startAt: Date, durationMinutes: Int, activityType: String, timezoneOffsetSeconds: Int?

    public init(startAt: Date, durationMinutes: Int, activityType: String, timezoneOffsetSeconds: Int? = nil) {
        self.startAt = startAt; self.durationMinutes = durationMinutes; self.activityType = activityType; self.timezoneOffsetSeconds = timezoneOffsetSeconds
    }

    private static let symbols: [String: String] = [
        "climbing": "figure.climbing", "running": "figure.run", "walking": "figure.walk", "cycling": "figure.outdoor.cycle",
        "traditional_strength_training": "figure.strengthtraining.traditional", "functional_strength_training": "figure.strengthtraining.functional",
        "core_training": "figure.core.training", "yoga": "figure.yoga", "pilates": "figure.pilates", "swimming": "figure.pool.swim",
        "hiking": "figure.hiking", "high_intensity_interval_training": "figure.highintensity.intervaltraining", "elliptical": "figure.elliptical",
        "rowing": "figure.rower", "stair_climbing": "figure.stairs", "stairs": "figure.stairs", "step_training": "figure.step.training",
        "jump_rope": "figure.jumprope", "dance": "figure.dance", "cooldown": "figure.cooldown", "flexibility": "figure.flexibility",
        "mind_and_body": "figure.mind.and.body", "tennis": "figure.tennis", "table_tennis": "figure.table.tennis",
        "badminton": "figure.badminton", "pickleball": "figure.pickleball", "squash": "figure.squash", "basketball": "figure.basketball",
        "soccer": "figure.soccer", "volleyball": "figure.volleyball", "baseball": "figure.baseball", "golf": "figure.golf",
        "snowboarding": "figure.snowboarding", "skiing": "figure.skiing.downhill", "skating": "figure.skating", "surfing": "figure.surfing",
        "paddle_sports": "figure.surfing", "martial_arts": "figure.martial.arts", "boxing": "figure.boxing",
        "mixed_cardio": "figure.mixed.cardio", "cross_training": "figure.cross.training",
    ]

    public var symbolName: String { Self.symbols[activityType.lowercased()] ?? "figure.run" }

    public var displayTitle: String {
        switch activityType.lowercased() {
        case "climbing": String(localized: "攀岩")
        case "running": String(localized: "跑步")
        case "walking": String(localized: "步行")
        case "cycling": String(localized: "骑行")
        case "traditional_strength_training", "functional_strength_training": String(localized: "力量训练")
        case "core_training": String(localized: "核心训练")
        case "yoga": String(localized: "瑜伽")
        case "pilates": String(localized: "普拉提")
        case "swimming": String(localized: "游泳")
        case "hiking": String(localized: "徒步")
        case "high_intensity_interval_training": String(localized: "间歇训练")
        case "elliptical": String(localized: "椭圆机")
        case "rowing": String(localized: "划船")
        case "stair_climbing", "stairs": String(localized: "爬楼")
        case "step_training": String(localized: "踏步训练")
        case "jump_rope": String(localized: "跳绳")
        case "dance": String(localized: "舞蹈")
        case "cooldown", "flexibility": String(localized: "拉伸放松")
        case "mind_and_body": String(localized: "身心训练")
        case "tennis": String(localized: "网球")
        case "table_tennis": String(localized: "乒乓球")
        case "badminton": String(localized: "羽毛球")
        case "pickleball": String(localized: "匹克球")
        case "squash": String(localized: "壁球")
        case "basketball": String(localized: "篮球")
        case "soccer": String(localized: "足球")
        case "volleyball": String(localized: "排球")
        case "baseball": String(localized: "棒球")
        case "golf": String(localized: "高尔夫")
        case "snowboarding": String(localized: "单板滑雪")
        case "skiing": String(localized: "滑雪")
        case "skating": String(localized: "滑冰")
        case "surfing": String(localized: "冲浪")
        case "paddle_sports": String(localized: "桨板")
        case "martial_arts": String(localized: "武术")
        case "boxing": String(localized: "拳击")
        case "mixed_cardio": String(localized: "综合有氧")
        case "cross_training": String(localized: "交叉训练")
        default: String(localized: "锻炼")
        }
    }

    public static func chronologicalOrder(_ lhs: DayWorkoutItem, _ rhs: DayWorkoutItem) -> Bool {
        if lhs.startAt != rhs.startAt { return lhs.startAt < rhs.startAt }
        if lhs.activityType != rhs.activityType { return lhs.activityType < rhs.activityType }
        return lhs.durationMinutes < rhs.durationMinutes
    }
}

public struct DayExerciseSummary: Codable, Equatable, Sendable {
    public let totalMinutes, workoutCount: Int, workouts: [DayWorkoutItem]
    private enum CodingKeys: String, CodingKey { case totalMinutes, workoutCount, workouts }

    public init(totalMinutes: Int, workoutCount: Int = 0, workouts: [DayWorkoutItem] = []) {
        self.totalMinutes = totalMinutes; self.workoutCount = workoutCount; self.workouts = workouts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mins = try c.decode(Int.self, forKey: .totalMinutes)
        let list = try c.decodeIfPresent([DayWorkoutItem].self, forKey: .workouts) ?? []
        self.init(totalMinutes: mins, workoutCount: try c.decodeIfPresent(Int.self, forKey: .workoutCount) ?? list.count, workouts: list)
    }
}

public struct TimelineDayContextSyncPayload: Codable, Equatable, Sendable {
    public let deviceId: String, items: [TimelineDayContext]
    public init(deviceID: UUID, items: [TimelineDayContext]) { self.deviceId = deviceID.uuidString.lowercased(); self.items = items }
}
public struct TimelineDayContextSyncReceipt: Codable, Equatable, Sendable {
    public let stored: Int
    public init(stored: Int) { self.stored = stored }
}
public struct TimelineDayContextListResponse: Codable, Equatable, Sendable {
    public let items: [TimelineDayContext]
    public init(items: [TimelineDayContext]) { self.items = items }
}

extension AgentClient {
    private static func dayContextEncoder() -> JSONEncoder { let e = snakeEncoder(); e.dateEncodingStrategy = .secondsSince1970; return e }
    private static func dayContextDecoder() -> JSONDecoder { let d = snakeDecoder(); d.dateDecodingStrategy = .secondsSince1970; return d }

    public func syncTimelineDayContexts(_ items: [TimelineDayContext], deviceID: UUID) async throws -> TimelineDayContextSyncReceipt {
        let body = try Self.dayContextEncoder().encode(TimelineDayContextSyncPayload(deviceID: deviceID, items: items))
        return try Self.dayContextDecoder().decode(TimelineDayContextSyncReceipt.self,
                                                   from: await request(path: ["v1", "timeline-day-context"], method: "POST", body: body, operationID: UUID(), timeout: 20))
    }

    public func timelineDayContexts(limit: Int = 90) async throws -> [TimelineDayContext] {
        let data = try await request(path: ["v1", "timeline-day-context"], query: [.init(name: "limit", value: String(max(1, min(400, limit))))], timeout: 15)
        return try Self.dayContextDecoder().decode(TimelineDayContextListResponse.self, from: data).items
    }
}

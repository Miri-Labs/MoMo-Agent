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
        weather == nil && sun?.sunset == nil && sun?.sunrise == nil && (exercise?.totalMinutes ?? 0) <= 0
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
}

public struct DayExerciseSummary: Codable, Equatable, Sendable {
    public let totalMinutes: Int
    public let workoutCount: Int

    public init(totalMinutes: Int, workoutCount: Int = 0) {
        self.totalMinutes = totalMinutes
        self.workoutCount = workoutCount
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

import Foundation

public struct LifeIllustrationSettings: Codable, Equatable, Sendable {
    public static let allowedIntervals = [2, 3, 4, 6]
    public var enabled = false, intervalHours = 3, dayStartHour = 8, provider: String?
    public var supported = false, serviceStatus = "unknown", updatedAt: Double = 0
    public var pendingCount = 0, needsReviewCount = 0, retryableCount = 0
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case enabled, intervalHours, dayStartHour, provider, supported, serviceStatus, updatedAt, pendingCount, needsReviewCount, retryableCount
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        intervalHours = try c.decodeIfPresent(Int.self, forKey: .intervalHours) ?? 3
        dayStartHour = try c.decodeIfPresent(Int.self, forKey: .dayStartHour) ?? 8
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? false
        serviceStatus = try c.decodeIfPresent(String.self, forKey: .serviceStatus) ?? "unknown"
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        pendingCount = try c.decodeIfPresent(Int.self, forKey: .pendingCount) ?? 0
        needsReviewCount = try c.decodeIfPresent(Int.self, forKey: .needsReviewCount) ?? 0
        retryableCount = try c.decodeIfPresent(Int.self, forKey: .retryableCount) ?? needsReviewCount
    }
    public var canDisplayIllustrations: Bool { supported && serviceStatus == "ready" }
}

public struct LifeIllustrationRoutePoint: Codable, Equatable, Sendable {
    public let latitude, longitude, timestamp: Double, endTimestamp: Double?, kind: String, title: String?
    public init(latitude: Double, longitude: Double, timestamp: Double, endTimestamp: Double? = nil, kind: String, title: String? = nil) {
        self.latitude = latitude; self.longitude = longitude; self.timestamp = timestamp
        self.endTimestamp = endTimestamp; self.kind = kind; self.title = title
    }
    var isValid: Bool {
        Self.validCoordinate(latitude, longitude) && timestamp.isFinite
            && (endTimestamp.map { $0.isFinite && $0 >= timestamp } ?? true) && ["visit", "waypoint"].contains(kind)
    }
    static func validCoordinate(_ lat: Double, _ lon: Double) -> Bool {
        lat.isFinite && lon.isFinite && (-90...90).contains(lat) && (-180...180).contains(lon)
    }
}

public struct LifeIllustrationSourceAnchor: Codable, Equatable, Sendable {
    public let day: String, recordedAt: Double, timezoneOffset: Int, sourceId, spanId: String?, dateEvidence: String
}

public struct LifeIllustration: Codable, Equatable, Identifiable, Sendable {
    public let id: String, windowStart, windowEnd: Double, logicalDay: String
    public let sourceDays: [String]?, sourceAnchors: [LifeIllustrationSourceAnchor]?, timezone: String
    public let place, summary: String?, latitude, longitude, placeStart, placeEnd: Double?
    public let routePoints: [LifeIllustrationRoutePoint], assetSha256, thumbnailSha256: String
    public let width, height: Int, sourceIds: [String], createdAt, updatedAt: Double

    public init(id: String, windowStart: Double, windowEnd: Double, logicalDay: String, timezone: String,
                place: String?, assetSha256: String, thumbnailSha256: String, width: Int, height: Int,
                sourceIds: [String], createdAt: Double, updatedAt: Double, summary: String? = nil,
                latitude: Double? = nil, longitude: Double? = nil, placeStart: Double? = nil, placeEnd: Double? = nil,
                routePoints: [LifeIllustrationRoutePoint] = [], sourceDays: [String]? = nil, sourceAnchors: [LifeIllustrationSourceAnchor]? = nil) {
        self.id = id; self.windowStart = windowStart; self.windowEnd = windowEnd; self.sourceDays = sourceDays
        self.sourceAnchors = sourceAnchors; self.logicalDay = logicalDay; self.timezone = timezone; self.place = place
        self.summary = summary; self.latitude = latitude; self.longitude = longitude; self.placeStart = placeStart
        self.placeEnd = placeEnd; self.routePoints = routePoints; self.assetSha256 = assetSha256
        self.thumbnailSha256 = thumbnailSha256; self.width = width; self.height = height
        self.sourceIds = sourceIds; self.createdAt = createdAt; self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case sourceDays, sourceAnchors, id, windowStart, windowEnd, logicalDay, timezone, place, summary
        case latitude, longitude, placeStart, placeEnd, routePoints, assetSha256, thumbnailSha256, width, height, sourceIds, createdAt, updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); windowStart = try c.decode(Double.self, forKey: .windowStart)
        windowEnd = try c.decode(Double.self, forKey: .windowEnd); logicalDay = try c.decode(String.self, forKey: .logicalDay)
        sourceDays = try c.decodeIfPresent([String].self, forKey: .sourceDays)
        sourceAnchors = try c.decodeIfPresent([LifeIllustrationSourceAnchor].self, forKey: .sourceAnchors)
        timezone = try c.decode(String.self, forKey: .timezone); place = try c.decodeIfPresent(String.self, forKey: .place)
        summary = try c.decodeIfPresent(String.self, forKey: .summary); latitude = try c.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try c.decodeIfPresent(Double.self, forKey: .longitude); placeStart = try c.decodeIfPresent(Double.self, forKey: .placeStart)
        placeEnd = try c.decodeIfPresent(Double.self, forKey: .placeEnd)
        routePoints = try c.decodeIfPresent([LifeIllustrationRoutePoint].self, forKey: .routePoints) ?? []
        assetSha256 = try c.decode(String.self, forKey: .assetSha256); thumbnailSha256 = try c.decode(String.self, forKey: .thumbnailSha256)
        width = try c.decode(Int.self, forKey: .width); height = try c.decode(Int.self, forKey: .height)
        sourceIds = try c.decode([String].self, forKey: .sourceIds); createdAt = try c.decode(Double.self, forKey: .createdAt)
        updatedAt = try c.decode(Double.self, forKey: .updatedAt)
    }

    public var naturalDays: [String] {
        if let sourceDays, !sourceDays.isEmpty { return sourceDays }
        guard windowStart.isFinite, windowEnd.isFinite, windowEnd > windowStart, let zone = TimeZone(identifier: timezone) else { return [logicalDay] }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = zone
        var cursor = Date(timeIntervalSince1970: windowStart), days: [String] = []
        let end = Date(timeIntervalSince1970: windowEnd)
        while cursor < end {
            let p = cal.dateComponents([.year, .month, .day], from: cursor)
            days.append(String(format: "%04d-%02d-%02d", p.year!, p.month!, p.day!))
            guard let next = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: cursor)), next > cursor else { break }
            cursor = next
        }
        return days
    }

    public var primaryDay: String { naturalDays.first ?? logicalDay }
    public var crossesMidnight: Bool { naturalDays.count > 1 }
    public func belongs(to day: String) -> Bool { naturalDays.contains(day) }
    public func sourceAnchor(on day: String) -> LifeIllustrationSourceAnchor? { sourceAnchors?.first { $0.day == day } }

    public func transcriptAnchor(on day: String) -> LifeIllustrationSourceAnchor? {
        guard let anchor = sourceAnchor(on: day), let source = anchor.sourceId, let span = anchor.spanId else { return sourceAnchor(on: day) }
        return sourceAnchors?.filter { $0.sourceId == source && $0.spanId == span }.min { $0.recordedAt < $1.recordedAt } ?? anchor
    }

    func validate() throws {
        guard !id.isEmpty, windowStart.isFinite, windowEnd.isFinite, windowEnd > windowStart, createdAt.isFinite, updatedAt.isFinite,
              width > 0, height > 0, !logicalDay.isEmpty, TimeZone(identifier: timezone) != nil,
              !sourceIds.isEmpty, sourceIds.allSatisfy({ !$0.isEmpty }), Self.isSHA256(assetSha256), Self.isSHA256(thumbnailSha256),
              sourceDays.map({ !$0.isEmpty && $0.allSatisfy(Self.validDay) }) ?? true,
              sourceAnchors.map({ $0.allSatisfy { Self.validDay($0.day) && $0.recordedAt.isFinite && (-64_800...64_800).contains($0.timezoneOffset) } }) ?? true,
              validPlace, routePoints.count <= 128, routePoints.allSatisfy(\.isValid) else { throw LifeIllustrationError.invalidManifest }
    }

    private static func validDay(_ value: String) -> Bool {
        let u = Array(value.utf8)
        guard u.count == 10, u[4] == 45, u[7] == 45 else { return false }
        let d: [Int] = [0, 1, 2, 3, 5, 6, 8, 9].compactMap { (48...57).contains(u[$0]) ? Int(u[$0] - 48) : nil }
        guard d.count == 8 else { return false }
        let y = d[0] * 1000 + d[1] * 100 + d[2] * 10 + d[3], m = d[4] * 10 + d[5], day = d[6] * 10 + d[7]
        guard y >= 1, (1...12).contains(m), day >= 1 else { return false }
        let leap = (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
        return day <= [0, 31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m]
    }

    private var validPlace: Bool {
        if let lat = latitude, let lon = longitude { guard LifeIllustrationRoutePoint.validCoordinate(lat, lon) else { return false } }
        else if latitude != nil || longitude != nil { return false }
        if let s = placeStart, let e = placeEnd { return s.isFinite && e.isFinite && e > s && latitude != nil }
        return placeStart == nil && placeEnd == nil
    }

    static func isSHA256(_ value: String) -> Bool { value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
}

public struct LifeIllustrationTombstone: Codable, Equatable, Sendable { public let id: String, deleted: Bool, updatedAt: Double }

public enum LifeIllustrationChange: Codable, Equatable, Sendable {
    case illustration(LifeIllustration), tombstone(LifeIllustrationTombstone)
    var id: String { switch self { case .illustration(let i): i.id; case .tombstone(let t): t.id } }

    public init(from decoder: any Decoder) throws {
        let marker = try LifeIllustrationTombstone(from: decoder)
        self = marker.deleted ? .tombstone(marker) : .illustration(try LifeIllustration(from: decoder))
    }
    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .illustration(let item):
            try item.encode(to: encoder)
            var c = encoder.container(keyedBy: MarkerKey.self); try c.encode(false, forKey: .deleted)
        case .tombstone(let item): try item.encode(to: encoder)
        }
    }
    private enum MarkerKey: String, CodingKey { case deleted }
}

public struct LifeIllustrationManifest: Codable, Equatable, Sendable {
    public let items: [LifeIllustrationChange], nextCursor: String, hasMore: Bool
}

public enum LifeIllustrationError: Error, LocalizedError {
    case unavailable, invalidInterval, invalidManifest, assetIntegrity, invalidPagination
    public var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "生活插画暂不可用。")
        case .invalidInterval: String(localized: "请选择 2、3、4 或 6 小时。")
        case .invalidManifest: String(localized: "生活插画资料不完整，请稍后重试。")
        case .assetIntegrity: String(localized: "生活插画下载校验失败，请稍后重试。")
        case .invalidPagination: String(localized: "生活插画同步进度无效，请稍后重试。")
        }
    }
}

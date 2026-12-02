import Foundation

public enum InterestReadingFeedbackAction: String, Codable, Sendable {
    case opened
    case saved
    case dismissed
}

public struct InterestReadingItem: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let day: String
    public let title: String
    public let source: String
    public let url: String
    public let hook: String
    public let reason: String
    public let minutes: Int?
    public let topicSlug: String
    public let angle: String
    public let imageFile: String?
    public let imageIsTitleCard: Bool
    public var opened: Bool
    public var saved: Bool

    public var directURL: URL? {
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              parsed.host != nil else { return nil }
        return parsed
    }

    public init(
        id: String,
        day: String,
        title: String,
        source: String,
        url: String,
        hook: String,
        reason: String,
        minutes: Int? = nil,
        topicSlug: String = "",
        angle: String = "",
        imageFile: String? = nil,
        imageIsTitleCard: Bool = false,
        opened: Bool = false,
        saved: Bool = false
    ) {
        self.id = id
        self.day = day
        self.title = title
        self.source = source
        self.url = url
        self.hook = hook
        self.reason = reason
        self.minutes = minutes
        self.topicSlug = topicSlug
        self.angle = angle
        self.imageFile = imageFile
        self.imageIsTitleCard = imageIsTitleCard
        self.opened = opened
        self.saved = saved
    }

    private enum CodingKeys: String, CodingKey {
        case id, day, title, source, url, hook, reason, minutes, angle, opened, saved
        case topicSlug = "topic_slug"
        case imageFile = "image_file"
        case imageIsTitleCard = "image_is_title_card"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
        title = try c.decode(String.self, forKey: .title)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        url = try c.decode(String.self, forKey: .url)
        hook = try c.decode(String.self, forKey: .hook)
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        minutes = try c.decodeIfPresent(Int.self, forKey: .minutes)
        topicSlug = try c.decodeIfPresent(String.self, forKey: .topicSlug) ?? ""
        angle = try c.decodeIfPresent(String.self, forKey: .angle) ?? ""
        imageFile = try c.decodeIfPresent(String.self, forKey: .imageFile)
        imageIsTitleCard = try c.decodeIfPresent(Bool.self, forKey: .imageIsTitleCard) ?? false
        opened = try c.decodeIfPresent(Bool.self, forKey: .opened) ?? false
        saved = try c.decodeIfPresent(Bool.self, forKey: .saved) ?? false
    }
}

public struct InterestReadingFeed: Codable, Equatable, Sendable {
    public let day: String
    public let status: String
    public let generatedAt: Double?
    public let items: [InterestReadingItem]
    public let generating: Bool

    public static let empty = InterestReadingFeed(day: "", status: "idle", generatedAt: nil, items: [], generating: false)

    public init(day: String, status: String, generatedAt: Double?, items: [InterestReadingItem], generating: Bool) {
        self.day = day
        self.status = status
        self.generatedAt = generatedAt
        self.items = items
        self.generating = generating
    }

    private enum CodingKeys: String, CodingKey {
        case day, status, items, generating
        case generatedAt = "generated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "idle"
        generatedAt = try c.decodeIfPresent(Double.self, forKey: .generatedAt)
        items = try c.decodeIfPresent([InterestReadingItem].self, forKey: .items) ?? []
        generating = try c.decodeIfPresent(Bool.self, forKey: .generating) ?? (status == "generating")
    }
}

public struct TodayEditionSummary: Codable, Identifiable, Equatable, Sendable {
    public var id: String { day }
    public let day: String
    public let hasBriefing: Bool
    public let readingCount: Int
    public let preview: String
    public let generatedAt: Double?

    public init(day: String, hasBriefing: Bool, readingCount: Int, preview: String = "", generatedAt: Double? = nil) {
        self.day = day
        self.hasBriefing = hasBriefing
        self.readingCount = readingCount
        self.preview = preview
        self.generatedAt = generatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case day, preview
        case hasBriefing = "has_briefing"
        case readingCount = "reading_count"
        case generatedAt = "generated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decode(String.self, forKey: .day)
        hasBriefing = try c.decodeIfPresent(Bool.self, forKey: .hasBriefing) ?? false
        readingCount = try c.decodeIfPresent(Int.self, forKey: .readingCount) ?? 0
        preview = try c.decodeIfPresent(String.self, forKey: .preview) ?? ""
        generatedAt = try c.decodeIfPresent(Double.self, forKey: .generatedAt)
    }
}

public struct TodayEdition: Codable, Equatable, Sendable {
    public let day: String
    public let briefingMarkdown: String?
    public let briefingGeneratedAt: Double?
    public let reading: InterestReadingFeed
    public let availableDays: [String]

    public init(
        day: String,
        briefingMarkdown: String?,
        briefingGeneratedAt: Double?,
        reading: InterestReadingFeed,
        availableDays: [String]
    ) {
        self.day = day
        self.briefingMarkdown = briefingMarkdown
        self.briefingGeneratedAt = briefingGeneratedAt
        self.reading = reading
        self.availableDays = availableDays
    }

    private enum CodingKeys: String, CodingKey {
        case day, reading
        case briefingMarkdown = "briefing_markdown"
        case briefingGeneratedAt = "briefing_generated_at"
        case availableDays = "available_days"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
        briefingMarkdown = try c.decodeIfPresent(String.self, forKey: .briefingMarkdown)
        briefingGeneratedAt = try c.decodeIfPresent(Double.self, forKey: .briefingGeneratedAt)
        reading = try c.decodeIfPresent(InterestReadingFeed.self, forKey: .reading) ?? .empty
        availableDays = try c.decodeIfPresent([String].self, forKey: .availableDays) ?? []
    }
}

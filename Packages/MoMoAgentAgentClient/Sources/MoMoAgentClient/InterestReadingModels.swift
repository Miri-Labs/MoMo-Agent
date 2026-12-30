import Foundation

public enum InterestReadingFeedbackAction: String, Codable, Sendable { case opened, saved, dismissed }

public struct InterestReadingItem: Codable, Identifiable, Equatable, Sendable {
    public let id, day, title, source, url, hook, reason: String, minutes: Int?, topicSlug, angle: String
    public let imageFile: String?, imageIsTitleCard: Bool
    public var opened, saved: Bool

    public var directURL: URL? {
        guard let u = URL(string: url), let s = u.scheme?.lowercased(), s == "http" || s == "https", u.host != nil else { return nil }
        return u
    }

    public init(id: String, day: String, title: String, source: String, url: String, hook: String, reason: String,
                minutes: Int? = nil, topicSlug: String = "", angle: String = "", imageFile: String? = nil,
                imageIsTitleCard: Bool = false, opened: Bool = false, saved: Bool = false) {
        self.id = id; self.day = day; self.title = title; self.source = source; self.url = url; self.hook = hook
        self.reason = reason; self.minutes = minutes; self.topicSlug = topicSlug; self.angle = angle
        self.imageFile = imageFile; self.imageIsTitleCard = imageIsTitleCard; self.opened = opened; self.saved = saved
    }

    private enum CodingKeys: String, CodingKey {
        case id, day, title, source, url, hook, reason, minutes, angle, opened, saved
        case topicSlug = "topic_slug", imageFile = "image_file", imageIsTitleCard = "image_is_title_card"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
        title = try c.decode(String.self, forKey: .title); source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        url = try c.decode(String.self, forKey: .url); hook = try c.decode(String.self, forKey: .hook)
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""; minutes = try c.decodeIfPresent(Int.self, forKey: .minutes)
        topicSlug = try c.decodeIfPresent(String.self, forKey: .topicSlug) ?? ""; angle = try c.decodeIfPresent(String.self, forKey: .angle) ?? ""
        imageFile = try c.decodeIfPresent(String.self, forKey: .imageFile)
        imageIsTitleCard = try c.decodeIfPresent(Bool.self, forKey: .imageIsTitleCard) ?? false
        opened = try c.decodeIfPresent(Bool.self, forKey: .opened) ?? false
        saved = try c.decodeIfPresent(Bool.self, forKey: .saved) ?? false
    }
}

public struct InterestReadingFeed: Codable, Equatable, Sendable {
    public let day, status: String, generatedAt: Double?, items: [InterestReadingItem], generating: Bool
    public static let empty = InterestReadingFeed(day: "", status: "idle", generatedAt: nil, items: [], generating: false)

    public init(day: String, status: String, generatedAt: Double?, items: [InterestReadingItem], generating: Bool) {
        self.day = day; self.status = status; self.generatedAt = generatedAt; self.items = items; self.generating = generating
    }

    private enum CodingKeys: String, CodingKey { case day, status, items, generating, generatedAt = "generated_at" }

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
    public let day: String, hasBriefing: Bool, readingCount: Int, preview: String, generatedAt: Double?

    public init(day: String, hasBriefing: Bool, readingCount: Int, preview: String = "", generatedAt: Double? = nil) {
        self.day = day; self.hasBriefing = hasBriefing; self.readingCount = readingCount; self.preview = preview; self.generatedAt = generatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case day, preview, hasBriefing = "has_briefing", readingCount = "reading_count", generatedAt = "generated_at"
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

public enum TodayTodoCategory: String, Codable, Equatable, Sendable { case work, life }
public enum TodayTodoStatus: String, Codable, Equatable, Sendable { case suggested, confirmed }

public struct TodayTodoItem: Codable, Identifiable, Equatable, Sendable {
    public static let agingCollapseThresholdDays = 3
    public let id: String
    public var day: String
    public let category: TodayTodoCategory, title, detail, due, source: String
    public var status: TodayTodoStatus, completed: Bool
    public let origin, originDay: String
    public var carriedDays: Int, completionHint: String

    public var isSuggested: Bool { status == .suggested && !completed }
    public var isCarriedOver: Bool { carriedDays > 0 }
    public var isAgingBacklog: Bool { false }
    public var carriedLabel: String? {
        guard carriedDays > 0 else { return nil }
        return carriedDays == 1 ? String(localized: "昨日") : String(localized: "\(carriedDays)天前")
    }

    private enum CodingKeys: String, CodingKey {
        case id, day, category, title, detail, due, source, status, completed, origin
        case originDay = "origin_day", carriedDays = "carried_days", completionHint = "completion_hint"
    }

    public init(id: String, day: String, category: TodayTodoCategory, title: String, detail: String = "", due: String = "",
                source: String = "", status: TodayTodoStatus = .confirmed, completed: Bool = false, origin: String = "auto",
                originDay: String? = nil, carriedDays: Int = 0, completionHint: String = "") {
        self.id = id; self.day = day; self.category = category; self.title = title; self.detail = detail
        self.due = due; self.source = source; self.status = completed ? .confirmed : status; self.completed = completed
        self.origin = origin; self.originDay = (originDay?.isEmpty == false) ? originDay! : day
        self.carriedDays = max(0, carriedDays); self.completionHint = completed ? "" : completionHint
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
        category = TodayTodoCategory(rawValue: try c.decodeIfPresent(String.self, forKey: .category) ?? "work") ?? .work
        title = try c.decode(String.self, forKey: .title); detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        due = try c.decodeIfPresent(String.self, forKey: .due) ?? ""; source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        completed = try c.decodeIfPresent(Bool.self, forKey: .completed) ?? false
        origin = try c.decodeIfPresent(String.self, forKey: .origin) ?? "auto"
        let rawOriginDay = try c.decodeIfPresent(String.self, forKey: .originDay) ?? ""
        originDay = rawOriginDay.isEmpty ? day : rawOriginDay
        carriedDays = max(0, try c.decodeIfPresent(Int.self, forKey: .carriedDays) ?? 0)
        completionHint = completed ? "" : (try c.decodeIfPresent(String.self, forKey: .completionHint) ?? "")
        let rawStatus = try c.decodeIfPresent(String.self, forKey: .status)
        status = (completed || origin == "manual") ? .confirmed : (rawStatus.flatMap(TodayTodoStatus.init) ?? .confirmed)
    }
}

public struct TodayEdition: Codable, Equatable, Sendable {
    public let day: String, briefingMarkdown: String?, briefingGeneratedAt, todosUpdatedAt, updatedAt: Double?
    public let reading: InterestReadingFeed, todos: [TodayTodoItem], todosGenerating: Bool
    public let availableDays: [String], editionSummaries: [TodayEditionSummary]

    public init(day: String, briefingMarkdown: String?, briefingGeneratedAt: Double?, todosUpdatedAt: Double? = nil,
                updatedAt: Double? = nil, reading: InterestReadingFeed, todos: [TodayTodoItem] = [],
                todosGenerating: Bool = false, availableDays: [String], editionSummaries: [TodayEditionSummary] = []) {
        self.day = day; self.briefingMarkdown = briefingMarkdown; self.briefingGeneratedAt = briefingGeneratedAt
        self.todosUpdatedAt = todosUpdatedAt; self.updatedAt = updatedAt; self.reading = reading; self.todos = todos
        self.todosGenerating = todosGenerating; self.availableDays = availableDays; self.editionSummaries = editionSummaries
    }

    private enum CodingKeys: String, CodingKey {
        case day, reading, todos, briefingMarkdown = "briefing_markdown", briefingGeneratedAt = "briefing_generated_at"
        case todosUpdatedAt = "todos_updated_at", updatedAt = "updated_at", todosGenerating = "todos_generating"
        case availableDays = "available_days", editionSummaries = "edition_summaries"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
        briefingMarkdown = try c.decodeIfPresent(String.self, forKey: .briefingMarkdown)
        briefingGeneratedAt = try c.decodeIfPresent(Double.self, forKey: .briefingGeneratedAt)
        todosUpdatedAt = try c.decodeIfPresent(Double.self, forKey: .todosUpdatedAt)
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt)
        reading = try c.decodeIfPresent(InterestReadingFeed.self, forKey: .reading) ?? .empty
        todos = try c.decodeIfPresent([TodayTodoItem].self, forKey: .todos) ?? []
        todosGenerating = try c.decodeIfPresent(Bool.self, forKey: .todosGenerating) ?? false
        availableDays = try c.decodeIfPresent([String].self, forKey: .availableDays) ?? []
        editionSummaries = try c.decodeIfPresent([TodayEditionSummary].self, forKey: .editionSummaries) ?? []
    }
}

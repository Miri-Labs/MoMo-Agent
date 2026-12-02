import Foundation

public extension AgentClient {
    func interestReadingFeed(day: String? = nil) async throws -> InterestReadingFeed {
        var query: [URLQueryItem] = []
        if let day, !day.isEmpty {
            query.append(URLQueryItem(name: "day", value: day))
        }
        let data = try await request(path: ["momo", "v1", "briefing", "reading"], query: query, timeout: 20)
        return try JSONDecoder().decode(InterestReadingFeed.self, from: data)
    }

    func refreshInterestReading(day: String? = nil, wait: Bool = false) async throws -> InterestReadingFeed {
        struct RefreshPayload: Encodable {
            let day: String?
            let wait: Bool
        }
        let body = try JSONEncoder().encode(RefreshPayload(day: day, wait: wait))
        let data = try await request(
            path: ["momo", "v1", "briefing", "reading", "refresh"],
            method: "POST",
            body: body,
            timeout: wait ? 180 : 20
        )
        return try JSONDecoder().decode(InterestReadingFeed.self, from: data)
    }

    func recordInterestReadingFeedback(
        item: InterestReadingItem,
        action: InterestReadingFeedbackAction
    ) async throws {
        struct FeedbackPayload: Encodable {
            let day: String
            let itemId: String
            let title: String
            let url: String
            let topicSlug: String
            let action: String

            private enum CodingKeys: String, CodingKey {
                case day, title, url, action
                case itemId = "item_id"
                case topicSlug = "topic_slug"
            }
        }
        let payload = FeedbackPayload(
            day: item.day,
            itemId: item.id,
            title: item.title,
            url: item.url,
            topicSlug: item.topicSlug,
            action: action.rawValue
        )
        let body = try JSONEncoder().encode(payload)
        _ = try await request(
            path: ["momo", "v1", "briefing", "reading", "feedback"],
            method: "POST",
            body: body,
            timeout: 15
        )
    }

    func interestReadingImage(filename: String) async throws -> Data {
        try await rawRequest(
            path: ["momo", "v1", "briefing", "reading", "image", filename],
            method: "GET",
            timeout: 25,
            bypassDataChannel: false
        )
    }

    func todayEditions(limit: Int = 30) async throws -> [TodayEditionSummary] {
        struct Envelope: Decodable { let editions: [TodayEditionSummary] }
        let clamped = max(1, min(limit, 90))
        let data = try await request(
            path: ["momo", "v1", "briefing", "editions"],
            query: [URLQueryItem(name: "limit", value: String(clamped))],
            timeout: 20
        )
        return try JSONDecoder().decode(Envelope.self, from: data).editions
    }

    func todayEdition(day: String? = nil) async throws -> TodayEdition {
        var query: [URLQueryItem] = []
        if let day, !day.isEmpty {
            query.append(URLQueryItem(name: "day", value: day))
        }
        let data = try await request(
            path: ["momo", "v1", "briefing", "edition"],
            query: query,
            timeout: 20
        )
        return try JSONDecoder().decode(TodayEdition.self, from: data)
    }

    func regenerateBriefing() async throws {
        _ = try await request(
            path: ["momo", "v1", "briefing", "regenerate"],
            method: "POST",
            body: Data("{}".utf8),
            timeout: 120
        )
    }
}

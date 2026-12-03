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

    func todayEdition(day: String? = nil, prefetch: Bool = false) async throws -> TodayEdition {
        var query: [URLQueryItem] = []
        if let day, !day.isEmpty {
            query.append(URLQueryItem(name: "day", value: day))
        }
        let extraHeaders = prefetch ? ["X-MoMo-Prefetch": "1"] : [:]
        let data = try await request(
            path: ["momo", "v1", "briefing", "edition"],
            query: query,
            timeout: 20,
            extraHeaders: extraHeaders
        )
        return try JSONDecoder().decode(TodayEdition.self, from: data)
    }

    func regenerateBriefing(silent: Bool = false) async throws {
        struct Payload: Encodable {
            let silent: Bool
        }
        let body = try JSONEncoder().encode(Payload(silent: silent))
        _ = try await request(
            path: ["momo", "v1", "briefing", "regenerate"],
            method: "POST",
            body: body,
            timeout: 120
        )
    }

    func confirmTodayTodo(day: String, id: String) async throws -> TodayTodoItem {
        struct Payload: Encodable {
            let day: String
            let id: String
        }
        struct Response: Decodable { let item: TodayTodoItem }
        let body = try JSONEncoder().encode(Payload(day: day, id: id))
        let data = try await request(path: ["momo", "v1", "briefing", "todos", "confirm"], method: "POST", body: body, timeout: 15)
        return try JSONDecoder().decode(Response.self, from: data).item
    }

    func delegateTodayTodo(day: String, id: String) async throws -> TodayTodoItem {
        struct Payload: Encodable {
            let day: String
            let id: String
        }
        struct Response: Decodable { let item: TodayTodoItem }
        let body = try JSONEncoder().encode(Payload(day: day, id: id))
        let data = try await request(path: ["momo", "v1", "briefing", "todos", "delegate"], method: "POST", body: body, timeout: 15)
        return try JSONDecoder().decode(Response.self, from: data).item
    }

    func toggleTodayTodo(day: String, id: String, completed: Bool) async throws -> TodayTodoItem {
        struct Payload: Encodable {
            let day: String
            let id: String
            let completed: Bool
        }
        struct Response: Decodable { let item: TodayTodoItem }
        let body = try JSONEncoder().encode(Payload(day: day, id: id, completed: completed))
        let data = try await request(path: ["momo", "v1", "briefing", "todos", "toggle"], method: "POST", body: body, timeout: 15)
        return try JSONDecoder().decode(Response.self, from: data).item
    }

    func renewTodayTodo(day: String, id: String) async throws -> TodayTodoItem {
        struct Payload: Encodable {
            let day: String
            let id: String
        }
        struct Response: Decodable { let item: TodayTodoItem }
        let body = try JSONEncoder().encode(Payload(day: day, id: id))
        let data = try await request(path: ["momo", "v1", "briefing", "todos", "renew"], method: "POST", body: body, timeout: 15)
        return try JSONDecoder().decode(Response.self, from: data).item
    }

    func addTodayTodo(
        day: String,
        category: TodayTodoCategory,
        title: String,
        detail: String = "",
        due: String = ""
    ) async throws -> TodayTodoItem {
        struct Payload: Encodable {
            let day: String
            let category: String
            let title: String
            let detail: String
            let due: String
        }
        struct Response: Decodable { let item: TodayTodoItem }
        let body = try JSONEncoder().encode(Payload(day: day, category: category.rawValue, title: title, detail: detail, due: due))
        let data = try await request(path: ["momo", "v1", "briefing", "todos", "add"], method: "POST", body: body, timeout: 15)
        return try JSONDecoder().decode(Response.self, from: data).item
    }

    func dismissTodayTodo(day: String, id: String) async throws {
        struct Payload: Encodable {
            let day: String
            let id: String
        }
        let body = try JSONEncoder().encode(Payload(day: day, id: id))
        _ = try await request(path: ["momo", "v1", "briefing", "todos", "dismiss"], method: "POST", body: body, timeout: 15)
    }

    func refreshTodayTodos(day: String? = nil, wait: Bool = false) async throws -> (todos: [TodayTodoItem], generating: Bool) {
        struct Payload: Encodable {
            let day: String?
            let wait: Bool
        }
        struct Response: Decodable {
            let todos: [TodayTodoItem]
            let todosGenerating: Bool

            private enum CodingKeys: String, CodingKey {
                case todos
                case todosGenerating = "todos_generating"
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                todos = try c.decodeIfPresent([TodayTodoItem].self, forKey: .todos) ?? []
                todosGenerating = try c.decodeIfPresent(Bool.self, forKey: .todosGenerating) ?? false
            }
        }
        let body = try JSONEncoder().encode(Payload(day: day, wait: wait))
        let data = try await request(
            path: ["momo", "v1", "briefing", "todos", "refresh"],
            method: "POST",
            body: body,
            timeout: wait ? 95 : 20
        )
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return (decoded.todos, decoded.todosGenerating)
    }
}

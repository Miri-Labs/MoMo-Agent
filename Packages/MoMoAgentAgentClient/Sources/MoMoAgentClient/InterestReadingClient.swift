import Foundation

public extension AgentClient {
    private struct TodoActionPayload: Encodable {
        let day: String, id: String
        var completed: Bool? = nil
    }
    private struct TodoItemResponse: Decodable { let item: TodayTodoItem }

    private func todoAction(_ action: String, day: String, id: String, completed: Bool? = nil) async throws -> TodayTodoItem {
        try await post(TodoItemResponse.self, path: ["momo", "v1", "briefing", "todos", action],
                       payload: TodoActionPayload(day: day, id: id, completed: completed), timeout: 15).item
    }

    func interestReadingFeed(day: String? = nil) async throws -> InterestReadingFeed {
        try await decode(InterestReadingFeed.self, path: ["momo", "v1", "briefing", "reading"],
                         query: day.flatMap { $0.isEmpty ? nil : [.init(name: "day", value: $0)] } ?? [], timeout: 20)
    }

    func refreshInterestReading(day: String? = nil, wait: Bool = false) async throws -> InterestReadingFeed {
        struct Payload: Encodable { let day: String?; let wait: Bool }
        return try await post(InterestReadingFeed.self, path: ["momo", "v1", "briefing", "reading", "refresh"],
                              payload: Payload(day: day, wait: wait), timeout: wait ? 180 : 20)
    }

    func recordInterestReadingFeedback(item: InterestReadingItem, action: InterestReadingFeedbackAction) async throws {
        struct Payload: Encodable {
            let day, itemId, title, url, topicSlug, action: String
            private enum CodingKeys: String, CodingKey { case day, title, url, action, itemId = "item_id", topicSlug = "topic_slug" }
        }
        let body = try JSONEncoder().encode(Payload(day: item.day, itemId: item.id, title: item.title, url: item.url, topicSlug: item.topicSlug, action: action.rawValue))
        _ = try await request(path: ["momo", "v1", "briefing", "reading", "feedback"], method: "POST", body: body, timeout: 15)
    }

    func interestReadingImage(filename: String) async throws -> Data {
        try await rawRequest(path: ["momo", "v1", "briefing", "reading", "image", filename], method: "GET", timeout: 25, bypassDataChannel: true)
    }

    func todayEditions(limit: Int = 30) async throws -> [TodayEditionSummary] {
        struct Envelope: Decodable { let editions: [TodayEditionSummary] }
        return try await decode(Envelope.self, path: ["momo", "v1", "briefing", "editions"],
                                query: [.init(name: "limit", value: String(max(1, min(limit, 90))))], timeout: 20).editions
    }

    func todayEdition(day: String? = nil, prefetch: Bool = false) async throws -> TodayEdition {
        try await decode(TodayEdition.self, path: ["momo", "v1", "briefing", "edition"],
                         query: day.flatMap { $0.isEmpty ? nil : [.init(name: "day", value: $0)] } ?? [],
                         timeout: 20, extraHeaders: prefetch ? ["X-MoMo-Prefetch": "1"] : [:])
    }

    func regenerateBriefing(silent: Bool = false) async throws {
        _ = try await request(path: ["momo", "v1", "briefing", "regenerate"], method: "POST",
                              body: try JSONEncoder().encode(["silent": silent]), timeout: 240)
    }

    func confirmTodayTodo(day: String, id: String) async throws -> TodayTodoItem { try await todoAction("confirm", day: day, id: id) }
    func delegateTodayTodo(day: String, id: String) async throws -> TodayTodoItem { try await todoAction("delegate", day: day, id: id) }
    func toggleTodayTodo(day: String, id: String, completed: Bool) async throws -> TodayTodoItem { try await todoAction("toggle", day: day, id: id, completed: completed) }
    func renewTodayTodo(day: String, id: String) async throws -> TodayTodoItem { try await todoAction("renew", day: day, id: id) }

    func addTodayTodo(day: String, category: TodayTodoCategory, title: String, detail: String = "", due: String = "") async throws -> TodayTodoItem {
        struct Payload: Encodable { let day, category, title, detail, due: String }
        return try await post(TodoItemResponse.self, path: ["momo", "v1", "briefing", "todos", "add"],
                              payload: Payload(day: day, category: category.rawValue, title: title, detail: detail, due: due), timeout: 15).item
    }

    func dismissTodayTodo(day: String, id: String) async throws {
        _ = try await request(path: ["momo", "v1", "briefing", "todos", "dismiss"], method: "POST",
                              body: try JSONEncoder().encode(TodoActionPayload(day: day, id: id)), timeout: 15)
    }

    func refreshTodayTodos(day: String? = nil, wait: Bool = false) async throws -> (todos: [TodayTodoItem], generating: Bool) {
        struct Payload: Encodable { let day: String?; let wait: Bool }
        struct Response: Decodable {
            let todos: [TodayTodoItem], todosGenerating: Bool
            private enum CodingKeys: String, CodingKey { case todos, todosGenerating = "todos_generating" }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                todos = try c.decodeIfPresent([TodayTodoItem].self, forKey: .todos) ?? []
                todosGenerating = try c.decodeIfPresent(Bool.self, forKey: .todosGenerating) ?? false
            }
        }
        let r = try await post(Response.self, path: ["momo", "v1", "briefing", "todos", "refresh"],
                               payload: Payload(day: day, wait: wait), timeout: wait ? 95 : 20)
        return (r.todos, r.todosGenerating)
    }
}

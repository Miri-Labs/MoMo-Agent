import Foundation

public struct ModelQuotaBucket: Codable, Sendable, Equatable, Identifiable {
    public let id, name, window: String, remainingFraction: Double, remainingPercent, usedPercent: Int
    public let resetTime, description, group: String

    enum CodingKeys: String, CodingKey {
        case id, name, window, description, group
        case remainingFraction = "remaining_fraction", remainingPercent = "remaining_percent"
        case usedPercent = "used_percent", resetTime = "reset_time"
    }

    public init(id: String, name: String, window: String = "", remainingFraction: Double? = nil, remainingPercent: Int,
                usedPercent: Int? = nil, resetTime: String = "", description: String = "", group: String = "") {
        let rem = max(0, min(100, remainingPercent))
        self.id = id; self.name = name; self.window = window; self.remainingFraction = remainingFraction ?? Double(rem) / 100.0
        self.remainingPercent = rem; self.usedPercent = max(0, min(100, usedPercent ?? (100 - rem)))
        self.resetTime = resetTime; self.description = description; self.group = group
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        window = try c.decodeIfPresent(String.self, forKey: .window) ?? ""
        let frac = try c.decodeIfPresent(Double.self, forKey: .remainingFraction)
        let rem = try c.decodeIfPresent(Int.self, forKey: .remainingPercent).map { max(0, min(100, $0)) }
            ?? (frac.flatMap { $0.isFinite ? max(0, min(100, Int(($0 * 100.0).rounded()))) : nil } ?? 0)
        remainingFraction = frac ?? (Double(rem) / 100.0)
        remainingPercent = rem
        usedPercent = max(0, min(100, (try c.decodeIfPresent(Int.self, forKey: .usedPercent)) ?? (100 - rem)))
        resetTime = try c.decodeIfPresent(String.self, forKey: .resetTime) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
    }

    public func displayedPercent(showingRemaining: Bool) -> Int { showingRemaining ? remainingPercent : usedPercent }

    public func formattedResetCountdown(now: Date = Date()) -> String? {
        guard !resetTime.isEmpty, let resetDate = Self.parseISO8601(resetTime) else { return nil }
        let sec = Int(resetDate.timeIntervalSince(now))
        if sec <= 0 { return String(localized: "即将重置") }
        let total = max(1, (sec + 59) / 60), days = total / 1440, hours = (total % 1440) / 60, minutes = total % 60
        if days > 0 { return hours > 0 ? String(localized: "\(days) 天 \(hours) 小时后重置") : String(localized: "\(days) 天后重置") }
        if hours > 0 { return minutes > 0 ? String(localized: "\(hours) 小时 \(minutes) 分钟后重置") : String(localized: "\(hours) 小时后重置") }
        return String(localized: "\(minutes) 分钟后重置")
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        for opts: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            let f = ISO8601DateFormatter(); f.formatOptions = opts
            if let d = f.date(from: raw) { return d }
        }
        return nil
    }
}

public struct ModelQuotaSnapshot: Codable, Sendable, Equatable {
    public let provider, providerLabel, planType, summary, balanceText: String, exhausted, supported: Bool
    public let status, error: String, fetchedAt: Double, buckets: [ModelQuotaBucket]

    enum CodingKeys: String, CodingKey {
        case provider, summary, exhausted, supported, status, error, buckets
        case providerLabel = "provider_label", planType = "plan_type", balanceText = "balance_text", fetchedAt = "fetched_at"
    }

    public init(provider: String, providerLabel: String = "", planType: String = "", summary: String = "", balanceText: String = "",
                exhausted: Bool = false, supported: Bool = true, status: String = "ok", error: String = "", fetchedAt: Double = 0, buckets: [ModelQuotaBucket] = []) {
        self.provider = provider; self.providerLabel = providerLabel; self.planType = planType; self.summary = summary
        self.balanceText = balanceText; self.exhausted = exhausted; self.supported = supported; self.status = status
        self.error = error; self.fetchedAt = fetchedAt; self.buckets = buckets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? ""
        providerLabel = try c.decodeIfPresent(String.self, forKey: .providerLabel) ?? ""
        planType = try c.decodeIfPresent(String.self, forKey: .planType) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        balanceText = try c.decodeIfPresent(String.self, forKey: .balanceText) ?? ""
        exhausted = try c.decodeIfPresent(Bool.self, forKey: .exhausted) ?? false
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? true
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "ok"
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        fetchedAt = try c.decodeIfPresent(Double.self, forKey: .fetchedAt) ?? 0
        buckets = try c.decodeIfPresent([ModelQuotaBucket].self, forKey: .buckets) ?? []
    }

    public var displayProviderLabel: String {
        if !providerLabel.isEmpty { return providerLabel }
        switch provider.lowercased() {
        case "openai-codex", "codex": return "Codex"
        case "anthropic", "claude": return "Claude"
        case "agy", "antigravity": return "Antigravity"
        case "custom", "api": return String(localized: "自定义 API")
        default: return provider
        }
    }

    public var hasDisplayContent: Bool { !buckets.isEmpty || !balanceText.isEmpty || !summary.isEmpty }
    public var fetchedDate: Date? { fetchedAt > 0 ? Date(timeIntervalSince1970: fetchedAt) : nil }
    public var maxUsedPercent: Int { let m = buckets.map(\.usedPercent).max() ?? 0; return exhausted ? max(m, 100) : m }

    public var primaryBucket: ModelQuotaBucket? {
        guard !buckets.isEmpty else { return nil }
        if let tightest = buckets.max(by: { $0.usedPercent < $1.usedPercent }), tightest.usedPercent >= 80 { return tightest }
        return buckets.first
    }

    public var compactBalanceLabel: String? {
        let trimmed = balanceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let range = trimmed.range(of: #"(?:[¥$€£]\s*\d+(?:\.\d+)?|\d+(?:\.\d+)?\s*(?:CNY|USD|EUR|GBP|元))"#, options: .regularExpression) else { return nil }
        let token = trimmed[range].replacingOccurrences(of: " ", with: "")
        if token.count <= 8 { return token }
        if let dot = token.firstIndex(of: "."), token[..<dot].count <= 8 { return String(token[..<dot]) }
        return String(token.prefix(8))
    }
}

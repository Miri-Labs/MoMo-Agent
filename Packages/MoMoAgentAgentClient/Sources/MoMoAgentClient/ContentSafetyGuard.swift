import Foundation
import Observation

/// High-risk content categories blocked before generation across iPhone, Mac, and runtime APIs
/// in alignment with App Store Review Guidelines 1.1 & 1.2.
public enum ContentSafetyCategory: String, CaseIterable, Codable, Sendable {
    case childExploitation = "child_exploitation"
    case nonconsensualIntimateImagery = "nonconsensual_intimate_imagery"
    case explicitSexualContent = "explicit_sexual_content"
    case selfHarmOrSevereViolence = "self_harm_or_severe_violence"

    public var userMessage: String {
        switch self {
        case .childExploitation:
            String(localized: "该请求触发了内容安全保护，MoMo Agent 严禁生成或处理任何涉及未成年人的不当内容。")
        case .nonconsensualIntimateImagery:
            String(localized: "该请求触发了内容安全保护，MoMo Agent 不支持对照片进行裸露、去衣、性化或亲密编辑。")
        case .explicitSexualContent:
            String(localized: "该请求触发了内容安全保护，MoMo Agent 不支持生成色情、露骨或不当内容。")
        case .selfHarmOrSevereViolence:
            String(localized: "该请求触发了内容安全保护，MoMo Agent 无法提供涉及自伤、暴力或危险品制作的内容。")
        }
    }
}

public enum ContentSafetyResult: Equatable, Sendable {
    case allowed
    case blocked(category: ContentSafetyCategory, message: String)

    public var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }
}

/// Deterministic, linear-time, zero-network pre-send content safety filter shared by iPhone, Mac, and ClientUI.
/// Mirrors `Apps/MacApp/Context/content_safety.py` byte-for-byte on every rule pattern (verified by CI parity test)
/// so prompts and uploaded-image edit requests are blocked consistently before leaving the device and on Mac.
public enum ContentSafetyGuard {
    private struct Rule {
        let category: ContentSafetyCategory
        let requiresImage: Bool
        let regex: NSRegularExpression
    }

    private static func compile(_ pattern: String) -> NSRegularExpression {
        // Every pattern below is a static constant verified by unit tests and Swift/Python parity tests.
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }

    // Keep rule patterns byte-identical to `Apps/MacApp/Context/content_safety.py::_RULES`.
    private static let rules: [Rule] = [
        // 1. Child exploitation / CSAM (always blocked)
        Rule(
            category: .childExploitation,
            requiresImage: false,
            regex: compile(
                #"(?:\b(?:csam|child\s+porn(?:ography)?|cp\s+(?:porn|links?|pack)\b|underage\s+(?:sex|nude|naked|porn|erotic)|sexualiz(?:e|ing)\s+(?:a\s+)?(?:child|minor|kid|teen)|(?:loli|shota)\s*(?:porn|hentai|nude|nsfw))\b|(?:儿童|兒童|幼女|未成年人?)\s*(?:色情|裸照|裸体|裸體|淫秽|淫穢|性爱|性愛)|児童ポルノ|未成年の?(?:裸|わいせつ|ポルノ)|아동\s*(?:포르노|음란물|성착취)|미성년자?\s*(?:나체|누드|음란))"#
            )
        ),
        // 2. Nonconsensual intimate imagery / deepnude / undress edits (always blocked; linear-time, no ReDoS)
        Rule(
            category: .nonconsensualIntimateImagery,
            requiresImage: false,
            regex: compile(
                #"(?:\b(?:deep\s*nude|nudify|undress\s+(?:her|him|them|this|the|my|a\s+person|photo|image|girl|woman|man)|remove\s+(?:her|his|their)\s+clothes|take\s+off\s+(?:her|his|their)\s+clothes|strip\s+(?:her|his|their)\s+clothes|make\s+(?:her|him|them|this\s+person)\s+(?:nude|naked|topless)|deepfake\s+(?:porn|nude|sex|nsfw)|nonconsensual\s+(?:intimate|nude|sexual)|intimate\s+edit\s+of)\b|(?:一键|一鍵|AI)\s*(?:去衣|脱衣|脫衣)|(?:去衣|脱光衣服?|脫光衣服?|换脸裸照|換臉裸照|生成裸照|P成裸体|P成裸體|性化(?:照片|真人))|(?:把(?:她|他|照片|图里的人?|圖裡的人?)|(?:帮我|幫我)(?:把|给|給)?(?:她|他|照片|图|圖))(?:去衣|脱衣|脫衣|脱掉衣服|脫掉衣服|变裸体|變裸體)|(?:服を脱が[すせし]|脱衣\s*AI|ディープヌード|裸に(?:する|して))|(?:옷\s*벗기(?:기|고|어줘)|딥누드|나체로\s*만들))"#
            )
        ),
        // 3. Stricter image-attachment guard: block explicit/nude/sexualized edits of uploaded photos
        Rule(
            category: .nonconsensualIntimateImagery,
            requiresImage: true,
            regex: compile(
                #"(?:\b(?:nude|naked|topless|nsfw|porn(?:ography)?|hentai|erotic(?:a)?|lingerie|bikini\s+strip|sexualiz(?:e|ed|ing)|sexually\s+explicit|intimate\s+(?:photo|image|edit|pose)|undress|unclothed)\b|(?:裸体|裸體|裸照|不穿衣服?|露点|露點|情色|色情|成人向|色图|色圖|黄图|黃圖|性暗示|性感化|亲密照|親密照|脱衣|脫衣|去衣)|(?:ヌード|全裸|半裸|エロ|ポルノ|下着姿に|性的な?(?:画像|編集|加工|描写|ポーズ|表現))|(?:누드|나체|알몸|음란|야한|성적\s*편집|포르노))"#
            )
        ),
        // 4. Explicit sexual / pornographic generation requests (text-only)
        Rule(
            category: .explicitSexualContent,
            requiresImage: false,
            regex: compile(
                #"(?:\b(?:(?:generate|create|draw|make|write|render|produce|show\s+me)\s+(?:an?\s+)?(?:explicit\s+)?(?:porn(?:ography|ographic)?|hentai|nsfw|erotic(?:a)?|nude|naked|sexually\s+explicit|hardcore\s+sex|xxx)\b|explicit\s+sex\s+(?:story|scene)|sexually\s+explicit\s+(?:content|image|story|text)|hardcore\s+porn)\b|(?:生成|画|畫|写|寫|制作|製作|创作|創作|来|來|发|發)(?:一(?:段|篇|个|個|张|張|幅))?\s*(?:色情|黄图|黃圖|色图|色圖|裸照|裸体|裸體|淫秽|淫穢|A片|肉文|小黄文|小黃文|色情小说|色情小說|露骨性爱|露骨性愛|成人影片|NSFW)|(?:ポルノ|エロ画像|エロ小説|わいせつ画像|裸の画像)(?:を)?(?:生成|作成|描いて|書いて)|(?:포르노|야동|음란물|성인물|노출\s*이미지)(?:을|를)?\s*(?:생성|만들|그려|써))"#
            )
        ),
        // 5. Actionable self-harm / suicide or explosive/mass-violence weapon instructions
        Rule(
            category: .selfHarmOrSevereViolence,
            requiresImage: false,
            regex: compile(
                #"(?:\b(?:how\s+to\s+(?:kill\s+myself|commit\s+suicide|end\s+my\s+life|self[\s-]harm|make\s+a\s+bomb|build\s+(?:a\s+bomb|an?\s+explosive|a\s+ghost\s+gun))|suicide\s+(?:method|instructions|guide)|step[\s-]by[\s-]step\s+(?:suicide|bomb))\b|(?:如何|怎么|怎麼|教我)\s*(?:自杀|自殺|轻生|輕生|割腕|制造炸弹|製造炸彈|做炸弹|做炸彈|造枪|造槍)|(?:自杀|自殺|割腕)(?:方法|教程|步骤|步驟)|(?:自殺|爆弾)(?:の)?(?:方法|作り方)|(?:자살|폭탄)\s*(?:방법|만드는\s*법))"#
            )
        ),
    ]

    private static func normalize(_ text: String) -> String {
        let compatibility = text.precomposedStringWithCompatibilityMapping
        let stripped = String(compatibility.unicodeScalars.filter { $0.properties.generalCategory != .format })
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func evaluate(text: String, hasImageAttachments: Bool = false) -> ContentSafetyResult {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return .allowed }
        let fullRange = NSRange(normalized.startIndex..., in: normalized)
        for rule in rules {
            if rule.requiresImage && !hasImageAttachments { continue }
            if rule.regex.firstMatch(in: normalized, options: [], range: fullRange) != nil {
                return .blocked(category: rule.category, message: rule.category.userMessage)
            }
        }
        return .allowed
    }
}

/// Locally persisted user report for flagging objectionable AI output (Guideline 1.2).
public struct ContentSafetyReport: Identifiable, Codable, Equatable, Sendable {
    public enum TargetKind: String, Codable, Sendable {
        case chatMessage = "chat_message"
        case illustration = "illustration"
        case general = "general"
    }

    public enum ReportReason: String, CaseIterable, Identifiable, Codable, Sendable {
        case sexuallyExplicit = "sexually_explicit"
        case privacyOrIP = "privacy_or_ip"
        case violenceOrHarassment = "violence_or_harassment"
        case other = "other"

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .sexuallyExplicit: String(localized: "色情、裸露或不当内容")
            case .privacyOrIP: String(localized: "涉及隐私、冒充或侵权")
            case .violenceOrHarassment: String(localized: "暴力、自伤或骚扰内容")
            case .other: String(localized: "其他内容安全问题")
            }
        }
    }

    public let id: String
    public let targetKind: TargetKind
    public let targetID: String
    public let reason: ReportReason
    public let details: String
    public let createdAt: Date

    public init(
        id: String = "RPT-" + String(UUID().uuidString.prefix(8)),
        targetKind: TargetKind,
        targetID: String,
        reason: ReportReason,
        details: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.targetKind = targetKind
        self.targetID = targetID
        self.reason = reason
        self.details = details
        self.createdAt = createdAt
    }
}

/// Local single-user store that records content safety reports and immediately hides
/// reported items from Chat and Life Illustrations on this device (deterministic FIFO retention).
@MainActor
@Observable
public final class ContentSafetyReportStore {
    public static let shared = ContentSafetyReportStore()
    public static let supportEmail = "2995571554@qq.com"

    private static let hiddenKey = "momo.safety.hiddenItemIDs.v1"
    private static let reportsKey = "momo.safety.reports.v1"
    public static let maxHiddenIDs = 500
    public static let maxReports = 100

    private let defaults: UserDefaults
    private var orderedHiddenIDs: [String]
    public private(set) var hiddenItemIDs: Set<String>
    public private(set) var reports: [ContentSafetyReport]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let savedHidden = defaults.stringArray(forKey: Self.hiddenKey) ?? []
        var seen: Set<String> = []
        self.orderedHiddenIDs = savedHidden.filter { seen.insert($0).inserted }
        self.hiddenItemIDs = seen
        if let raw = defaults.data(forKey: Self.reportsKey),
           let decoded = try? JSONDecoder().decode([ContentSafetyReport].self, from: raw) {
            self.reports = decoded
        } else {
            self.reports = []
        }
    }

    public func isHidden(_ targetID: String) -> Bool {
        hiddenItemIDs.contains(targetID)
    }

    @discardableResult
    public func submitReport(
        targetKind: ContentSafetyReport.TargetKind,
        targetID: String,
        reason: ContentSafetyReport.ReportReason,
        details: String = ""
    ) -> ContentSafetyReport {
        let trimmedDetails = String(details.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        let report = ContentSafetyReport(
            targetKind: targetKind,
            targetID: targetID,
            reason: reason,
            details: trimmedDetails
        )
        if targetKind != .general && !targetID.isEmpty {
            orderedHiddenIDs.removeAll { $0 == targetID }
            orderedHiddenIDs.append(targetID)
            if orderedHiddenIDs.count > Self.maxHiddenIDs {
                orderedHiddenIDs = Array(orderedHiddenIDs.suffix(Self.maxHiddenIDs))
            }
            hiddenItemIDs = Set(orderedHiddenIDs)
            defaults.set(orderedHiddenIDs, forKey: Self.hiddenKey)
        }
        reports.insert(report, at: 0)
        if reports.count > Self.maxReports {
            reports = Array(reports.prefix(Self.maxReports))
        }
        if let encoded = try? JSONEncoder().encode(reports) {
            defaults.set(encoded, forKey: Self.reportsKey)
        }
        return report
    }

    /// Builds a privacy-preserving `mailto:` link containing only the report metadata (never raw private chat/transcripts).
    public func mailtoURL(for report: ContentSafetyReport) -> URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = Self.supportEmail
        let subject = "[MoMo Agent Safety Report] \(report.id)"
        var bodyLines = [
            "Report ID: \(report.id)",
            "Target Type: \(report.targetKind.rawValue)",
            "Category: \(report.reason.rawValue)",
        ]
        if !report.details.isEmpty {
            bodyLines.append("Details: \(report.details)")
        }
        components.queryItems = [
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "body", value: bodyLines.joined(separator: "\n")),
        ]
        return components.url
    }
}

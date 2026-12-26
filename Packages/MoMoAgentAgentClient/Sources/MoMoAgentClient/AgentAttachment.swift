import Foundation

/// A locally prepared attachment. Only explicit send admits its content to the selected provider.
public struct AgentAttachment: Codable, Equatable, Sendable, Identifiable {
    public static let maxAttachmentCount = 9
    public static let maxAttachmentBytes = 50 * 1_048_576
    public static let maxTotalAttachmentBytes = 100 * 1_048_576
    public static let maxInlineLegacyImageBytes = 4 * 1_048_576
    public static let maxInlineLegacyTotalImageBytes = 5 * 1_048_576
    public static let maxUploadImageBytes = maxAttachmentBytes
    public static let maxUploadTotalImageBytes = maxTotalAttachmentBytes
    public static let supportedImageMediaTypes: Set<String> = [
        "image/jpeg", "image/png", "image/webp", "image/heic", "image/heif", "image/gif",
    ]
    public enum Kind: String, Codable, Sendable { case image, document }
    public struct RecordingReference: Codable, Equatable, Sendable {
        public struct Session: Codable, Equatable, Sendable {
            public let sessionID: UUID
            public let version: Int64
            public let generation: Int64
            public let spanIDs: [UUID]

            public init(sessionID: UUID, version: Int64, generation: Int64, spanIDs: [UUID]) {
                self.sessionID = sessionID; self.version = version; self.generation = generation; self.spanIDs = spanIDs
            }

            enum CodingKeys: String, CodingKey {
                case sessionID = "session_id", version, generation, spanIDs = "span_ids"
            }
        }

        public let libraryID: UUID
        public let sessions: [Session]

        public init(libraryID: UUID, sessions: [Session]) {
            self.libraryID = libraryID; self.sessions = sessions
        }

        enum CodingKeys: String, CodingKey {
            case libraryID = "library_id", sessions
        }

        var isValid: Bool {
            !sessions.isEmpty && Set(sessions.map(\.sessionID)).count == sessions.count &&
                sessions.reduce(0, { $0 + $1.spanIDs.count }) <= 4_096 &&
                sessions.allSatisfy {
                    $0.version > 0 && $0.generation >= 0 && !$0.spanIDs.isEmpty &&
                        Set($0.spanIDs).count == $0.spanIDs.count
                }
        }
    }
    public let id: UUID
    public let name: String
    public let kind: Kind
    public let mediaType: String
    public let byteCount: Int
    public let data: Data?
    public let text: String?
    public let preview: Data?
    public let recording: RecordingReference?
    public let assetSHA256: String?
    public let durationSeconds: Double?
    public let presentation: String?

    public init(id: UUID = UUID(), name: String, kind: Kind, mediaType: String, byteCount: Int,
                data: Data? = nil, text: String? = nil, preview: Data? = nil, recording: RecordingReference? = nil,
                assetSHA256: String? = nil, durationSeconds: Double? = nil, presentation: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.mediaType = mediaType
        self.byteCount = byteCount; self.data = data; self.text = text; self.preview = preview
        self.recording = recording; self.assetSHA256 = assetSHA256
        self.durationSeconds = durationSeconds; self.presentation = presentation
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, mediaType, media_type, byteCount, byte_count, data, text, preview, recording
        case assetSHA256, asset_sha256, durationSeconds, duration_seconds, presentation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        kind = try container.decode(Kind.self, forKey: .kind)
        if let value = try container.decodeIfPresent(String.self, forKey: .mediaType) {
            mediaType = value
        } else {
            mediaType = try container.decode(String.self, forKey: .media_type)
        }
        if let value = try container.decodeIfPresent(Int.self, forKey: .byteCount) {
            byteCount = value
        } else {
            byteCount = try container.decode(Int.self, forKey: .byte_count)
        }
        data = try container.decodeIfPresent(Data.self, forKey: .data)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        preview = try container.decodeIfPresent(Data.self, forKey: .preview)
        recording = try container.decodeIfPresent(RecordingReference.self, forKey: .recording)
        if let value = try container.decodeIfPresent(String.self, forKey: .assetSHA256) {
            assetSHA256 = value
        } else {
            assetSHA256 = try container.decodeIfPresent(String.self, forKey: .asset_sha256)
        }
        if let value = try container.decodeIfPresent(Double.self, forKey: .durationSeconds) {
            durationSeconds = value
        } else {
            durationSeconds = try container.decodeIfPresent(Double.self, forKey: .duration_seconds)
        }
        presentation = try container.decodeIfPresent(String.self, forKey: .presentation)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(kind, forKey: .kind)
        try container.encode(mediaType, forKey: .mediaType)
        try container.encode(byteCount, forKey: .byteCount)
        try container.encodeIfPresent(data, forKey: .data)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encodeIfPresent(preview, forKey: .preview)
        try container.encodeIfPresent(recording, forKey: .recording)
        try container.encodeIfPresent(assetSHA256, forKey: .assetSHA256)
        try container.encodeIfPresent(durationSeconds, forKey: .durationSeconds)
        try container.encodeIfPresent(presentation, forKey: .presentation)
    }

    public static func validate(_ attachments: [Self]) throws {
        guard attachments.count <= Self.maxAttachmentCount, Set(attachments.map(\.id)).count == attachments.count,
              attachments.compactMap(\.recording).count <= 1 else { throw AttachmentError.invalid }
        var totalAttachmentBytes = 0
        for item in attachments {
            if let duration = item.durationSeconds {
                guard duration.isFinite, duration > 0, duration <= 86_400 else { throw AttachmentError.invalid }
            }
            guard !item.name.isEmpty, item.name.utf8.count <= 256,
                  !item.name.contains(where: { $0.isNewline || $0 == "\0" }),
                  (item.recording == nil ? item.byteCount > 0 : item.byteCount == 0),
                  (item.preview?.count ?? 0) <= 64_000 else { throw AttachmentError.invalid }
            if let recording = item.recording {
                guard item.kind == .document, item.data == nil, item.text == nil, item.preview == nil,
                      item.assetSHA256 == nil, recording.isValid else { throw AttachmentError.invalid }
                continue
            }
            if let sha = item.assetSHA256 {
                guard sha.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                      item.data == nil, item.text == nil,
                      item.byteCount <= Self.maxAttachmentBytes else { throw AttachmentError.invalid }
                if item.kind == .image {
                    guard Self.supportedImageMediaTypes.contains(item.mediaType.lowercased()) else {
                        throw AttachmentError.invalid
                    }
                }
                totalAttachmentBytes += item.byteCount
                guard totalAttachmentBytes <= Self.maxTotalAttachmentBytes else { throw AttachmentError.invalid }
                continue
            }
            switch item.kind {
            case .image:
                guard Self.supportedImageMediaTypes.contains(item.mediaType.lowercased()), let data = item.data,
                      !data.isEmpty, data.count <= Self.maxAttachmentBytes,
                      item.byteCount == data.count, item.text == nil else { throw AttachmentError.invalid }
                totalAttachmentBytes += data.count
                guard totalAttachmentBytes <= Self.maxTotalAttachmentBytes else { throw AttachmentError.invalid }
            case .document:
                if let text = item.text {
                    guard item.data == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          text.utf8.count <= 256_000 else { throw AttachmentError.invalid }
                    totalAttachmentBytes += text.utf8.count
                    guard totalAttachmentBytes <= Self.maxTotalAttachmentBytes else { throw AttachmentError.invalid }
                } else if let data = item.data {
                    guard !data.isEmpty, data.count <= Self.maxAttachmentBytes,
                          item.byteCount == data.count else { throw AttachmentError.invalid }
                    totalAttachmentBytes += data.count
                    guard totalAttachmentBytes <= Self.maxTotalAttachmentBytes else { throw AttachmentError.invalid }
                } else {
                    throw AttachmentError.invalid
                }
            }
        }
        guard attachments.reduce(0, { $0 + ($1.text?.utf8.count ?? 0) }) <= 256_000 else { throw AttachmentError.invalid }
    }

    public func withUploadedAsset(sha256: String) -> Self {
        Self(id: id, name: name, kind: kind, mediaType: mediaType, byteCount: byteCount,
             data: nil, text: text, preview: preview, recording: recording, assetSHA256: sha256,
             durationSeconds: durationSeconds, presentation: presentation)
    }

    public var needsRemotePayload: Bool {
        data == nil && text == nil && recording == nil && assetSHA256 != nil
    }

    public var isTextDocumentMediaType: Bool {
        guard kind == .document else { return false }
        let mime = mediaType.lowercased()
        if mime.hasPrefix("text/") || mime == "application/json" { return true }
        return isHTMLDocument || isMarkdownDocument
    }

    public func withResolvedPayload(_ rawData: Data) -> Self {
        if isTextDocumentMediaType, let decoded = String(data: rawData, encoding: .utf8) {
            return Self(id: id, name: name, kind: kind, mediaType: mediaType, byteCount: byteCount,
                        data: nil, text: decoded, preview: preview, recording: recording, assetSHA256: assetSHA256,
                        durationSeconds: durationSeconds, presentation: presentation)
        }
        return Self(id: id, name: name, kind: kind, mediaType: mediaType, byteCount: byteCount,
                    data: rawData, text: text, preview: preview, recording: recording, assetSHA256: assetSHA256,
                    durationSeconds: durationSeconds, presentation: presentation)
    }

    public var isVideoDocument: Bool {
        guard kind == .document else { return false }
        let mime = mediaType.lowercased()
        if mime.hasPrefix("video/") { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm"].contains(ext)
    }

    public var isHTMLDocument: Bool {
        guard kind == .document else { return false }
        let mime = mediaType.lowercased()
        if mime.contains("html") { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "html" || ext == "htm"
    }

    public var isImmersiveStory: Bool {
        guard isHTMLDocument else { return false }
        if presentation?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "story" {
            return true
        }
        guard let text else { return false }
        let headerPrefix = String(text.prefix(4_096)).lowercased()
        guard headerPrefix.contains("momo-presentation") else { return false }
        return headerPrefix.range(
            of: #"<meta\b[^>]*name\s*=\s*["']?momo-presentation["']?[^>]*content\s*=\s*["']?story["']?|<meta\b[^>]*content\s*=\s*["']?story["']?[^>]*name\s*=\s*["']?momo-presentation["']?"#,
            options: .regularExpression
        ) != nil
    }

    public var isMarkdownDocument: Bool {
        guard kind == .document else { return false }
        let mime = mediaType.lowercased()
        if mime.contains("markdown") { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "md" || ext == "markdown"
    }

    public var displayTitleWithoutExtension: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return name }
        let ext = (trimmed as NSString).pathExtension.lowercased()
        let known: Set<String> = [
            "html", "htm", "md", "markdown", "pdf", "txt", "csv", "tsv", "json",
            "docx", "xlsx", "pptx", "zip", "mp4", "mov", "m4v", "webm", "mp3", "m4a", "wav",
            "png", "jpg", "jpeg", "webp", "heic", "heif", "gif"
        ]
        guard known.contains(ext) else { return trimmed }
        let stem = (trimmed as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? trimmed : stem
    }

    public struct HTMLStageMeta: Equatable, Sendable, Encodable {
        public let badge: String?
        public let heading: String?
        public let summary: String?
        public let actions: [String]
    }

    /// Bounded header/body preview extraction (never scans full multi-MB HTML documents).
    public var htmlStageMeta: HTMLStageMeta? {
        guard isHTMLDocument else { return nil }
        guard let text else {
            return HTMLStageMeta(
                badge: isImmersiveStory ? (name.contains("周记") ? String(localized: "周记") : "STORY") : nil,
                heading: displayTitleWithoutExtension,
                summary: nil,
                actions: []
            )
        }
        let prefix = String(text.prefix(8_192))
        func firstMatch(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
                return nil
            }
            let ns = prefix as NSString
            let range = NSRange(location: 0, length: ns.length)
            guard let m = regex.firstMatch(in: prefix, options: [], range: range), m.numberOfRanges >= 2 else { return nil }
            let raw = ns.substring(with: m.range(at: 1))
            let cleaned = Self.stripHTMLTagsAndCollapse(raw)
            return cleaned.isEmpty ? nil : cleaned
        }
        func allMatches(_ pattern: String, limit: Int) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
                return []
            }
            let ns = prefix as NSString
            let matches = regex.matches(in: prefix, options: [], range: NSRange(location: 0, length: ns.length))
            var out: [String] = []
            for m in matches where m.numberOfRanges >= 2 {
                let cleaned = Self.stripHTMLTagsAndCollapse(ns.substring(with: m.range(at: 1)))
                if !cleaned.isEmpty, cleaned.count <= 24, !out.contains(cleaned) {
                    out.append(cleaned)
                    if out.count >= limit { break }
                }
            }
            return out
        }
        let title = firstMatch(#"<title\b[^>]*>(.*?)</title>"#)
        let heading = firstMatch(#"<h[12]\b[^>]*>(.*?)</h[12]>"#) ?? title ?? displayTitleWithoutExtension
        let summary = firstMatch(#"<p\b[^>]*>(.*?)</p>"#).map { String($0.prefix(120)) }
        let actions = allMatches(#"<button\b[^>]*>(.*?)</button>"#, limit: 2)
        return HTMLStageMeta(
            badge: isImmersiveStory ? (name.contains("周记") ? String(localized: "周记") : "STORY") : nil,
            heading: heading.isEmpty ? nil : String(heading.prefix(64)),
            summary: summary,
            actions: actions
        )
    }

    /// Bounded inline HTML payload for sandboxed live-window thumbnail rendering (<= 32 KiB).
    public var inlineHTMLPreviewSnippet: String? {
        guard isHTMLDocument, !isImmersiveStory, let text, text.utf8.count <= 32_768 else { return nil }
        return text
    }

    /// Bounded 2-line plain-text excerpt for Markdown / plain-text documents (never scans full multi-MB text).
    public var boundedSummaryExcerpt: String? {
        guard kind == .document, !isHTMLDocument, !isVideoDocument, let text else { return nil }
        let prefix = String(text.prefix(4_096))
        var lines: [String] = []
        var inCodeFence = false
        for rawLine in prefix.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                continue
            }
            if inCodeFence || trimmed.isEmpty { continue }
            if trimmed.hasPrefix("---") || trimmed.hasPrefix("===") || trimmed.hasPrefix("|") { continue }
            var cleaned = trimmed
            while cleaned.hasPrefix("#") || cleaned.hasPrefix(">") || cleaned.hasPrefix("-") || cleaned.hasPrefix("*") {
                if cleaned.hasPrefix("#") {
                    cleaned = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespaces)
                } else if cleaned.hasPrefix(">") {
                    cleaned = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespaces)
                } else if cleaned.hasPrefix("- ") || cleaned.hasPrefix("* ") {
                    cleaned = String(cleaned.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                } else {
                    break
                }
            }
            cleaned = cleaned
                .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"[*_`~]"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.count >= 4 {
                lines.append(cleaned)
                if lines.joined(separator: " ").count >= 150 { break }
            }
        }
        let joined = lines.joined(separator: " · ")
        guard !joined.isEmpty else { return nil }
        return String(joined.prefix(160))
    }

    private static func stripHTMLTagsAndCollapse(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func strippingRawPayload() -> Self {
        guard data != nil else { return self }
        return Self(id: id, name: name, kind: kind, mediaType: mediaType, byteCount: byteCount,
                    data: nil, text: text, preview: preview, recording: recording, assetSHA256: assetSHA256,
                    durationSeconds: durationSeconds, presentation: presentation)
    }
}

public enum AttachmentError: Error { case invalid }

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
    public static let supportedImageMediaTypes: Set<String> = ["image/jpeg", "image/png", "image/webp", "image/heic", "image/heif", "image/gif"]

    public enum Kind: String, Codable, Sendable { case image, document }
    public struct RecordingReference: Codable, Equatable, Sendable {
        public struct Session: Codable, Equatable, Sendable {
            public let sessionID: UUID, version: Int64, generation: Int64, spanIDs: [UUID]
            public init(sessionID: UUID, version: Int64, generation: Int64, spanIDs: [UUID]) {
                self.sessionID = sessionID; self.version = version; self.generation = generation; self.spanIDs = spanIDs
            }
            enum CodingKeys: String, CodingKey { case sessionID = "session_id", version, generation, spanIDs = "span_ids" }
        }
        public let libraryID: UUID, sessions: [Session]
        public init(libraryID: UUID, sessions: [Session]) { self.libraryID = libraryID; self.sessions = sessions }
        enum CodingKeys: String, CodingKey { case libraryID = "library_id", sessions }
        var isValid: Bool {
            !sessions.isEmpty && Set(sessions.map(\.sessionID)).count == sessions.count &&
                sessions.reduce(0) { $0 + $1.spanIDs.count } <= 4_096 &&
                sessions.allSatisfy { $0.version > 0 && $0.generation >= 0 && !$0.spanIDs.isEmpty && Set($0.spanIDs).count == $0.spanIDs.count }
        }
    }
    public struct HTMLStageMeta: Equatable, Sendable, Encodable {
        public let badge: String?, heading: String?, summary: String?, actions: [String]
    }

    public let id: UUID, name: String, kind: Kind, mediaType: String, byteCount: Int
    public let data: Data?, text: String?, preview: Data?, recording: RecordingReference?
    public let assetSHA256: String?, durationSeconds: Double?, presentation: String?

    public init(id: UUID = UUID(), name: String, kind: Kind, mediaType: String, byteCount: Int,
                data: Data? = nil, text: String? = nil, preview: Data? = nil, recording: RecordingReference? = nil,
                assetSHA256: String? = nil, durationSeconds: Double? = nil, presentation: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.mediaType = mediaType; self.byteCount = byteCount
        self.data = data; self.text = text; self.preview = preview; self.recording = recording
        self.assetSHA256 = assetSHA256; self.durationSeconds = durationSeconds; self.presentation = presentation
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, mediaType, media_type, byteCount, byte_count, data, text, preview, recording
        case assetSHA256, asset_sha256, durationSeconds, duration_seconds, presentation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id); name = try c.decode(String.self, forKey: .name); kind = try c.decode(Kind.self, forKey: .kind)
        mediaType = try c.decodeIfPresent(String.self, forKey: .mediaType) ?? c.decode(String.self, forKey: .media_type)
        byteCount = try c.decodeIfPresent(Int.self, forKey: .byteCount) ?? c.decode(Int.self, forKey: .byte_count)
        data = try c.decodeIfPresent(Data.self, forKey: .data); text = try c.decodeIfPresent(String.self, forKey: .text)
        preview = try c.decodeIfPresent(Data.self, forKey: .preview); recording = try c.decodeIfPresent(RecordingReference.self, forKey: .recording)
        assetSHA256 = try c.decodeIfPresent(String.self, forKey: .assetSHA256) ?? c.decodeIfPresent(String.self, forKey: .asset_sha256)
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? c.decodeIfPresent(Double.self, forKey: .duration_seconds)
        presentation = try c.decodeIfPresent(String.self, forKey: .presentation)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name); try c.encode(kind, forKey: .kind)
        try c.encode(mediaType, forKey: .mediaType); try c.encode(byteCount, forKey: .byteCount)
        try c.encodeIfPresent(data, forKey: .data); try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(preview, forKey: .preview); try c.encodeIfPresent(recording, forKey: .recording)
        try c.encodeIfPresent(assetSHA256, forKey: .assetSHA256); try c.encodeIfPresent(durationSeconds, forKey: .durationSeconds)
        try c.encodeIfPresent(presentation, forKey: .presentation)
    }

    public static func validate(_ attachments: [Self]) throws {
        guard attachments.count <= maxAttachmentCount, Set(attachments.map(\.id)).count == attachments.count,
              attachments.compactMap(\.recording).count <= 1 else { throw AttachmentError.invalid }
        var totalBytes = 0
        for item in attachments {
            if let d = item.durationSeconds { guard d.isFinite, d > 0, d <= 86_400 else { throw AttachmentError.invalid } }
            guard !item.name.isEmpty, item.name.utf8.count <= 256, !item.name.contains(where: { $0.isNewline || $0 == "\0" }),
                  (item.recording == nil ? item.byteCount > 0 : item.byteCount == 0), (item.preview?.count ?? 0) <= 64_000 else {
                throw AttachmentError.invalid
            }
            if let rec = item.recording {
                guard item.kind == .document, item.data == nil, item.text == nil, item.preview == nil, item.assetSHA256 == nil, rec.isValid else {
                    throw AttachmentError.invalid
                }
                continue
            }
            if let sha = item.assetSHA256 {
                guard sha.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil, item.data == nil, item.text == nil,
                      item.byteCount <= maxAttachmentBytes,
                      item.kind != .image || supportedImageMediaTypes.contains(item.mediaType.lowercased()) else { throw AttachmentError.invalid }
                totalBytes += item.byteCount
            } else if item.kind == .image {
                guard supportedImageMediaTypes.contains(item.mediaType.lowercased()), let d = item.data, !d.isEmpty,
                      d.count <= maxAttachmentBytes, item.byteCount == d.count, item.text == nil else { throw AttachmentError.invalid }
                totalBytes += d.count
            } else if let text = item.text {
                guard item.data == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 256_000 else {
                    throw AttachmentError.invalid
                }
                totalBytes += text.utf8.count
            } else if let d = item.data {
                guard !d.isEmpty, d.count <= maxAttachmentBytes, item.byteCount == d.count else { throw AttachmentError.invalid }
                totalBytes += d.count
            } else {
                throw AttachmentError.invalid
            }
            guard totalBytes <= maxTotalAttachmentBytes else { throw AttachmentError.invalid }
        }
        guard attachments.reduce(0, { $0 + ($1.text?.utf8.count ?? 0) }) <= 256_000 else { throw AttachmentError.invalid }
    }

    private func copying(data: Data?? = nil, text: String?? = nil, assetSHA256: String?? = nil) -> Self {
        Self(id: id, name: name, kind: kind, mediaType: mediaType, byteCount: byteCount,
             data: data ?? self.data, text: text ?? self.text, preview: preview, recording: recording,
             assetSHA256: assetSHA256 ?? self.assetSHA256, durationSeconds: durationSeconds, presentation: presentation)
    }

    public func withUploadedAsset(sha256: String) -> Self { copying(data: .some(nil), assetSHA256: .some(sha256)) }
    func strippingRawPayload() -> Self { data == nil ? self : copying(data: .some(nil)) }
    public func withResolvedPayload(_ rawData: Data) -> Self {
        if isTextDocumentMediaType, let decoded = String(data: rawData, encoding: .utf8) { return copying(data: .some(nil), text: .some(decoded)) }
        return copying(data: .some(rawData))
    }

    public var needsRemotePayload: Bool { data == nil && text == nil && recording == nil && assetSHA256 != nil }
    private var fileExt: String { (name as NSString).pathExtension.lowercased() }
    public var isVideoDocument: Bool { kind == .document && (mediaType.lowercased().hasPrefix("video/") || ["mp4", "mov", "m4v", "webm"].contains(fileExt)) }
    public var isHTMLDocument: Bool { kind == .document && (mediaType.lowercased().contains("html") || fileExt == "html" || fileExt == "htm") }
    public var isMarkdownDocument: Bool { kind == .document && (mediaType.lowercased().contains("markdown") || fileExt == "md" || fileExt == "markdown") }
    public var isTextDocumentMediaType: Bool {
        kind == .document && (mediaType.lowercased().hasPrefix("text/") || mediaType.lowercased() == "application/json" || isHTMLDocument || isMarkdownDocument)
    }

    public var isImmersiveStory: Bool {
        guard isHTMLDocument else { return false }
        if presentation?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "story" { return true }
        guard let text else { return false }
        let header = String(text.prefix(4_096)).lowercased()
        guard header.contains("momo-presentation") else { return false }
        return header.range(of: #"<meta\b[^>]*name\s*=\s*["']?momo-presentation["']?[^>]*content\s*=\s*["']?story["']?|<meta\b[^>]*content\s*=\s*["']?story["']?[^>]*name\s*=\s*["']?momo-presentation["']?"#, options: .regularExpression) != nil
    }

    private static let knownExtensions: Set<String> = [
        "html", "htm", "md", "markdown", "pdf", "txt", "csv", "tsv", "json", "docx", "xlsx", "pptx",
        "zip", "mp4", "mov", "m4v", "webm", "mp3", "m4a", "wav", "png", "jpg", "jpeg", "webp", "heic", "heif", "gif"
    ]
    public var displayTitleWithoutExtension: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Self.knownExtensions.contains((trimmed as NSString).pathExtension.lowercased()) else { return trimmed.isEmpty ? name : trimmed }
        let stem = (trimmed as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? trimmed : stem
    }

    public var htmlStageMeta: HTMLStageMeta? {
        guard isHTMLDocument else { return nil }
        let badge = isImmersiveStory ? (name.contains("周记") ? String(localized: "周记") : "STORY") : nil
        guard let text else { return HTMLStageMeta(badge: badge, heading: displayTitleWithoutExtension, summary: nil, actions: []) }
        let prefix = String(text.prefix(8_192)), ns = prefix as NSString, full = NSRange(location: 0, length: ns.length)
        func matches(_ pattern: String, limit: Int, maxLen: Int? = nil) -> [String] {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
            var out: [String] = []
            for m in rx.matches(in: prefix, range: full) where m.numberOfRanges >= 2 {
                let s = Self.stripHTML(ns.substring(with: m.range(at: 1)))
                if !s.isEmpty, maxLen.map({ s.count <= $0 }) ?? true, !out.contains(s) {
                    out.append(s); if out.count >= limit { break }
                }
            }
            return out
        }
        let heading = matches(#"<h[12]\b[^>]*>(.*?)</h[12]>"#, limit: 1).first
            ?? matches(#"<title\b[^>]*>(.*?)</title>"#, limit: 1).first ?? displayTitleWithoutExtension
        return HTMLStageMeta(badge: badge, heading: heading.isEmpty ? nil : String(heading.prefix(64)),
                             summary: matches(#"<p\b[^>]*>(.*?)</p>"#, limit: 1).first.map { String($0.prefix(120)) },
                             actions: matches(#"<button\b[^>]*>(.*?)</button>"#, limit: 2, maxLen: 24))
    }

    public var inlineHTMLPreviewSnippet: String? {
        (isHTMLDocument && !isImmersiveStory && (text?.utf8.count ?? Int.max) <= 32_768) ? text : nil
    }

    public var boundedSummaryExcerpt: String? {
        guard kind == .document, !isHTMLDocument, !isVideoDocument, let text else { return nil }
        var lines: [String] = [], inFence = false
        for raw in String(text.prefix(4_096)).split(separator: "\n", omittingEmptySubsequences: false) {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("```") || t.hasPrefix("~~~") { inFence.toggle(); continue }
            if inFence || t.isEmpty || t.hasPrefix("---") || t.hasPrefix("===") || t.hasPrefix("|") { continue }
            var s = t
            while true {
                if s.hasPrefix("#") || s.hasPrefix(">") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces) }
                else if s.hasPrefix("- ") || s.hasPrefix("* ") { s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
                else { break }
            }
            s = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"[*_`~]"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
            if s.count >= 4 { lines.append(s); if lines.joined(separator: " ").count >= 150 { break } }
        }
        let joined = lines.joined(separator: " · ")
        return joined.isEmpty ? nil : String(joined.prefix(160))
    }

    private static func stripHTML(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum AttachmentError: Error { case invalid }

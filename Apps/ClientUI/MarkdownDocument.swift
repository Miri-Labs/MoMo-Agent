import Foundation

/// Foundation owns Markdown syntax; this value only maps its block semantics to reading layout.
struct MarkdownDocument {
    struct Block: Identifiable {
        let id: Int
        let text: AttributedString
        let headingLevel: Int?
        let listDepth: Int
        let listMarker: String?
        let isQuote: Bool
        let isCode: Bool

        var plainText: String { String(text.characters) }
    }

    let blocks: [Block]

    private final class CachedDocumentBox: NSObject {
        let markdown: String
        let result: Result<MarkdownDocument, Error>
        init(markdown: String, result: Result<MarkdownDocument, Error>) {
            self.markdown = markdown
            self.result = result
        }
    }

    private final class CachedPreviewBox: NSObject {
        let markdown: String
        let limit: Int
        let preview: String
        init(markdown: String, limit: Int, preview: String) {
            self.markdown = markdown
            self.limit = limit
            self.preview = preview
        }
    }

    struct SummaryDigest: Equatable, Sendable {
        let title: String?
        let lead: String
    }

    private final class CachedDigestBox: NSObject {
        let markdown: String
        let limit: Int
        let digest: SummaryDigest
        init(markdown: String, limit: Int, digest: SummaryDigest) {
            self.markdown = markdown
            self.limit = limit
            self.digest = digest
        }
    }

    private nonisolated(unsafe) static let documentCache: NSCache<NSString, CachedDocumentBox> = {
        let cache = NSCache<NSString, CachedDocumentBox>()
        cache.countLimit = 512
        return cache
    }()

    private nonisolated(unsafe) static let previewCache: NSCache<NSString, CachedPreviewBox> = {
        let cache = NSCache<NSString, CachedPreviewBox>()
        cache.countLimit = 1024
        return cache
    }()

    private nonisolated(unsafe) static let digestCache: NSCache<NSString, CachedDigestBox> = {
        let cache = NSCache<NSString, CachedDigestBox>()
        cache.countLimit = 1024
        return cache
    }()

    private static func fastKey(for markdown: String, extra: Int = 0) -> NSString {
        var hasher = Hasher()
        hasher.combine(extra)
        hasher.combine(markdown.utf8.count)
        hasher.combine(markdown)
        return "\(markdown.utf8.count):\(extra):\(hasher.finalize())" as NSString
    }

    static func cached(_ markdown: String) -> Result<MarkdownDocument, Error> {
        let key = fastKey(for: markdown)
        if let hit = documentCache.object(forKey: key), hit.markdown == markdown {
            return hit.result
        }
        let parsed = Result { try MarkdownDocument(markdown) }
        documentCache.setObject(CachedDocumentBox(markdown: markdown, result: parsed), forKey: key)
        return parsed
    }

    static func plainTextPreview(_ markdown: String, limit: Int = 256) -> String {
        let cacheKey = fastKey(for: markdown, extra: limit)
        if let hit = previewCache.object(forKey: cacheKey), hit.limit == limit, hit.markdown == markdown {
            return hit.preview
        }
        let plain: String
        if case .success(let document) = cached(markdown), !document.blocks.isEmpty {
            plain = document.blocks.map(\.plainText).joined(separator: "  ")
        } else {
            plain = markdown
        }
        let formatted = String(plain.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(limit))
        previewCache.setObject(CachedPreviewBox(markdown: markdown, limit: limit, preview: formatted), forKey: cacheKey)
        return formatted
    }

    /// Parses structured recording summaries (`## <Topic Title>` + lead paragraph + optional `###` lists)
    /// into a clean `(title, lead)` pair for daily timeline cards without flattening headings into prose.
    static func summaryDigest(_ markdown: String, leadLimit: Int = 220) -> SummaryDigest {
        let cacheKey = fastKey(for: markdown, extra: leadLimit)
        if let hit = digestCache.object(forKey: cacheKey), hit.limit == leadLimit, hit.markdown == markdown {
            return hit.digest
        }

        let sectionHeadings: Set<String> = ["总结", "要点", "决定", "待办", "主要要点", "主要内容要点"]
        func cleanTitle(_ raw: String) -> String {
            var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if (value.hasPrefix("「") && value.hasSuffix("」"))
                || (value.hasPrefix("《") && value.hasSuffix("》"))
                || (value.hasPrefix("\"") && value.hasSuffix("\"")) {
                value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            while value.hasSuffix("。") || value.hasSuffix(".") {
                value.removeLast()
            }
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func cleanBody(_ raw: String) -> String {
            String(
                raw.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(leadLimit)
            )
        }

        let digest: SummaryDigest
        if case .success(let document) = cached(markdown), !document.blocks.isEmpty {
            let nonEmptyBlocks = document.blocks.filter {
                !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if let first = nonEmptyBlocks.first,
               let level = first.headingLevel,
               level <= 2 {
                let candidateTitle = cleanTitle(first.plainText)
                let resolvedTitle = sectionHeadings.contains(candidateTitle) || candidateTitle.isEmpty ? nil : candidateTitle
                let remaining = nonEmptyBlocks.dropFirst()
                // Prefer a regular paragraph strictly before the first ### section heading;
                // otherwise fall back to the first non-heading block (e.g., first bullet point).
                let introBlocks = remaining.prefix { ($0.headingLevel ?? 0) < 3 }
                let leadParagraph = introBlocks.first { $0.headingLevel == nil && $0.listDepth == 0 }
                let fallbackBlock = remaining.first { block in
                    block.headingLevel == nil
                        && !sectionHeadings.contains(block.plainText.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                let leadText = (leadParagraph ?? fallbackBlock).map { cleanBody($0.plainText) } ?? ""
                digest = SummaryDigest(title: resolvedTitle, lead: leadText)
            } else {
                // Legacy or plain-text summary without a leading #/## heading:
                // always derive from parsed AST blocks so raw Markdown markers (###, **, - ) never leak.
                let contentBlocks = nonEmptyBlocks.filter { block in
                    let trimmed = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                    return block.headingLevel == nil && !trimmed.isEmpty && !sectionHeadings.contains(trimmed)
                }
                if contentBlocks.count >= 2,
                   let first = contentBlocks.first,
                   first.listDepth == 0,
                   !first.isQuote,
                   !first.isCode {
                    let firstText = first.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isStandaloneTitleLine = firstText.count <= 32
                        && !firstText.contains("。")
                        && !firstText.contains("！")
                        && !firstText.contains("？")
                        && !firstText.hasSuffix(".")
                    if isStandaloneTitleLine {
                        let rest = contentBlocks.dropFirst().map(\.plainText).joined(separator: " · ")
                        digest = SummaryDigest(title: cleanTitle(firstText), lead: cleanBody(rest))
                    } else {
                        let plain = contentBlocks.map(\.plainText).joined(separator: " ")
                        digest = SummaryDigest(title: nil, lead: cleanBody(plain))
                    }
                } else {
                    let plain = contentBlocks.map(\.plainText).joined(separator: " ")
                    digest = SummaryDigest(title: nil, lead: cleanBody(plain))
                }
            }
        } else {
            digest = SummaryDigest(title: nil, lead: cleanBody(markdown))
        }

        digestCache.setObject(CachedDigestBox(markdown: markdown, limit: leadLimit, digest: digest), forKey: cacheKey)
        return digest
    }

    init(_ markdown: String) throws {
        let attributed = try AttributedString(markdown: markdown,
            options: .init(interpretedSyntax: .full, failurePolicy: .throwError))
        var result: [Block] = []
        var seenListItems = Set<Int>()
        // Slicing by this attribute keeps inline emphasis and links in the same paragraph.
        for (intent, range) in attributed.runs[\.presentationIntent] {
            let components = intent?.components ?? []
            var heading: Int?
            var listDepth = 0
            var item: PresentationIntent.IntentType?
            var ordered = false
            var foundNearestList = false
            var quote = false
            var code = false
            for component in components {
                switch component.kind {
                case .header(let level): heading = level
                case .listItem: if item == nil { item = component }
                case .orderedList, .unorderedList:
                    listDepth += 1
                    if !foundNearestList {
                        ordered = component.kind == .orderedList
                        foundNearestList = true
                    }
                case .blockQuote: quote = true
                case .codeBlock: code = true
                default: break
                }
            }
            var marker: String?
            if let item, seenListItems.insert(item.identity).inserted,
               case .listItem(let ordinal) = item.kind {
                marker = ordered ? "\(ordinal)." : "•"
            }
            result.append(Block(id: components.first?.identity ?? -(result.count + 1),
                text: AttributedString(attributed[range]), headingLevel: heading,
                listDepth: listDepth, listMarker: marker, isQuote: quote, isCode: code))
        }
        blocks = result
    }
}

import Foundation

/// Pure, Foundation-only snapshot powering the iOS Memory tab's v2 overview cards
/// (real category counts + top highlight chips).
public struct MemoryOverviewSnapshot: Equatable, Sendable {
    public struct CategoryCard: Identifiable, Equatable, Sendable {
        public enum Kind: String, Equatable, Sendable {
            case projects, people, life, topics, journal, core, custom
        }

        public struct Chip: Identifiable, Equatable, Sendable {
            public let id: String
            public let label: String
            public let fullTitle: String
            public let excerpt: String
            public let dateBadge: String?

            public init(id: String, label: String, fullTitle: String, excerpt: String, dateBadge: String?) {
                self.id = id; self.label = label; self.fullTitle = fullTitle; self.excerpt = excerpt; self.dateBadge = dateBadge
            }
        }

        public let id: String
        public let kind: Kind
        public let rawFolderSegment: String
        public let totalCount: Int
        public let chips: [Chip]
        public var visualTone: MemoryCategoryVisualTone { MemoryCategoryVisualTone.tone(for: kind) }

        public init(id: String, kind: Kind, rawFolderSegment: String, totalCount: Int, chips: [Chip]) {
            self.id = id; self.kind = kind; self.rawFolderSegment = rawFolderSegment; self.totalCount = totalCount; self.chips = chips
        }
    }

    public struct SanitizedExcerpt: Equatable, Sendable {
        public let text: String
        public let extractedDateBadge: String?
        public init(text: String, extractedDateBadge: String?) { self.text = text; self.extractedDateBadge = extractedDateBadge }
    }

    public let categories: [CategoryCard]
    public init(categories: [CategoryCard]) { self.categories = categories }
    public static let empty = MemoryOverviewSnapshot(categories: [])

    public static func build(
        from memories: [ContextMemory],
        referenceDate: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent,
        maxOverviewCategories: Int = 4,
        maxChipsPerCategory: Int = 4,
        pathTitles: [String: String]? = nil
    ) -> MemoryOverviewSnapshot {
        let active = memories.filter { $0.status != "forgotten" && $0.kind != "briefing" }
        guard !active.isEmpty else { return .empty }
        let endDay = calendar.startOfDay(for: referenceDate)

        var byNormalizedPath: [String: String] = [:], byPathWithoutExt: [String: String] = [:], byUniqueBasename: [String: String?] = [:]
        for item in active {
            guard let rawPath = item.path?.trimmingCharacters(in: CharacterSet(charactersIn: "/")), !rawPath.isEmpty else { continue }
            let lower = rawPath.lowercased()
            byNormalizedPath[lower] = item.id
            let noExt = lower.hasSuffix(".md") ? String(lower.dropLast(3)) : lower
            byPathWithoutExt[noExt] = item.id
            let base = (noExt as NSString).lastPathComponent
            if !base.isEmpty {
                if byUniqueBasename[base] == nil { byUniqueBasename[base] = item.id }
                else if byUniqueBasename[base] != item.id { byUniqueBasename[base] = .some(nil) }
            }
        }

        struct AnalyzedItem {
            let memory: ContextMemory, rootSegment: String?, categoryKind: CategoryCard.Kind?
            let fullTitle: String, chipLabel: String, excerpt: String, dateBadge: String?
            let isIndexDocument: Bool
            var activityDays: Set<Date>
        }

        var analyzedByID: [String: AnalyzedItem] = [:], analyzedOrder: [String] = []
        analyzedByID.reserveCapacity(active.count); analyzedOrder.reserveCapacity(active.count)
        for memory in active {
            let rootSegment = rootFolderSegment(for: memory)
            let kind = rootSegment.map(categoryKind(forRootSegment:))
            let summary = summarize(memory: memory, categoryKind: kind, endDay: endDay, calendar: calendar)
            var days = extractActivityDays(for: memory, endDay: endDay, calendar: calendar)
            if let badge = summary.dateBadge, let badgeDay = parseFlexibleDate(badge, endDay: endDay, calendar: calendar) {
                days.insert(badgeDay)
            }
            let fileName = (memory.path as NSString?)?.lastPathComponent.lowercased() ?? ""
            let isIndex = fileName == "overview.md" || fileName == "index.md" || fileName == "readme.md"
            if analyzedByID[memory.id] == nil { analyzedOrder.append(memory.id) }
            analyzedByID[memory.id] = AnalyzedItem(
                memory: memory, rootSegment: rootSegment, categoryKind: kind,
                fullTitle: summary.fullTitle, chipLabel: summary.chipLabel, excerpt: summary.excerpt,
                dateBadge: summary.dateBadge, isIndexDocument: isIndex, activityDays: days
            )
        }

        // Propagate real activity days from dated journal notebooks to the notebooks they reference.
        for id in analyzedOrder {
            guard let item = analyzedByID[id], item.categoryKind == .journal,
                  let journalDay = primaryJournalDate(for: item.memory, calendar: calendar), journalDay <= endDay else { continue }
            for ref in extractLinkedPaths(from: item.memory.text) {
                let normalized = ref.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
                let noExt = normalized.hasSuffix(".md") ? String(normalized.dropLast(3)) : normalized
                let targetID = byNormalizedPath[normalized] ?? byPathWithoutExt[noExt] ?? (!noExt.contains("/") ? (byUniqueBasename[noExt] ?? nil) : nil)
                if let targetID, targetID != id { analyzedByID[targetID]?.activityDays.insert(journalDay) }
            }
        }

        var rootItemCount = 0
        var folderBuckets: [String: (rawSegment: String, kind: CategoryCard.Kind, ids: [String])] = [:]
        for id in analyzedOrder {
            guard let item = analyzedByID[id] else { continue }
            guard let seg = item.rootSegment, let kind = item.categoryKind else { rootItemCount += 1; continue }
            let key = seg.lowercased()
            if var existing = folderBuckets[key] { existing.ids.append(id); folderBuckets[key] = existing }
            else { folderBuckets[key] = (seg, kind, [id]) }
        }

        let isSingleFlatCoreOnly = rootItemCount == 0 && folderBuckets.count == 1 && folderBuckets["core"] != nil
        guard !isSingleFlatCoreOnly && maxOverviewCategories > 0 else { return .empty }

        let sortedBuckets = folderBuckets.values.sorted { lhs, rhs in
            let lr = overviewCategoryRank(lhs.kind), rr = overviewCategoryRank(rhs.kind)
            return lr != rr ? lr < rr : lhs.rawSegment.localizedStandardCompare(rhs.rawSegment) == .orderedAscending
        }
        let primaryBuckets = sortedBuckets.filter { $0.kind != .journal && $0.kind != .core }
        let chosenBuckets = Array((primaryBuckets.isEmpty ? sortedBuckets : primaryBuckets).prefix(maxOverviewCategories))
        let resolvedPathTitles = pathTitles ?? buildPathTitleMap(from: active)

        let categories = chosenBuckets.map { bucket in
            let bucketItems = bucket.ids.compactMap { analyzedByID[$0] }
            let hasNonIndex = bucketItems.contains { !$0.isIndexDocument }
            let ranked = bucketItems.sorted { lhs, rhs in
                if hasNonIndex && lhs.isIndexDocument != rhs.isIndexDocument { return !lhs.isIndexDocument }
                let lLast = lhs.activityDays.max(), rLast = rhs.activityDays.max()
                if lLast != rLast {
                    if let l = lLast, let r = rLast { return l > r }
                    return lLast != nil
                }
                if lhs.activityDays.count != rhs.activityDays.count { return lhs.activityDays.count > rhs.activityDays.count }
                let order = lhs.fullTitle.localizedStandardCompare(rhs.fullTitle)
                return order != .orderedSame ? order == .orderedAscending : lhs.memory.id < rhs.memory.id
            }
            let chips = ranked.prefix(max(0, maxChipsPerCategory)).map { item in
                let sanitized = sanitizeExcerpt(item.excerpt, pathTitles: resolvedPathTitles)
                return CategoryCard.Chip(
                    id: item.memory.id, label: item.chipLabel, fullTitle: item.fullTitle,
                    excerpt: sanitized.text, dateBadge: item.dateBadge ?? sanitized.extractedDateBadge
                )
            }
            return CategoryCard(id: bucket.rawSegment, kind: bucket.kind, rawFolderSegment: bucket.rawSegment,
                                totalCount: bucketItems.count, chips: chips)
        }
        return MemoryOverviewSnapshot(categories: categories)
    }

    // MARK: - Classification & Ordering Helpers

    public static func rootFolderSegment(for memory: ContextMemory) -> String? {
        if memory.kind == "memory" || memory.kind == "user" { return "core" }
        if let rawPath = memory.path?.trimmingCharacters(in: CharacterSet(charactersIn: "/")), !rawPath.isEmpty {
            let parts = rawPath.split(separator: "/").map(String.init)
            return parts.count <= 1 ? nil : parts[0]
        }
        switch memory.kind {
        case "briefing", "note": return nil
        case "project": return "projects"
        case "journal": return "journal"
        case "person": return "people"
        case "topic": return "topics"
        default: return "core"
        }
    }

    public static func categoryKind(forRootSegment raw: String) -> CategoryCard.Kind {
        switch raw.lowercased() {
        case "projects", "project": return .projects
        case "people", "person": return .people
        case "life": return .life
        case "topics", "topic": return .topics
        case "journal", "journals": return .journal
        case "core": return .core
        default: return .custom
        }
    }

    private static func overviewCategoryRank(_ kind: CategoryCard.Kind) -> Int {
        switch kind {
        case .projects: 0; case .people: 1; case .life: 2; case .topics: 3
        case .custom: 4; case .journal: 5; case .core: 6
        }
    }

    // MARK: - Regexes & Date Extraction

    private static func rx(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }
    private static let isoDateRegex = rx(#"(?<![0-9])(20\d{2})-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])(?![0-9])"#)
    private static let stampRegex = rx(#"^(\d{4}-\d{2}-\d{2}|\d{1,2}/\d{1,2}(?:[–—-]\d{1,2})?)\s*(?:录音\s*)?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?:\s+v\d+(?:[–—-]\d+)?)?\s*(?:[（(][^）)]*[）)])?\s*[：:]?\s*"#)
    private static let boldHeaderRegex = rx(#"^\*\*【?([^】*]+)】?\*\*\s*(?:[（(](\d{4}-\d{2}-\d{2}|\d{1,2}/\d{1,2}(?:[–—-]\d{1,2})?)[）)])?\s*[：:]\s*"#)
    private static let sourceLinkRegex = rx(#"\[([^\]]+)\]\(momoagent://source/[^)]+\)"#)
    private static let markdownLinkRegex = rx(#"\[([^\]]+)\]\(https?://[^)]+\)"#)
    private static let wikiLinkRegex = rx(#"\[\[([^\]\n]+)\]\]"#)
    private static let notebookRefRegex = rx(#"`((?:[\p{L}\p{N}_.-]+/)+[\p{L}\p{N}_.-]+\.md)`"#, [.caseInsensitive])
    private static let uuidRegex = rx(#"(?:录音\s*)?(?<!/)[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?:\s+v\d+(?:[–—-]\d+)?)?"#)
    private static let multiSpaceRegex = rx(#"\s{2,}"#)
    private static let leadingExcerptDateRegex = rx(#"^(?:(\d{4})-(\d{2})-(\d{2})|(\d{1,2})/(\d{1,2}))\s*(?:[：:\-—–]|(?=\s))\s*"#)
    private static let leadingMarkdownPathPrefixRegex = rx(#"^`?(?:[\p{L}\p{N}_.-]+/)+[\p{L}\p{N}_.-]+\.md`?\s*[：:]\s*"#, [.caseInsensitive])
    private static let parentheticalPathRefRegex = rx(#"[（(]\s*(?:详见|参见|见|参考|来源|see)?\s*`?(?:(?:[\p{L}\p{N}_.-]+/)+[\p{L}\p{N}_.-]+\.md|BRIEFING\.md|MEMORY\.md|USER\.md|PROACTIVE_PREFERENCES\.md|LEARNINGS\.md)`?(?:\s*[、,，]\s*`?(?:(?:[\p{L}\p{N}_.-]+/)+[\p{L}\p{N}_.-]+\.md)`?)*\s*[）)]"#, [.caseInsensitive])
    private static let inlineMarkdownPathRegex = rx(#"`?((?:[\p{L}\p{N}_.-]+/)+[\p{L}\p{N}_.-]+\.md|BRIEFING\.md|MEMORY\.md|USER\.md|PROACTIVE_PREFERENCES\.md|LEARNINGS\.md)`?"#, [.caseInsensitive])
    private static let trailingSeeClauseRegex = rx(#"(?:[。；;，,]\s*)?(?:详见|参见|见)\s*$"#)
    private static let cjkSpaceBeforeOpenQuoteRegex = rx(#"(?<=[\p{Han}])\s+「"#)
    private static let cjkSpaceAfterCloseQuoteRegex = rx(#"」\s+(?=[\p{Han}])"#)

    private static var coreNotebookDisplayTitles: [String: String] {
        [
            "user.md": String(localized: "用户档案"),
            "memory.md": String(localized: "长期记忆"),
            "briefing.md": String(localized: "今日简报"),
            "learnings.md": String(localized: "已验证的协作纠偏"),
            "proactive_preferences.md": String(localized: "主动提醒偏好"),
        ]
    }

    private static func validatedDate(year y: Int, month m: Int, day d: Int, calendar: Calendar) -> Date? {
        guard let date = calendar.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        let v = calendar.dateComponents([.year, .month, .day], from: date)
        return (v.year == y && v.month == m && v.day == d) ? calendar.startOfDay(for: date) : nil
    }

    private static func extractActivityDays(for memory: ContextMemory, endDay: Date, calendar: Calendar) -> Set<Date> {
        var days: Set<Date> = []
        for ev in memory.evidence {
            if let ts = ev.recordedAt, ts.isFinite {
                let day = calendar.startOfDay(for: Date(timeIntervalSince1970: ts))
                if day <= endDay { days.insert(day) }
            }
        }
        if let path = memory.path {
            for d in extractValidatedISODates(in: path, calendar: calendar) where d.date <= endDay { days.insert(d.date) }
        }
        for d in extractValidatedISODates(in: memory.text, calendar: calendar) where d.date <= endDay { days.insert(d.date) }
        return days
    }

    private static func primaryJournalDate(for memory: ContextMemory, calendar: Calendar) -> Date? {
        if let path = memory.path, let first = extractValidatedISODates(in: path, calendar: calendar).first?.date { return first }
        let firstLine = memory.text.components(separatedBy: .newlines).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        return extractValidatedISODates(in: firstLine, calendar: calendar).first?.date
    }

    private static func extractValidatedISODates(in text: String, calendar: Calendar) -> [(date: Date, iso: String)] {
        guard let regex = isoDateRegex, !text.isEmpty else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard m.numberOfRanges == 4,
                  let y = Int(ns.substring(with: m.range(at: 1))),
                  let mo = Int(ns.substring(with: m.range(at: 2))),
                  let d = Int(ns.substring(with: m.range(at: 3))),
                  let date = validatedDate(year: y, month: mo, day: d, calendar: calendar) else { return nil }
            return (date, ns.substring(with: m.range))
        }
    }

    private static func extractPastOrTodayISOStrings(in text: String, endDay: Date, calendar: Calendar) -> [String] {
        extractValidatedISODates(in: text, calendar: calendar).filter { $0.date <= endDay }.map(\.iso)
    }

    private static func parseFlexibleDate(_ raw: String, endDay: Date, calendar: Calendar) -> Date? {
        if let exact = extractValidatedISODates(in: raw, calendar: calendar).first?.date { return exact <= endDay ? exact : nil }
        let parts = raw.split(separator: "/")
        guard parts.count >= 2, let m = Int(parts[0]), (1...12).contains(m),
              let d = Int(parts[1].prefix(while: \.isNumber)), (1...31).contains(d) else { return nil }
        let refYear = calendar.component(.year, from: endDay)
        for year in [refYear, refYear - 1] {
            if let start = validatedDate(year: year, month: m, day: d, calendar: calendar), start <= endDay { return start }
        }
        return nil
    }

    private static func extractLinkedPaths(from text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString, range = NSRange(location: 0, length: ns.length)
        var refs: [String] = [], seen: Set<String> = []
        if let wiki = wikiLinkRegex {
            for m in wiki.matches(in: text, range: range) where m.numberOfRanges > 1 {
                let target = ns.substring(with: m.range(at: 1)).components(separatedBy: "|").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !target.isEmpty else { continue }
                let normalized = (!target.lowercased().hasSuffix(".md") && target.contains("/")) ? "\(target).md" : target
                if seen.insert(normalized.lowercased()).inserted { refs.append(normalized) }
            }
        }
        if let codeRef = notebookRefRegex {
            for m in codeRef.matches(in: text, range: range) where m.numberOfRanges > 1 {
                let target = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !target.isEmpty, seen.insert(target.lowercased()).inserted { refs.append(target) }
            }
        }
        return refs
    }

    // MARK: - Title, Chip Label & Excerpt Derivation

    private struct SummarizedMemory { let fullTitle: String, chipLabel: String, excerpt: String, dateBadge: String? }

    private static func summarize(memory: ContextMemory, categoryKind: CategoryCard.Kind?, endDay: Date, calendar: Calendar) -> SummarizedMemory {
        let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isNotebook = ["briefing", "project", "journal", "person", "topic", "note"].contains(memory.kind)
            || (memory.path?.lowercased().hasSuffix(".md") == true)

        var dateBadge: String? = nil, working = trimmed
        if let regex = stampRegex, let m = regex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)),
           let fullRange = Range(m.range, in: working), let dRange = Range(m.range(at: 1), in: working) {
            let rem = String(working[fullRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rem.isEmpty {
                let candidate = String(working[dRange])
                if parseFlexibleDate(candidate, endDay: endDay, calendar: calendar) != nil { dateBadge = candidate }
                working = rem
            }
        }

        let fullTitle: String, excerpt: String
        if isNotebook {
            var rawHeading: String?, firstBullet: String?, firstParagraph: String?
            for rawLine in stripLeadingFrontmatter(working.components(separatedBy: .newlines)) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("```"), !isMarkdownThematicBreak(line) else { continue }
                if line.hasPrefix("# ") && rawHeading == nil { rawHeading = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces); continue }
                if line.hasPrefix("#") { continue }
                if ["- 纹样：", "- 纹样:", "- 语境：", "- 语境:"].contains(where: { line.hasPrefix($0) }) { continue }
                if (line.hasPrefix("- ") || line.hasPrefix("* ")) && firstBullet == nil {
                    let cleaned = cleanText(String(line.dropFirst(2))); if !cleaned.isEmpty { firstBullet = cleaned }
                } else if firstParagraph == nil {
                    let cleaned = cleanText(line); if !cleaned.isEmpty { firstParagraph = cleaned }
                }
                if rawHeading != nil && firstBullet != nil { break }
            }
            var resolved = rawHeading ?? humanizedPath(memory.path) ?? memory.id
            if dateBadge == nil, let headingISO = extractPastOrTodayISOStrings(in: resolved, endDay: endDay, calendar: calendar).first {
                dateBadge = headingISO
                let stripped = resolved.replacingOccurrences(of: headingISO, with: "").trimmingCharacters(in: CharacterSet(charactersIn: " ·•-—–:："))
                if !stripped.isEmpty { resolved = stripped }
            }
            if dateBadge == nil {
                let allISOs = extractPastOrTodayISOStrings(in: working, endDay: endDay, calendar: calendar)
                    + (memory.path.map { extractPastOrTodayISOStrings(in: $0, endDay: endDay, calendar: calendar) } ?? [])
                if let latest = allISOs.max(), !latest.isEmpty { dateBadge = latest }
            }
            fullTitle = cleanText(resolved); excerpt = firstBullet ?? firstParagraph ?? ""
        } else if let regex = boldHeaderRegex, let m = regex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)),
                  let fullRange = Range(m.range, in: working), let tRange = Range(m.range(at: 1), in: working) {
            fullTitle = cleanText(String(working[tRange]))
            if dateBadge == nil, let dRange = Range(m.range(at: 2), in: working) {
                let candidate = String(working[dRange])
                if parseFlexibleDate(candidate, endDay: endDay, calendar: calendar) != nil { dateBadge = candidate }
            }
            excerpt = cleanText(String(working[fullRange.upperBound...]))
        } else {
            let cleaned = cleanText(working)
            let clauses = cleaned.components(separatedBy: CharacterSet(charactersIn: "；;\n。"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            fullTitle = clauses.count >= 2 ? clauses[0] : (cleaned.isEmpty ? memory.id : cleaned)
            excerpt = clauses.count >= 2 ? clauses[1] : ""
        }
        return SummarizedMemory(fullTitle: fullTitle, chipLabel: conciseChipLabel(from: fullTitle, categoryKind: categoryKind), excerpt: excerpt, dateBadge: dateBadge)
    }

    public static func conciseChipLabel(from fullTitle: String, categoryKind: CategoryCard.Kind?) -> String {
        var label = fullTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return fullTitle }

        for sep in [" · ", "｜", " | ", " — ", " - ", "：", ": "] {
            if let range = label.range(of: sep) {
                let head = String(label[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if head.count >= 2 { label = head; break }
            }
        }
        for open in ["（", "("] {
            if let range = label.range(of: open) {
                let base = String(label[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if categoryKind == .people ? base.count >= 2 : visualWidth(of: base) >= 4 { label = base; break }
            }
        }
        let maxVisualWidth = 22
        guard visualWidth(of: label) > maxVisualWidth else { return label }

        let budget = maxVisualWidth - 1
        var usedWidth = 0, keptChars: [Character] = [], firstDropped: Character?
        for ch in label {
            let w = characterVisualWidth(ch)
            if usedWidth + w > budget { firstDropped = ch; break }
            keptChars.append(ch); usedWidth += w
        }
        if let lastKept = keptChars.last, let nextDropped = firstDropped,
           isASCIIWordCharacter(lastKept), isASCIIWordCharacter(nextDropped),
           let lastSpace = keptChars.lastIndex(where: \.isWhitespace) {
            let candidate = String(keptChars[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines)
            if visualWidth(of: candidate) >= maxVisualWidth / 2 { keptChars = Array(candidate) }
        }
        let trailingTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—·•,，、/:："))
        let prefix = String(keptChars).trimmingCharacters(in: trailingTrim)
        return (prefix.isEmpty ? String(keptChars) : prefix) + "…"
    }

    private static func visualWidth(of text: String) -> Int { text.reduce(0) { $0 + characterVisualWidth($1) } }
    private static func characterVisualWidth(_ character: Character) -> Int {
        for scalar in character.unicodeScalars {
            let v = scalar.value
            if (0x1100...0x115F).contains(v) || (0x2E80...0x303E).contains(v) || (0x3040...0x33FF).contains(v)
                || (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xA000...0xA4CF).contains(v)
                || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v) || (0xFE10...0xFE6F).contains(v)
                || (0xFF00...0xFF60).contains(v) || (0xFFE0...0xFFE6).contains(v) || v >= 0x1F300 { return 2 }
        }
        return 1
    }

    private static func isASCIIWordCharacter(_ c: Character) -> Bool {
        guard let s = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
        return CharacterSet.alphanumerics.contains(s) && s.isASCII
    }

    private static func stripLeadingFrontmatter(_ lines: [String]) -> ArraySlice<String> {
        guard let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              lines[first].trimmingCharacters(in: .whitespaces) == "---" else { return lines[...] }
        var index = lines.index(after: first)
        while index < lines.endIndex {
            let t = lines[index].trimmingCharacters(in: .whitespaces)
            if t == "---" || t == "..." { return lines[lines.index(after: index)...] }
            if t.hasPrefix("# ") { return lines[...] }
            index = lines.index(after: index)
        }
        return lines[...]
    }

    private static func isMarkdownThematicBreak(_ line: String) -> Bool {
        let stripped = line.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let m = stripped.first, m == "-" || m == "*" || m == "_" else { return false }
        return stripped.allSatisfy { $0 == m }
    }

    private static func humanizedPath(_ rawPath: String?) -> String? {
        guard let rawPath, !rawPath.isEmpty else { return nil }
        let base = (rawPath as NSString).lastPathComponent
        let stem = base.lowercased().hasSuffix(".md") ? String(base.dropLast(3)) : base
        let cleaned = stem.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func replace(_ regex: NSRegularExpression?, in s: String, with template: String) -> String {
        guard let regex else { return s }
        return regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    private static func replaceWikiLinks(in input: String, resolve: (String) -> String) -> String {
        guard let regex = wikiLinkRegex else { return input }
        var s = input
        let ns = s as NSString
        for match in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() where match.numberOfRanges > 1 {
            if let range = Range(match.range, in: s) {
                s.replaceSubrange(range, with: resolve(ns.substring(with: match.range(at: 1))))
            }
        }
        return s
    }

    private static func finalizeDisplayText(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "见 「", with: "见「")
            .replacingOccurrences(of: "详见 「", with: "详见「")
            .replacingOccurrences(of: "参见 「", with: "参见「")
        s = replace(cjkSpaceBeforeOpenQuoteRegex, in: s, with: "「")
        s = replace(cjkSpaceAfterCloseQuoteRegex, in: s, with: "」")
        s = replace(multiSpaceRegex, in: s, with: " ")
        return s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·•")))
    }

    private static func cleanText(_ raw: String) -> String {
        var s = replace(sourceLinkRegex, in: raw, with: "")
        s = replace(markdownLinkRegex, in: s, with: "$1")
        s = replaceWikiLinks(in: s) { inner in
            inner.components(separatedBy: "|").last?.components(separatedBy: "/").last?.replacingOccurrences(of: ".md", with: "") ?? inner
        }
        s = replace(uuidRegex, in: s, with: "")
        return finalizeDisplayText(s)
    }

    public static func buildPathTitleMap(from memories: [ContextMemory]) -> [String: String] {
        var map: [String: String] = [:]; map.reserveCapacity(memories.count)
        for memory in memories where memory.status != "forgotten" {
            guard let rawPath = memory.path?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), !rawPath.isEmpty else { continue }
            for rawLine in stripLeadingFrontmatter(memory.text.components(separatedBy: .newlines)) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { continue }
                if line.hasPrefix("# ") {
                    let heading = cleanText(String(line.dropFirst(2)))
                    if !heading.isEmpty {
                        map[rawPath.lowercased()] = conciseChipLabel(from: heading, categoryKind: rootFolderSegment(for: memory).map(categoryKind(forRootSegment:)))
                    }
                    break
                }
            }
        }
        return map
    }

    public static func sanitizeExcerpt(_ raw: String, pathTitles: [String: String] = [:]) -> SanitizedExcerpt {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return SanitizedExcerpt(text: "", extractedDateBadge: nil) }

        s = replaceWikiLinks(in: s) { inner in
            let parts = inner.components(separatedBy: "|")
            if parts.count > 1, !parts.last!.trimmingCharacters(in: .whitespaces).isEmpty {
                return parts.last!.trimmingCharacters(in: .whitespaces)
            }
            let target = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let normalized = target.lowercased().hasSuffix(".md") ? target.lowercased() : "\(target.lowercased()).md"
            return pathTitles[normalized] ?? coreNotebookDisplayTitles[normalized]
                ?? target.components(separatedBy: "/").last?.replacingOccurrences(of: ".md", with: "") ?? inner
        }

        var extractedDate: String?
        if let regex = leadingExcerptDateRegex, let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let fullRange = Range(m.range, in: s) {
            let rem = String(s[fullRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rem.isEmpty {
                if let mR = Range(m.range(at: 2), in: s), let dR = Range(m.range(at: 3), in: s) { extractedDate = "\(s[mR])/\(s[dR])" }
                else if let mR = Range(m.range(at: 4), in: s), let dR = Range(m.range(at: 5), in: s) { extractedDate = "\(s[mR])/\(s[dR])" }
                s = rem
            }
        }

        if let regex = leadingMarkdownPathPrefixRegex, let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let fullRange = Range(m.range, in: s) {
            let rem = String(s[fullRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if rem.count >= 4 { s = rem }
        }

        if let regex = parentheticalPathRefRegex {
            let ns = s as NSString
            for match in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
                guard let range = Range(match.range, in: s) else { continue }
                let segment = String(s[range])
                var titles: [String] = []
                if let pathRx = inlineMarkdownPathRegex {
                    for pm in pathRx.matches(in: segment, range: NSRange(segment.startIndex..., in: segment)) {
                        if let pr = Range(pm.range(at: 1), in: segment) {
                            let key = String(segment[pr]).trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
                            if let title = pathTitles[key] ?? coreNotebookDisplayTitles[key], !title.isEmpty, !titles.contains(title) {
                                titles.append(title)
                            }
                        }
                    }
                }
                s.replaceSubrange(range, with: titles.isEmpty ? "" : "（见「\(titles.joined(separator: "、"))」）")
            }
        }

        if let regex = inlineMarkdownPathRegex {
            let ns = s as NSString
            for match in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() where match.numberOfRanges > 1 {
                guard let fullRange = Range(match.range, in: s), let pathRange = Range(match.range(at: 1), in: s) else { continue }
                let rawRef = String(s[pathRange]).trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                let key = rawRef.lowercased()
                let replacement: String
                if let title = pathTitles[key] ?? coreNotebookDisplayTitles[key], !title.isEmpty { replacement = "「\(title)」" }
                else if let humanized = humanizedPath(rawRef) { replacement = humanized }
                else { replacement = "" }
                s.replaceSubrange(fullRange, with: replacement)
            }
        }

        s = replace(trailingSeeClauseRegex, in: s, with: "")
        return SanitizedExcerpt(text: finalizeDisplayText(s), extractedDateBadge: extractedDate)
    }
}

public struct MemorySRGBColorToken: Equatable, Sendable {
    public let hex: UInt32
    public let opacity: Double
    public init(hex: UInt32, opacity: Double = 1.0) { self.hex = hex; self.opacity = opacity }

    public var red: Double { Double((hex >> 16) & 0xFF) / 255.0 }
    public var green: Double { Double((hex >> 8) & 0xFF) / 255.0 }
    public var blue: Double { Double(hex & 0xFF) / 255.0 }

    public var relativeLuminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(red) + 0.7152 * lin(green) + 0.0722 * lin(blue)
    }

    public var hsvSaturation: Double {
        let hi = max(red, max(green, blue)), lo = min(red, min(green, blue))
        return hi > 0 ? (hi - lo) / hi : 0
    }

    public func contrastRatio(against other: MemorySRGBColorToken) -> Double {
        (max(relativeLuminance, other.relativeLuminance) + 0.05) / (min(relativeLuminance, other.relativeLuminance) + 0.05)
    }
}

public struct MemoryCategoryVisualTone: Equatable, Sendable {
    public struct ModeTokens: Equatable, Sendable {
        public let surface, border, accentInk, labelInk, indicatorDot: MemorySRGBColorToken
        public let chipFill, chipSelectedFill, chipSelectedBorder, chipSelectedInk: MemorySRGBColorToken

        public init(
            surface: MemorySRGBColorToken, border: MemorySRGBColorToken, accentInk: MemorySRGBColorToken,
            labelInk: MemorySRGBColorToken, indicatorDot: MemorySRGBColorToken, chipFill: MemorySRGBColorToken,
            chipSelectedFill: MemorySRGBColorToken, chipSelectedBorder: MemorySRGBColorToken, chipSelectedInk: MemorySRGBColorToken
        ) {
            self.surface = surface; self.border = border; self.accentInk = accentInk; self.labelInk = labelInk
            self.indicatorDot = indicatorDot; self.chipFill = chipFill; self.chipSelectedFill = chipSelectedFill
            self.chipSelectedBorder = chipSelectedBorder; self.chipSelectedInk = chipSelectedInk
        }
    }

    public let kind: MemoryOverviewSnapshot.CategoryCard.Kind
    public let light: ModeTokens
    public let dark: ModeTokens

    public init(kind: MemoryOverviewSnapshot.CategoryCard.Kind, light: ModeTokens, dark: ModeTokens) {
        self.kind = kind; self.light = light; self.dark = dark
    }

    public func tokens(dark isDark: Bool) -> ModeTokens { isDark ? dark : light }

    private static func mode(
        _ surf: UInt32, _ accent: UInt32, _ label: UInt32, _ chip: UInt32, _ selInk: UInt32,
        border: Double, dot: Double, selFill: Double, selBorder: Double
    ) -> ModeTokens {
        ModeTokens(
            surface: .init(hex: surf), border: .init(hex: accent, opacity: border),
            accentInk: .init(hex: accent), labelInk: .init(hex: label),
            indicatorDot: .init(hex: accent, opacity: dot), chipFill: .init(hex: chip),
            chipSelectedFill: .init(hex: accent, opacity: selFill),
            chipSelectedBorder: .init(hex: accent, opacity: selBorder), chipSelectedInk: .init(hex: selInk)
        )
    }

    public static func tone(for kind: MemoryOverviewSnapshot.CategoryCard.Kind) -> MemoryCategoryVisualTone {
        switch kind {
        case .projects:
            return .init(kind: .projects,
                         light: mode(0xF3F7FC, 0x566D82, 0x4B6073, 0xE7EFF7, 0x425669, border: 0.14, dot: 0.48, selFill: 0.14, selBorder: 0.34),
                         dark:  mode(0x181D24, 0x8FA7BE, 0x9CB2C7, 0x222B35, 0xACC2D6, border: 0.18, dot: 0.56, selFill: 0.20, selBorder: 0.42))
        case .people:
            return .init(kind: .people,
                         light: mode(0xFDF6F1, 0x965E4D, 0x7F5143, 0xF5E9E0, 0x78493B, border: 0.14, dot: 0.48, selFill: 0.13, selBorder: 0.34),
                         dark:  mode(0x221B18, 0xCFA08E, 0xD4ABA0, 0x2E241F, 0xE2BAAB, border: 0.18, dot: 0.56, selFill: 0.20, selBorder: 0.42))
        case .life:
            return .init(kind: .life,
                         light: mode(0xF7F9F0, 0x62734E, 0x526142, 0xECF1E2, 0x465537, border: 0.14, dot: 0.48, selFill: 0.14, selBorder: 0.34),
                         dark:  mode(0x1A2018, 0x9CB388, 0xA8BD96, 0x252D22, 0xB8CCA7, border: 0.18, dot: 0.56, selFill: 0.20, selBorder: 0.42))
        case .topics:
            return .init(kind: .topics,
                         light: mode(0xF1F8F7, 0x4C706D, 0x42615F, 0xE5F0EE, 0x385754, border: 0.14, dot: 0.48, selFill: 0.14, selBorder: 0.34),
                         dark:  mode(0x161F1F, 0x89B0AD, 0x97BBB8, 0x202C2C, 0xA8CAC7, border: 0.18, dot: 0.56, selFill: 0.20, selBorder: 0.42))
        case .journal:
            return .init(kind: .journal,
                         light: mode(0xFAF8F3, 0x7A6D5B, 0x695E4F, 0xF1EDE3, 0x5C5244, border: 0.14, dot: 0.46, selFill: 0.14, selBorder: 0.34),
                         dark:  mode(0x1E1C19, 0xB8AA97, 0xC2B6A6, 0x292622, 0xD2C6B7, border: 0.18, dot: 0.54, selFill: 0.20, selBorder: 0.40))
        case .core:
            return .init(kind: .core,
                         light: mode(0xF7F7F8, 0x5F646D, 0x525760, 0xECECEE, 0x464B54, border: 0.14, dot: 0.45, selFill: 0.13, selBorder: 0.32),
                         dark:  mode(0x1B1C1E, 0xA0A6B0, 0xACB2BC, 0x25272A, 0xBCC2CC, border: 0.18, dot: 0.52, selFill: 0.20, selBorder: 0.40))
        case .custom:
            return .init(kind: .custom,
                         light: mode(0xF9F8F6, 0x6A6760, 0x5B5852, 0xF0EEEA, 0x4E4B46, border: 0.14, dot: 0.45, selFill: 0.13, selBorder: 0.32),
                         dark:  mode(0x1C1C1B, 0xA9A59D, 0xB5B1AA, 0x262624, 0xC5C1BA, border: 0.18, dot: 0.52, selFill: 0.20, selBorder: 0.40))
        }
    }
}

import Foundation

/// Pure, Foundation-only snapshot powering the iOS Memory tab's v2 overview cards
/// (real category counts + top highlight chips) and 14-day recency dot matrix.
///
/// All statistics, chips, and activity dots are derived strictly from real
/// `ContextMemory` records (`path`, `kind`, `text`, `evidence`, and journal
/// cross-references) without fabricating placeholder counts or timestamps.
public struct MemoryOverviewSnapshot: Equatable, Sendable {
    public struct CategoryCard: Identifiable, Equatable, Sendable {
        public enum Kind: String, Equatable, Sendable {
            case projects
            case people
            case life
            case topics
            case journal
            case core
            case custom
        }

        public struct Chip: Identifiable, Equatable, Sendable {
            public let id: String
            public let label: String
            public let fullTitle: String
            public let excerpt: String
            public let dateBadge: String?

            public init(
                id: String,
                label: String,
                fullTitle: String,
                excerpt: String,
                dateBadge: String?
            ) {
                self.id = id
                self.label = label
                self.fullTitle = fullTitle
                self.excerpt = excerpt
                self.dateBadge = dateBadge
            }
        }

        public let id: String
        public let kind: Kind
        public let rawFolderSegment: String
        public let totalCount: Int
        public let chips: [Chip]

        public init(
            id: String,
            kind: Kind,
            rawFolderSegment: String,
            totalCount: Int,
            chips: [Chip]
        ) {
            self.id = id
            self.kind = kind
            self.rawFolderSegment = rawFolderSegment
            self.totalCount = totalCount
            self.chips = chips
        }
    }

    public struct RecencyThread: Identifiable, Equatable, Sendable {
        public enum AccentTone: Equatable, Sendable {
            case slate
            case ink
        }

        public let id: String
        public let title: String
        public let subtitle: String
        public let activeDays: [Bool]
        public let activeDayCount: Int
        public let daysSinceLastActive: Int
        public let accent: AccentTone

        public init(
            id: String,
            title: String,
            subtitle: String,
            activeDays: [Bool],
            activeDayCount: Int,
            daysSinceLastActive: Int,
            accent: AccentTone
        ) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.activeDays = activeDays
            self.activeDayCount = activeDayCount
            self.daysSinceLastActive = daysSinceLastActive
            self.accent = accent
        }
    }

    public let categories: [CategoryCard]
    public let recencyThreads: [RecencyThread]
    public let totalActiveCount: Int
    public let activeDaysWindow: Int

    public init(
        categories: [CategoryCard],
        recencyThreads: [RecencyThread],
        totalActiveCount: Int,
        activeDaysWindow: Int = 14
    ) {
        self.categories = categories
        self.recencyThreads = recencyThreads
        self.totalActiveCount = totalActiveCount
        self.activeDaysWindow = activeDaysWindow
    }

    public static let empty = MemoryOverviewSnapshot(
        categories: [],
        recencyThreads: [],
        totalActiveCount: 0,
        activeDaysWindow: 14
    )

    public static func build(
        from memories: [ContextMemory],
        referenceDate: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent,
        windowDays: Int = 14,
        maxOverviewCategories: Int = 4,
        maxChipsPerCategory: Int = 4,
        maxRecencyThreads: Int = 3
    ) -> MemoryOverviewSnapshot {
        let clampedWindow = max(1, windowDays)
        let active = memories.filter { $0.status != "forgotten" && $0.kind != "briefing" }
        guard !active.isEmpty else {
            return MemoryOverviewSnapshot(
                categories: [],
                recencyThreads: [],
                totalActiveCount: 0,
                activeDaysWindow: clampedWindow
            )
        }

        let endDay = calendar.startOfDay(for: referenceDate)
        let windowStartDay = calendar.date(byAdding: .day, value: -(clampedWindow - 1), to: endDay) ?? endDay

        // Build lookup tables for cross-referencing journal links back to target notebooks.
        var byNormalizedPath: [String: String] = [:]
        var byPathWithoutExt: [String: String] = [:]
        var byUniqueBasename: [String: String?] = [:]
        for item in active {
            guard let rawPath = item.path?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                  !rawPath.isEmpty else { continue }
            let lower = rawPath.lowercased()
            byNormalizedPath[lower] = item.id
            let noExt = lower.hasSuffix(".md") ? String(lower.dropLast(3)) : lower
            byPathWithoutExt[noExt] = item.id
            let base = (noExt as NSString).lastPathComponent
            if !base.isEmpty {
                if byUniqueBasename[base] == nil {
                    byUniqueBasename[base] = item.id
                } else {
                    byUniqueBasename[base] = .some(nil) // Ambiguous basename
                }
            }
        }

        struct AnalyzedItem {
            let memory: ContextMemory
            let rootSegment: String?
            let categoryKind: CategoryCard.Kind?
            let fullTitle: String
            let chipLabel: String
            let excerpt: String
            let dateBadge: String?
            let latestISODate: String
            let isIndexDocument: Bool
            var activeSlots: Set<Int>
        }

        var analyzedByID: [String: AnalyzedItem] = [:]
        analyzedByID.reserveCapacity(active.count)
        var analyzedOrder: [String] = []
        analyzedOrder.reserveCapacity(active.count)

        for memory in active {
            let rootSegment = rootFolderSegment(for: memory)
            let kind = rootSegment.map(categoryKind(forRootSegment:))
            let summary = summarize(
                memory: memory,
                categoryKind: kind,
                endDay: endDay,
                calendar: calendar
            )
            var slots = extractActivitySlots(
                for: memory,
                windowStartDay: windowStartDay,
                endDay: endDay,
                windowDays: clampedWindow,
                calendar: calendar
            )
            if let badge = summary.dateBadge,
               let badgeDay = parseFlexibleDate(badge, endDay: endDay, calendar: calendar),
               let slot = slotIndex(for: badgeDay, windowStartDay: windowStartDay, windowDays: clampedWindow, calendar: calendar) {
                slots.insert(slot)
            }

            let fileName = (memory.path as NSString?)?.lastPathComponent.lowercased() ?? ""
            let isIndex = fileName == "overview.md" || fileName == "index.md" || fileName == "readme.md"

            analyzedByID[memory.id] = AnalyzedItem(
                memory: memory,
                rootSegment: rootSegment,
                categoryKind: kind,
                fullTitle: summary.fullTitle,
                chipLabel: summary.chipLabel,
                excerpt: summary.excerpt,
                dateBadge: summary.dateBadge,
                latestISODate: summary.latestISODate,
                isIndexDocument: isIndex,
                activeSlots: slots
            )
            analyzedOrder.append(memory.id)
        }

        // Propagate real activity days from dated journal notebooks to the notebooks they reference.
        for id in analyzedOrder {
            guard let item = analyzedByID[id], item.categoryKind == .journal else { continue }
            guard let journalDay = primaryJournalDate(for: item.memory, calendar: calendar),
                  let slot = slotIndex(for: journalDay, windowStartDay: windowStartDay, windowDays: clampedWindow, calendar: calendar) else {
                continue
            }
            for ref in extractLinkedPaths(from: item.memory.text) {
                let normalized = ref
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                    .lowercased()
                let noExt = normalized.hasSuffix(".md") ? String(normalized.dropLast(3)) : normalized
                let targetID: String?
                if let direct = byNormalizedPath[normalized] {
                    targetID = direct
                } else if let directNoExt = byPathWithoutExt[noExt] {
                    targetID = directNoExt
                } else if !noExt.contains("/"),
                          let resolved = byUniqueBasename[noExt],
                          let uniqueID = resolved {
                    targetID = uniqueID
                } else {
                    targetID = nil
                }
                if let targetID, targetID != id {
                    analyzedByID[targetID]?.activeSlots.insert(slot)
                }
            }
        }

        // Group items by top-level folder segment (mirroring MemoryVaultTree).
        var rootItemCount = 0
        var folderBuckets: [String: (rawSegment: String, kind: CategoryCard.Kind, ids: [String])] = [:]
        for id in analyzedOrder {
            guard let item = analyzedByID[id] else { continue }
            guard let seg = item.rootSegment, let kind = item.categoryKind else {
                rootItemCount += 1
                continue
            }
            let key = seg.lowercased()
            if var existing = folderBuckets[key] {
                existing.ids.append(id)
                folderBuckets[key] = existing
            } else {
                folderBuckets[key] = (rawSegment: seg, kind: kind, ids: [id])
            }
        }

        // Keep legacy flat core-only vaults uncluttered (matches MemoryVaultTree's single-flat-core mode).
        let isSingleFlatCoreOnly = rootItemCount == 0
            && folderBuckets.count == 1
            && folderBuckets["core"] != nil

        let categories: [CategoryCard]
        if isSingleFlatCoreOnly || maxOverviewCategories <= 0 {
            categories = []
        } else {
            let sortedBuckets = folderBuckets.values.sorted { lhs, rhs in
                let lr = overviewCategoryRank(lhs.kind)
                let rr = overviewCategoryRank(rhs.kind)
                if lr != rr { return lr < rr }
                return lhs.rawSegment.localizedStandardCompare(rhs.rawSegment) == .orderedAscending
            }
            let primaryBuckets = sortedBuckets.filter { $0.kind != .journal && $0.kind != .core }
            let chosenBuckets = Array((primaryBuckets.isEmpty ? sortedBuckets : primaryBuckets).prefix(maxOverviewCategories))

            categories = chosenBuckets.map { bucket in
                let bucketItems = bucket.ids.compactMap { analyzedByID[$0] }
                let hasNonIndex = bucketItems.contains { !$0.isIndexDocument }
                let rankedForChips = bucketItems.sorted { lhs, rhs in
                    if hasNonIndex && lhs.isIndexDocument != rhs.isIndexDocument {
                        return !lhs.isIndexDocument
                    }
                    let lLast = lhs.activeSlots.max() ?? -1
                    let rLast = rhs.activeSlots.max() ?? -1
                    if lLast != rLast { return lLast > rLast }
                    if lhs.activeSlots.count != rhs.activeSlots.count {
                        return lhs.activeSlots.count > rhs.activeSlots.count
                    }
                    if lhs.latestISODate != rhs.latestISODate {
                        return lhs.latestISODate > rhs.latestISODate
                    }
                    let titleOrder = lhs.fullTitle.localizedStandardCompare(rhs.fullTitle)
                    if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
                    return lhs.memory.id < rhs.memory.id
                }
                let chips = rankedForChips.prefix(max(0, maxChipsPerCategory)).map { item in
                    CategoryCard.Chip(
                        id: item.memory.id,
                        label: item.chipLabel,
                        fullTitle: item.fullTitle,
                        excerpt: item.excerpt,
                        dateBadge: item.dateBadge
                    )
                }
                return CategoryCard(
                    id: bucket.rawSegment,
                    kind: bucket.kind,
                    rawFolderSegment: bucket.rawSegment,
                    totalCount: bucketItems.count,
                    chips: chips
                )
            }
        }

        // Build 14-day recency threads strictly from real active days in [windowStartDay, endDay].
        let recencyThreads: [RecencyThread]
        if maxRecencyThreads <= 0 {
            recencyThreads = []
        } else {
            let allDated = analyzedOrder.compactMap { analyzedByID[$0] }.filter { !$0.activeSlots.isEmpty }
            let nonJournal = allDated.filter { $0.categoryKind != .journal }
            let topicalPool = nonJournal.filter { $0.categoryKind != .core }
            let candidatePool = topicalPool.isEmpty ? nonJournal : topicalPool
            let hasNonIndexCandidate = candidatePool.contains { !$0.isIndexDocument }
            let filteredPool = hasNonIndexCandidate
                ? candidatePool.filter { !$0.isIndexDocument }
                : candidatePool

            let ranked = filteredPool.sorted { lhs, rhs in
                let lLast = lhs.activeSlots.max() ?? -1
                let rLast = rhs.activeSlots.max() ?? -1
                let lScore = lhs.activeSlots.count * 3 + lLast
                let rScore = rhs.activeSlots.count * 3 + rLast
                if lScore != rScore { return lScore > rScore }
                if lLast != rLast { return lLast > rLast }
                if lhs.activeSlots.count != rhs.activeSlots.count {
                    return lhs.activeSlots.count > rhs.activeSlots.count
                }
                let lr = recencyKindPriority(lhs.categoryKind)
                let rr = recencyKindPriority(rhs.categoryKind)
                if lr != rr { return lr < rr }
                return lhs.memory.id < rhs.memory.id
            }

            recencyThreads = ranked.prefix(maxRecencyThreads).enumerated().map { idx, item in
                var dots = Array(repeating: false, count: clampedWindow)
                for slot in item.activeSlots where slot >= 0 && slot < clampedWindow {
                    dots[slot] = true
                }
                let lastSlot = item.activeSlots.max() ?? (clampedWindow - 1)
                let daysSinceLast = max(0, (clampedWindow - 1) - lastSlot)
                return RecencyThread(
                    id: item.memory.id,
                    title: item.fullTitle,
                    subtitle: item.excerpt,
                    activeDays: dots,
                    activeDayCount: item.activeSlots.count,
                    daysSinceLastActive: daysSinceLast,
                    accent: idx.isMultiple(of: 2) ? .slate : .ink
                )
            }
        }

        return MemoryOverviewSnapshot(
            categories: categories,
            recencyThreads: recencyThreads,
            totalActiveCount: active.count,
            activeDaysWindow: clampedWindow
        )
    }

    // MARK: - Classification & Ordering Helpers

    public static func rootFolderSegment(for memory: ContextMemory) -> String? {
        if memory.kind == "memory" || memory.kind == "user" {
            return "core"
        }
        if let rawPath = memory.path?.trimmingCharacters(in: CharacterSet(charactersIn: "/")), !rawPath.isEmpty {
            let parts = rawPath.split(separator: "/").map(String.init)
            if parts.count <= 1 {
                return nil
            }
            return parts[0]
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
        case .projects: return 0
        case .people: return 1
        case .life: return 2
        case .topics: return 3
        case .custom: return 4
        case .journal: return 5
        case .core: return 6
        }
    }

    private static func recencyKindPriority(_ kind: CategoryCard.Kind?) -> Int {
        switch kind {
        case .projects: return 0
        case .topics: return 1
        case .life: return 2
        case .custom: return 3
        case .people: return 4
        case .core, .none: return 5
        case .journal: return 6
        }
    }

    // MARK: - Date & Activity Extraction

    private static let isoDateRegex = try? NSRegularExpression(
        pattern: #"(?<![0-9])(20\d{2})-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])(?![0-9])"#
    )
    private static let stampRegex = try? NSRegularExpression(
        pattern: #"^(\d{4}-\d{2}-\d{2}|\d{1,2}/\d{1,2}(?:[–—-]\d{1,2})?)\s*(?:录音\s*)?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?:\s+v\d+(?:[–—-]\d+)?)?\s*(?:[（(][^）)]*[）)])?\s*[：:]?\s*"#
    )
    private static let boldHeaderRegex = try? NSRegularExpression(
        pattern: #"^\*\*【?([^】*]+)】?\*\*\s*(?:[（(](\d{4}-\d{2}-\d{2}|\d{1,2}/\d{1,2}(?:[–—-]\d{1,2})?)[）)])?\s*[：:]\s*"#
    )
    private static let sourceLinkRegex = try? NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(momoagent://source/[^)]+\)"#
    )
    private static let markdownLinkRegex = try? NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(https?://[^)]+\)"#
    )
    private static let wikiLinkRegex = try? NSRegularExpression(
        pattern: #"\[\[([^\]\n]+)\]\]"#
    )
    private static let notebookRefRegex = try? NSRegularExpression(
        pattern: #"`((?:[\p{L}\p{N}_.-]+/)+[\p{L}\p{N}_.-]+\.md)`"#,
        options: [.caseInsensitive]
    )
    private static let uuidRegex = try? NSRegularExpression(
        pattern: #"(?:录音\s*)?(?<!/)[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?:\s+v\d+(?:[–—-]\d+)?)?"#
    )
    private static let multiSpaceRegex = try? NSRegularExpression(pattern: #"\s{2,}"#)

    private static func extractActivitySlots(
        for memory: ContextMemory,
        windowStartDay: Date,
        endDay: Date,
        windowDays: Int,
        calendar: Calendar
    ) -> Set<Int> {
        var slots: Set<Int> = []

        for ev in memory.evidence {
            if let recordedAt = ev.recordedAt, recordedAt.isFinite {
                let day = calendar.startOfDay(for: Date(timeIntervalSince1970: recordedAt))
                if let slot = slotIndex(for: day, windowStartDay: windowStartDay, windowDays: windowDays, calendar: calendar) {
                    slots.insert(slot)
                }
            }
        }

        if let path = memory.path {
            for day in extractISODates(in: path, calendar: calendar) {
                if let slot = slotIndex(for: day, windowStartDay: windowStartDay, windowDays: windowDays, calendar: calendar) {
                    slots.insert(slot)
                }
            }
        }

        for day in extractISODates(in: memory.text, calendar: calendar) {
            if let slot = slotIndex(for: day, windowStartDay: windowStartDay, windowDays: windowDays, calendar: calendar) {
                slots.insert(slot)
            }
        }

        return slots
    }

    private static func primaryJournalDate(for memory: ContextMemory, calendar: Calendar) -> Date? {
        if let path = memory.path, let first = extractISODates(in: path, calendar: calendar).first {
            return first
        }
        let firstLine = memory.text
            .components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
        return extractISODates(in: firstLine, calendar: calendar).first
    }

    private static func extractISODates(in text: String, calendar: Calendar) -> [Date] {
        extractValidatedISODates(in: text, calendar: calendar).map(\.date)
    }

    private static func extractValidatedISODates(in text: String, calendar: Calendar) -> [(date: Date, iso: String)] {
        guard let regex = isoDateRegex, !text.isEmpty else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var results: [(date: Date, iso: String)] = []
        results.reserveCapacity(matches.count)
        for match in matches {
            guard match.numberOfRanges == 4,
                  let y = Int(ns.substring(with: match.range(at: 1))),
                  let m = Int(ns.substring(with: match.range(at: 2))),
                  let d = Int(ns.substring(with: match.range(at: 3))) else { continue }
            var comps = DateComponents()
            comps.year = y
            comps.month = m
            comps.day = d
            if let date = calendar.date(from: comps) {
                let verified = calendar.dateComponents([.year, .month, .day], from: date)
                if verified.year == y && verified.month == m && verified.day == d {
                    results.append((calendar.startOfDay(for: date), ns.substring(with: match.range)))
                }
            }
        }
        return results
    }

    private static func extractPastOrTodayISOStrings(
        in text: String,
        endDay: Date,
        calendar: Calendar
    ) -> [String] {
        extractValidatedISODates(in: text, calendar: calendar)
            .filter { $0.date <= endDay }
            .map(\.iso)
    }

    private static func formatISODate(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        guard let y = comps.year, let m = comps.month, let d = comps.day else { return "" }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    private static func parseFlexibleDate(_ raw: String, endDay: Date, calendar: Calendar) -> Date? {
        if let exact = extractISODates(in: raw, calendar: calendar).first {
            return exact <= endDay ? exact : nil
        }
        let parts = raw.split(separator: "/")
        guard parts.count >= 2,
              let month = Int(parts[0]), (1...12).contains(month),
              let day = Int(parts[1].prefix(while: { $0.isNumber })), (1...31).contains(day) else {
            return nil
        }
        let refYear = calendar.component(.year, from: endDay)
        for year in [refYear, refYear - 1] {
            var comps = DateComponents()
            comps.year = year
            comps.month = month
            comps.day = day
            if let candidate = calendar.date(from: comps) {
                let verified = calendar.dateComponents([.year, .month, .day], from: candidate)
                guard verified.year == year && verified.month == month && verified.day == day else { continue }
                let start = calendar.startOfDay(for: candidate)
                if start <= endDay {
                    return start
                }
            }
        }
        return nil
    }

    private static func slotIndex(
        for day: Date,
        windowStartDay: Date,
        windowDays: Int,
        calendar: Calendar
    ) -> Int? {
        let diff = calendar.dateComponents([.day], from: windowStartDay, to: day).day
        guard let diff, diff >= 0, diff < windowDays else { return nil }
        return diff
    }

    private static func extractLinkedPaths(from text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        var refs: [String] = []
        var seen: Set<String> = []

        if let wiki = wikiLinkRegex {
            for match in wiki.matches(in: text, range: range) where match.numberOfRanges > 1 {
                let inner = ns.substring(with: match.range(at: 1))
                let target = inner.components(separatedBy: "|").first?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !target.isEmpty else { continue }
                let normalized = (!target.lowercased().hasSuffix(".md") && target.contains("/"))
                    ? "\(target).md"
                    : target
                if seen.insert(normalized.lowercased()).inserted {
                    refs.append(normalized)
                }
            }
        }
        if let codeRef = notebookRefRegex {
            for match in codeRef.matches(in: text, range: range) where match.numberOfRanges > 1 {
                let target = ns.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !target.isEmpty, seen.insert(target.lowercased()).inserted {
                    refs.append(target)
                }
            }
        }
        return refs
    }

    // MARK: - Title, Chip Label & Excerpt Derivation

    private struct SummarizedMemory {
        let fullTitle: String
        let chipLabel: String
        let excerpt: String
        let dateBadge: String?
        let latestISODate: String
    }

    private static func summarize(
        memory: ContextMemory,
        categoryKind: CategoryCard.Kind?,
        endDay: Date,
        calendar: Calendar
    ) -> SummarizedMemory {
        let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isNotebook = ["briefing", "project", "journal", "person", "topic", "note"].contains(memory.kind)
            || (memory.path?.lowercased().hasSuffix(".md") == true)

        var dateBadge: String? = nil
        var parsedBadgeISO: String? = nil
        var working = trimmed

        if let regex = stampRegex,
           let m = regex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)),
           let fullRange = Range(m.range, in: working),
           let dRange = Range(m.range(at: 1), in: working) {
            let rem = String(working[fullRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rem.isEmpty {
                let candidate = String(working[dRange])
                if let validDay = parseFlexibleDate(candidate, endDay: endDay, calendar: calendar) {
                    dateBadge = candidate
                    parsedBadgeISO = formatISODate(validDay, calendar: calendar)
                }
                working = rem
            }
        }

        let allISOStrings = extractPastOrTodayISOStrings(in: working, endDay: endDay, calendar: calendar)
        let pathISOStrings = memory.path.map {
            extractPastOrTodayISOStrings(in: $0, endDay: endDay, calendar: calendar)
        } ?? []
        var candidateISOs = allISOStrings + pathISOStrings
        if let parsedBadgeISO, !parsedBadgeISO.isEmpty {
            candidateISOs.append(parsedBadgeISO)
        }
        let latestISO = candidateISOs.max() ?? ""

        let fullTitle: String
        let excerpt: String

        if isNotebook {
            var rawHeading: String? = nil
            var firstBullet: String? = nil
            var firstParagraph: String? = nil

            for rawLine in working.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("```") else { continue }
                if line.hasPrefix("# ") && rawHeading == nil {
                    rawHeading = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    continue
                }
                if line.hasPrefix("#") { continue }
                if line.hasPrefix("- 纹样：") || line.hasPrefix("- 纹样:") || line.hasPrefix("- 语境：") || line.hasPrefix("- 语境:") {
                    continue
                }
                if (line.hasPrefix("- ") || line.hasPrefix("* ")) && firstBullet == nil {
                    let cleaned = cleanText(String(line.dropFirst(2)))
                    if !cleaned.isEmpty { firstBullet = cleaned }
                } else if firstParagraph == nil {
                    let cleaned = cleanText(line)
                    if !cleaned.isEmpty { firstParagraph = cleaned }
                }
                if rawHeading != nil && (firstBullet != nil || firstParagraph != nil) {
                    break
                }
            }

            var resolved = rawHeading ?? humanizedPath(memory.path) ?? memory.id
            if dateBadge == nil,
               let headingISO = extractPastOrTodayISOStrings(in: resolved, endDay: endDay, calendar: calendar).first {
                dateBadge = headingISO
                let stripped = resolved
                    .replacingOccurrences(of: headingISO, with: "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ·•-—–:："))
                if !stripped.isEmpty {
                    resolved = stripped
                }
            }
            if dateBadge == nil && !latestISO.isEmpty {
                dateBadge = latestISO
            }
            fullTitle = cleanText(resolved)
            excerpt = firstBullet ?? firstParagraph ?? ""
        } else {
            if let regex = boldHeaderRegex,
               let m = regex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)),
               let fullRange = Range(m.range, in: working),
               let tRange = Range(m.range(at: 1), in: working) {
                fullTitle = cleanText(String(working[tRange]))
                if dateBadge == nil, let dRange = Range(m.range(at: 2), in: working) {
                    let candidate = String(working[dRange])
                    if parseFlexibleDate(candidate, endDay: endDay, calendar: calendar) != nil {
                        dateBadge = candidate
                    }
                }
                excerpt = cleanText(String(working[fullRange.upperBound...]))
            } else {
                let cleaned = cleanText(working)
                let clauses = cleaned
                    .components(separatedBy: CharacterSet(charactersIn: "；;\n。"))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if clauses.count >= 2 {
                    fullTitle = clauses[0]
                    excerpt = clauses[1]
                } else {
                    fullTitle = cleaned.isEmpty ? memory.id : cleaned
                    excerpt = ""
                }
            }
        }

        let chipLabel = conciseChipLabel(from: fullTitle, categoryKind: categoryKind)
        return SummarizedMemory(
            fullTitle: fullTitle,
            chipLabel: chipLabel,
            excerpt: excerpt,
            dateBadge: dateBadge,
            latestISODate: latestISO
        )
    }

    public static func conciseChipLabel(
        from fullTitle: String,
        categoryKind: CategoryCard.Kind?
    ) -> String {
        var label = fullTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return fullTitle }

        for separator in [" · ", "｜", " | ", " — ", " - ", "：", ": "] {
            if let range = label.range(of: separator) {
                let head = String(label[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if head.count >= 2 {
                    label = head
                    break
                }
            }
        }

        for open in ["（", "("] {
            if let range = label.range(of: open) {
                let base = String(label[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let isMeaningfulPrefix = categoryKind == .people
                    ? base.count >= 2
                    : visualWidth(of: base) >= 4
                if isMeaningfulPrefix {
                    label = base
                    break
                }
            }
        }

        let maxVisualWidth = 22
        guard visualWidth(of: label) > maxVisualWidth else {
            return label
        }

        let budget = maxVisualWidth - 1
        var usedWidth = 0
        var keptChars: [Character] = []
        var firstDropped: Character?

        for ch in label {
            let w = characterVisualWidth(ch)
            if usedWidth + w > budget {
                firstDropped = ch
                break
            }
            keptChars.append(ch)
            usedWidth += w
        }

        // Avoid slicing an English/ASCII word mid-word when a clean word boundary keeps enough context.
        if let lastKept = keptChars.last,
           let nextDropped = firstDropped,
           isASCIIWordCharacter(lastKept),
           isASCIIWordCharacter(nextDropped),
           let lastSpaceIndex = keptChars.lastIndex(where: { $0.isWhitespace }) {
            let candidatePrefix = Array(keptChars[..<lastSpaceIndex])
            let candidateString = String(candidatePrefix).trimmingCharacters(in: .whitespacesAndNewlines)
            if visualWidth(of: candidateString) >= maxVisualWidth / 2 {
                keptChars = Array(candidateString)
            }
        }

        let trailingTrim = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "-–—·•,，、/:："))
        let prefix = String(keptChars).trimmingCharacters(in: trailingTrim)
        return (prefix.isEmpty ? String(keptChars) : prefix) + "…"
    }

    private static func visualWidth(of text: String) -> Int {
        text.reduce(0) { $0 + characterVisualWidth($1) }
    }

    private static func characterVisualWidth(_ character: Character) -> Int {
        for scalar in character.unicodeScalars {
            let v = scalar.value
            if (0x1100...0x115F).contains(v)
                || (0x2E80...0x303E).contains(v)
                || (0x3040...0x33FF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0xA000...0xA4CF).contains(v)
                || (0xAC00...0xD7A3).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0xFE10...0xFE6F).contains(v)
                || (0xFF00...0xFF60).contains(v)
                || (0xFFE0...0xFFE6).contains(v)
                || v >= 0x1F300 {
                return 2
            }
        }
        return 1
    }

    private static func isASCIIWordCharacter(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else {
            return false
        }
        return CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII
    }

    private static func humanizedPath(_ rawPath: String?) -> String? {
        guard let rawPath, !rawPath.isEmpty else { return nil }
        let base = (rawPath as NSString).lastPathComponent
        let stem = base.lowercased().hasSuffix(".md") ? String(base.dropLast(3)) : base
        let cleaned = stem.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func cleanText(_ raw: String) -> String {
        var s = raw
        if let regex = sourceLinkRegex {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        if let regex = markdownLinkRegex {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        }
        if let regex = wikiLinkRegex {
            let ns = s as NSString
            let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() where match.numberOfRanges > 1 {
                let inner = ns.substring(with: match.range(at: 1))
                let display = inner
                    .components(separatedBy: "|").last?
                    .components(separatedBy: "/").last?
                    .replacingOccurrences(of: ".md", with: "") ?? inner
                if let range = Range(match.range, in: s) {
                    s.replaceSubrange(range, with: display)
                }
            }
        }
        if let regex = uuidRegex {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        s = s.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
        if let regex = multiSpaceRegex {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        return s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·•")))
    }
}

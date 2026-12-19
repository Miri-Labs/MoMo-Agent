import Foundation
import XCTest
@testable import MoMoAgentClient

final class MemoryOverviewModelTests: XCTestCase {
    private var shanghaiCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal
    }

    private func makeDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        var comps = DateComponents()
        comps.calendar = shanghaiCalendar
        comps.timeZone = shanghaiCalendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        return shanghaiCalendar.date(from: comps)!
    }

    private func makeMemory(
        id: String,
        text: String,
        kind: String = "note",
        status: String = "current",
        path: String? = nil,
        evidence: [ContextMemory.Evidence] = []
    ) -> ContextMemory {
        ContextMemory(
            id: id,
            text: text,
            kind: kind,
            basis: "dream",
            status: status,
            revision: 1,
            evidence: evidence,
            path: path
        )
    }

    func testEmptyAndExcludedMemoriesProduceEmptySnapshot() {
        let ref = makeDate(2026, 12, 19)
        XCTAssertEqual(
            MemoryOverviewSnapshot.build(from: [], referenceDate: ref, calendar: shanghaiCalendar),
            .empty
        )

        let excluded = [
            makeMemory(id: "b1", text: "# 晨间简报\n2026-12-19", kind: "briefing", path: "BRIEFING.md"),
            makeMemory(id: "f1", text: "# 已遗忘项目\n2026-12-19", kind: "project", status: "forgotten", path: "projects/old.md"),
        ]
        let snapshot = MemoryOverviewSnapshot.build(from: excluded, referenceDate: ref, calendar: shanghaiCalendar)
        XCTAssertEqual(snapshot.totalActiveCount, 0)
        XCTAssertTrue(snapshot.categories.isEmpty)
        XCTAssertTrue(snapshot.recencyThreads.isEmpty)
    }

    func testSingleFlatCoreVaultOmitsOverviewCategories() {
        let ref = makeDate(2026, 12, 19)
        let memories = [
            makeMemory(id: "c1", text: "**【常驻偏好】**（2026-12-18）：简洁回复。", kind: "memory"),
            makeMemory(id: "c2", text: "**【工作习惯】**：先看结论再看细节。", kind: "user"),
        ]
        let snapshot = MemoryOverviewSnapshot.build(from: memories, referenceDate: ref, calendar: shanghaiCalendar)
        XCTAssertEqual(snapshot.totalActiveCount, 2)
        XCTAssertTrue(snapshot.categories.isEmpty, "Flat legacy core-only vaults should stay uncluttered")
        // Core item with real recent date still surfaces honestly in recency if dated.
        XCTAssertEqual(snapshot.recencyThreads.map(\.id), ["c1"])
        XCTAssertEqual(snapshot.recencyThreads.first?.daysSinceLastActive, 1)
    }

    func testCategoryCountsOrderingChipRankingAndConciseLabels() {
        let ref = makeDate(2026, 12, 19)
        let memories = [
            // Projects (nested subfolders + overview index file)
            makeMemory(
                id: "p-index",
                text: "# 项目总览\n- 汇总所有项目索引。",
                kind: "project",
                path: "projects/overview.md"
            ),
            makeMemory(
                id: "p-alpha",
                text: "# 检索评估体系 · 多维指标与标注协议\n## 2026-12-18\n- 完成三层解耦并同步 [[people/lin.md|林远]]。[14:00 原音](momoagent://source/abc/def)",
                kind: "project",
                path: "projects/search/eval-framework.md"
            ),
            makeMemory(
                id: "p-beta",
                text: "# 客户端联调计划｜阶段二\n## 2026-12-15\n- 对齐双端接口和离线缓存策略。",
                kind: "project",
                path: "projects/client/sync-plan.md"
            ),
            // People
            makeMemory(
                id: "pe-1",
                text: "# 林远（Lin，远哥） · 研发协作者\n- 一起推进评估框架与基准集。",
                kind: "person",
                path: "people/lin.md"
            ),
            makeMemory(
                id: "pe-2",
                text: "# 陈默 · 设计伙伴\n- 共同打磨移动端纸感层级。",
                kind: "person",
                path: "people/chenmo.md"
            ),
            // Life (custom folder)
            makeMemory(
                id: "l-1",
                text: "# 冬季旅行清单 · 跨年行程\n- 确认机票与住宿日期。",
                kind: "note",
                path: "life/winter-trip.md"
            ),
            // Topics
            makeMemory(
                id: "t-1",
                text: "# 上下文工程\n- 区分持久底座与单轮上下文窗口。",
                kind: "topic",
                path: "topics/context-engineering.md"
            ),
            // Journal & core (kept in directory, excluded from top overview when topical folders exist)
            makeMemory(
                id: "j-1",
                text: "# 2026-12-18 · 常规记录\n- 今天推进了 [[projects/search/eval-framework.md]]。",
                kind: "journal",
                path: "journal/2026-12/2026-12-18.md"
            ),
            makeMemory(
                id: "core-1",
                text: "**【时区】**：默认北京时间。",
                kind: "user"
            ),
        ]

        let snapshot = MemoryOverviewSnapshot.build(from: memories, referenceDate: ref, calendar: shanghaiCalendar)
        XCTAssertEqual(snapshot.totalActiveCount, memories.count)
        XCTAssertEqual(snapshot.categories.map(\.kind), [.projects, .people, .life, .topics])
        XCTAssertEqual(snapshot.categories.map(\.totalCount), [3, 2, 1, 1])

        let projectsCard = snapshot.categories[0]
        XCTAssertEqual(projectsCard.id, "projects")
        // Concrete projects rank ahead of overview.md, with more recently active p-alpha first.
        XCTAssertEqual(projectsCard.chips.map(\.id), ["p-alpha", "p-beta", "p-index"])
        XCTAssertEqual(projectsCard.chips[0].label, "检索评估体系")
        XCTAssertEqual(projectsCard.chips[0].fullTitle, "检索评估体系 · 多维指标与标注协议")
        XCTAssertEqual(projectsCard.chips[0].excerpt, "完成三层解耦并同步 林远。")
        XCTAssertEqual(projectsCard.chips[0].dateBadge, "2026-12-18")
        XCTAssertEqual(projectsCard.chips[1].label, "客户端联调计划")

        let peopleCard = snapshot.categories[1]
        XCTAssertTrue(peopleCard.chips.map(\.label).contains("林远"))
        XCTAssertTrue(peopleCard.chips.map(\.label).contains("陈默"))
    }

    func testRecency14DayDotMatrixCombinesTextDatesEvidenceAndJournalBacklinks() {
        let ref = makeDate(2026, 12, 19)
        // Window of 14 days ending 2026-12-19:
        // slot 0 = 2026-12-06 ... slot 10 = 2026-12-16, slot 11 = 2026-12-17, slot 12 = 2026-12-18, slot 13 = 2026-12-19
        let evidenceDec10 = makeDate(2026, 12, 10, hour: 15).timeIntervalSince1970 // slot 4

        let memories = [
            // Active via markdown ISO dates (Dec 16, 17, 18, 19) + future date 2027-02-05 (ignored) + old date 2026-11-01 (ignored)
            makeMemory(
                id: "proj-hot",
                text: """
                # 核心研发项目
                - 历史起点 2026-11-01，目标节点 2027-02-05。
                ## 2026-12-16
                - 对齐方案边界。
                ## 2026-12-17
                - 完成初版原型验证。
                ## 2026-12-18
                - 复核边界用例。
                ## 2026-12-19
                - 准备合入主线。
                """,
                kind: "project",
                path: "projects/core-rnd.md"
            ),
            // Active via evidence timestamp (Dec 10 -> slot 4) + journal backlink (Dec 18 -> slot 12)
            makeMemory(
                id: "life-trip",
                text: "# 跨年出行计划\n- 整理航班与酒店清单。",
                kind: "note",
                path: "life/year-end-trip.md",
                evidence: [
                    ContextMemory.Evidence(
                        sourceId: "src-1",
                        sourceRevision: "1",
                        quote: "确认出行日期",
                        recordedAt: evidenceDec10
                    )
                ]
            ),
            // Undated note: must NOT appear in recencyThreads (never fabricate dots)
            makeMemory(
                id: "topic-undated",
                text: "# 通用原则\n- 长期不变的参考笔记。",
                kind: "topic",
                path: "topics/principles.md"
            ),
            // Dated journal referencing life/year-end-trip.md on Dec 18 (slot 12)
            makeMemory(
                id: "journal-1218",
                text: "# 2026-12-18 · 晚间安排\n- 确认了 [[life/year-end-trip.md|跨年出行]] 细节。",
                kind: "journal",
                path: "journal/2026-12/2026-12-18.md"
            ),
            // Out-of-window journal (Dec 1): must NOT light up any slot
            makeMemory(
                id: "journal-1201",
                text: "# 2026-12-01 · 早期记录\n- 提及了 `topics/principles.md`。",
                kind: "journal",
                path: "journal/2026-12/2026-12-01.md"
            ),
        ]

        let snapshot = MemoryOverviewSnapshot.build(from: memories, referenceDate: ref, calendar: shanghaiCalendar)
        XCTAssertEqual(snapshot.activeDaysWindow, 14)
        XCTAssertEqual(snapshot.recencyThreads.map(\.id), ["proj-hot", "life-trip"])

        let hot = snapshot.recencyThreads[0]
        XCTAssertEqual(hot.activeDays.count, 14)
        XCTAssertEqual(hot.activeDayCount, 4)
        XCTAssertEqual(hot.daysSinceLastActive, 0)
        XCTAssertEqual(hot.accent, .slate)
        XCTAssertEqual(
            hot.activeDays,
            [false, false, false, false, false, false, false, false, false, false, true, true, true, true]
        )

        let trip = snapshot.recencyThreads[1]
        XCTAssertEqual(trip.activeDays.count, 14)
        XCTAssertEqual(trip.activeDayCount, 2)
        XCTAssertEqual(trip.daysSinceLastActive, 1)
        XCTAssertEqual(trip.accent, .ink)
        XCTAssertEqual(
            trip.activeDays,
            [false, false, false, false, true, false, false, false, false, false, false, false, true, false]
        )

        // Future milestone 2027-02-05 in proj-hot must never leak into chip dateBadge.
        let projectsCard = snapshot.categories.first { $0.kind == .projects }
        XCTAssertEqual(projectsCard?.chips.first(where: { $0.id == "proj-hot" })?.dateBadge, "2026-12-19")
    }

    func testRecencyThreadsEmptyWhenNoRecentActivityExists() {
        let ref = makeDate(2026, 12, 19)
        let memories = [
            makeMemory(id: "old-1", text: "# 早期项目\n## 2026-10-01\n- 已归档。", kind: "project", path: "projects/old.md"),
            makeMemory(id: "undated-1", text: "# 备忘\n- 无日期记录。", kind: "topic", path: "topics/memo.md"),
        ]
        let snapshot = MemoryOverviewSnapshot.build(from: memories, referenceDate: ref, calendar: shanghaiCalendar)
        XCTAssertEqual(snapshot.categories.count, 2)
        XCTAssertTrue(snapshot.recencyThreads.isEmpty, "Never fabricate 14-day dots when no memory has recent activity")
    }

    func testConciseChipLabelTruncatesVeryLongUnseparatedTitle() {
        let label = MemoryOverviewSnapshot.conciseChipLabel(
            from: "这是一段非常长而且没有分隔符的项目完整标题名称",
            categoryKind: .projects
        )
        XCTAssertLessThanOrEqual(label.count, 14)
        XCTAssertTrue(label.hasSuffix("…"))
    }

    func testJournalAndCoreFallbackWhenNoTopicalFoldersExist() {
        let ref = makeDate(2026, 12, 19)
        let memories = [
            makeMemory(
                id: "j-1",
                text: "# 2026-12-19 · 今日纪要\n- 整理核心事项。",
                kind: "journal",
                path: "journal/2026-12/2026-12-19.md"
            ),
            makeMemory(
                id: "c-1",
                text: "**【常驻偏好】**（2026-12-18）：简洁直接。",
                kind: "memory"
            ),
        ]
        let snapshot = MemoryOverviewSnapshot.build(from: memories, referenceDate: ref, calendar: shanghaiCalendar)
        XCTAssertEqual(snapshot.categories.map(\.kind), [.journal, .core])
        XCTAssertEqual(snapshot.categories.map(\.totalCount), [1, 1])
    }

    func testLeadingShortDateStampResolvesWithinRecentWindow() {
        let ref = makeDate(2026, 12, 19)
        let memories = [
            makeMemory(
                id: "stamp-1",
                text: "12/17 录音 0fcdf941-b14c-4087-ad0e-a3eab9495fe2 v12：讨论语音情绪门控与低延迟方案。",
                kind: "topic",
                path: "topics/voice-latency.md"
            ),
            makeMemory(
                id: "stamp-2",
                text: "12/25 录音 1fcdf941-b14c-4087-ad0e-a3eab9495fe2 v1：去年圣诞旧记录。",
                kind: "topic",
                path: "topics/last-year.md"
            ),
        ]
        let snapshot = MemoryOverviewSnapshot.build(from: memories, referenceDate: ref, calendar: shanghaiCalendar)
        // Dec 17 is 2 days before Dec 19 -> slot 11 lit; Dec 25 resolves to 2025-12-25 (outside 14-day window).
        XCTAssertEqual(snapshot.recencyThreads.map(\.id), ["stamp-1"])
        XCTAssertEqual(snapshot.recencyThreads[0].daysSinceLastActive, 2)
        XCTAssertTrue(snapshot.recencyThreads[0].activeDays[11])
    }

    func testFutureAndInvalidDatesDoNotPolluteDateBadgeOrFallbackRanking() throws {
        let ref = makeDate(2026, 12, 19)
        let memories = [
            makeMemory(
                id: "proj-future-milestone",
                text: """
                # 远期规划项目
                - 2026-10-10 启动调研，计划 2027-02-05 交付，无效日期 2026-02-31 忽略。
                """,
                kind: "project",
                path: "projects/future-plan.md"
            ),
            makeMemory(
                id: "proj-more-recent",
                text: """
                # 近期推进项目
                - 2026-11-20 完成复盘。
                """,
                kind: "project",
                path: "projects/recent-work.md"
            ),
            makeMemory(
                id: "proj-only-future-invalid",
                text: """
                # 纯未来与非法日期笔记
                - 预计 2027-06-01 发布，或 2026-04-31 试跑。
                """,
                kind: "project",
                path: "projects/only-future.md"
            ),
        ]

        let snapshot = MemoryOverviewSnapshot.build(from: memories, referenceDate: ref, calendar: shanghaiCalendar)
        let projectsCard = try XCTUnwrap(snapshot.categories.first { $0.kind == .projects })

        // Outside the 14-day window, fallback ranking must sort by valid past/today latestISODate:
        // proj-more-recent (2026-11-20) > proj-future-milestone (2026-10-10) > proj-only-future-invalid (none).
        XCTAssertEqual(
            projectsCard.chips.map(\.id),
            ["proj-more-recent", "proj-future-milestone", "proj-only-future-invalid"]
        )
        XCTAssertEqual(projectsCard.chips[0].dateBadge, "2026-11-20")
        XCTAssertEqual(projectsCard.chips[1].dateBadge, "2026-10-10")
        XCTAssertNil(projectsCard.chips[2].dateBadge)
    }

    func testPathQualifiedBrokenJournalLinkDoesNotFallbackToOtherFolderBasename() {
        let ref = makeDate(2026, 12, 19)
        let memories = [
            makeMemory(
                id: "topic-overview",
                text: "# 专题总览\n- 未在近期活跃的专题文件。",
                kind: "topic",
                path: "topics/overview.md"
            ),
            makeMemory(
                id: "life-unique",
                text: "# 独特生活条目\n- 没有日期，但被日志用裸文件名反链。",
                kind: "note",
                path: "life/unique-note.md"
            ),
            makeMemory(
                id: "journal-1218",
                text: "# 2026-12-18 · 日志\n- 引用已归档的 [[projects/archived/overview.md]] 和裸链 [[unique-note]]。",
                kind: "journal",
                path: "journal/2026-12/2026-12-18.md"
            ),
        ]

        let snapshot = MemoryOverviewSnapshot.build(from: memories, referenceDate: ref, calendar: shanghaiCalendar)
        // Broken path-qualified link projects/archived/overview.md must NOT light up topics/overview.md,
        // while path-less basename link [[unique-note]] still resolves to life/unique-note.md.
        XCTAssertEqual(snapshot.recencyThreads.map(\.id), ["life-unique"])
        XCTAssertTrue(snapshot.recencyThreads[0].activeDays[12])
    }

    func testConciseChipLabelHandlesParenthesesAndEnglishVisualWidth() {
        XCTAssertEqual(
            MemoryOverviewSnapshot.conciseChipLabel(
                from: "Deep Interview v2（GPT-Live 1.2 + GPT-6 Sol 双脑架构）实测与工程落地",
                categoryKind: .projects
            ),
            "Deep Interview v2"
        )
        XCTAssertEqual(
            MemoryOverviewSnapshot.conciseChipLabel(
                from: "Deep Interview Architecture Design Guidelines",
                categoryKind: .projects
            ),
            "Deep Interview…"
        )
        XCTAssertEqual(
            MemoryOverviewSnapshot.conciseChipLabel(
                from: "日记法与访谈模式发布",
                categoryKind: .topics
            ),
            "日记法与访谈模式发布"
        )
        XCTAssertEqual(
            MemoryOverviewSnapshot.conciseChipLabel(
                from: "AI访谈与用研平台 · 产研总览",
                categoryKind: .projects
            ),
            "AI访谈与用研平台"
        )
    }

    func testReferenceDateRolloverUpdates14DayWindowAndDaysSinceLastActive() {
        let memories = [
            makeMemory(
                id: "proj-rollover",
                text: "# 跨零点测试项目\n## 2026-12-19\n- 完成当日校验。",
                kind: "project",
                path: "projects/rollover.md"
            )
        ]

        let dec19 = MemoryOverviewSnapshot.build(
            from: memories,
            referenceDate: makeDate(2026, 12, 19),
            calendar: shanghaiCalendar
        )
        XCTAssertEqual(dec19.recencyThreads.first?.daysSinceLastActive, 0)
        XCTAssertEqual(dec19.recencyThreads.first?.activeDays.last, true)

        let dec20 = MemoryOverviewSnapshot.build(
            from: memories,
            referenceDate: makeDate(2026, 12, 20),
            calendar: shanghaiCalendar
        )
        XCTAssertEqual(dec20.recencyThreads.first?.daysSinceLastActive, 1)
        XCTAssertEqual(dec20.recencyThreads.first?.activeDays[12], true)
        XCTAssertEqual(dec20.recencyThreads.first?.activeDays[13], false)
    }

    func testCategoryVisualTonesDifferentiatePrimaryCategoriesInLightAndDarkModes() {
        let primaryKinds: [MemoryOverviewSnapshot.CategoryCard.Kind] = [.projects, .people, .life, .topics]
        let tones = primaryKinds.map(MemoryCategoryVisualTone.tone(for:))

        // Every primary category has its own distinct surface, idle chip, and accent color in both appearances.
        XCTAssertEqual(Set(tones.map(\.light.surface.hex)).count, primaryKinds.count)
        XCTAssertEqual(Set(tones.map(\.light.chipFill.hex)).count, primaryKinds.count)
        XCTAssertEqual(Set(tones.map(\.light.accentInk.hex)).count, primaryKinds.count)

        XCTAssertEqual(Set(tones.map(\.dark.surface.hex)).count, primaryKinds.count)
        XCTAssertEqual(Set(tones.map(\.dark.chipFill.hex)).count, primaryKinds.count)
        XCTAssertEqual(Set(tones.map(\.dark.accentInk.hex)).count, primaryKinds.count)

        // CategoryCard exposes the matching semantic tone directly.
        let peopleCard = MemoryOverviewSnapshot.CategoryCard(
            id: "people",
            kind: .people,
            rawFolderSegment: "people",
            totalCount: 12,
            chips: []
        )
        XCTAssertEqual(peopleCard.visualTone, MemoryCategoryVisualTone.tone(for: .people))
        XCTAssertEqual(peopleCard.visualTone.tokens(dark: false), peopleCard.visualTone.light)
        XCTAssertEqual(peopleCard.visualTone.tokens(dark: true), peopleCard.visualTone.dark)
    }

    func testCategoryVisualTonesStayRestrainedLowSaturationAndHighContrast() {
        let allKinds: [MemoryOverviewSnapshot.CategoryCard.Kind] = [
            .projects, .people, .life, .topics, .journal, .core, .custom
        ]
        let lightCanvas = MemorySRGBColorToken(hex: 0xF6F6F4)

        for kind in allKinds {
            let tone = MemoryCategoryVisualTone.tone(for: kind)
            XCTAssertEqual(tone.kind, kind)

            // Light surfaces stay brighter than the warm rice-paper canvas with whisper-low saturation.
            XCTAssertGreaterThan(
                tone.light.surface.relativeLuminance,
                lightCanvas.relativeLuminance,
                "Light surface for \(kind) should remain luminous above the #F6F6F4 canvas"
            )
            XCTAssertLessThanOrEqual(
                tone.light.surface.hsvSaturation,
                0.08,
                "Light surface for \(kind) should stay restrained (<= 8% saturation)"
            )
            XCTAssertLessThanOrEqual(
                tone.light.chipFill.hsvSaturation,
                0.10,
                "Idle chip fill for \(kind) should stay soft and paper-like"
            )
            XCTAssertLessThanOrEqual(tone.light.border.opacity, 0.20)
            XCTAssertLessThanOrEqual(tone.light.chipSelectedFill.opacity, 0.22)
            XCTAssertLessThanOrEqual(tone.light.chipSelectedBorder.opacity, 0.40)

            // Dark surfaces stay deep charcoal with soft desaturated accent contrast.
            XCTAssertLessThanOrEqual(tone.dark.surface.relativeLuminance, 0.03)
            XCTAssertLessThanOrEqual(tone.dark.border.opacity, 0.24)
            XCTAssertLessThanOrEqual(tone.dark.chipSelectedFill.opacity, 0.25)

            // Legibility contrast for icon/label/selected chip ink against its own surface.
            XCTAssertGreaterThanOrEqual(
                tone.light.accentInk.contrastRatio(against: tone.light.surface),
                4.5,
                "Light accent ink for \(kind) must maintain >= 4.5:1 contrast"
            )
            XCTAssertGreaterThanOrEqual(
                tone.light.labelInk.contrastRatio(against: tone.light.surface),
                5.0,
                "Light category label for \(kind) must remain crisp"
            )
            XCTAssertGreaterThanOrEqual(
                tone.dark.accentInk.contrastRatio(against: tone.dark.surface),
                6.0,
                "Dark accent ink for \(kind) must maintain clear readability"
            )
        }
    }

    func testProjectsCategoryRetainsMoMoSignatureSlateBlue() {
        let projects = MemoryCategoryVisualTone.tone(for: .projects)
        XCTAssertEqual(projects.light.accentInk.hex, 0x566D82)
        XCTAssertEqual(projects.dark.accentInk.hex, 0x8FA7BE)
    }
}

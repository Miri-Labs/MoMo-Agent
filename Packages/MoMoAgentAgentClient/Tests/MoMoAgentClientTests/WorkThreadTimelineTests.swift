import Foundation
import Testing
@testable import MoMoAgentClient

@Suite("Orca Subthread Timeline & Protocol Tests")
struct WorkThreadTimelineTests {
    @Test("Strips momo-choices blocks from assistant turns while keeping prose intact")
    func stripsChoiceBlocks() {
        let raw = """
        查清楚啦：三条示例全是好评导致跳过负向反馈。

        ```momo-choices
        {"kind":"decision","title":"要不要直接修？","reply":"直接修"}
        ```
        """
        let cleaned = OrcaTimelineBuilder.stripChoiceBlocks(raw)
        #expect(cleaned == "查清楚啦：三条示例全是好评导致跳过负向反馈。")
        #expect(!cleaned.contains("momo-choices"))
    }

    @Test("Decodes rich Orca activity fields and thread_messages while staying backward-compatible with legacy payloads")
    func decodesRichAndLegacyWorkDetail() throws {
        let legacyJSON = """
        {
          "id": "superagent:tk-legacy",
          "ticket_id": "tk-legacy",
          "title": "旧版任务",
          "status": "completed",
          "status_label": "已完成",
          "origin_kind": "chat",
          "origin_label": "对话派发",
          "scope": "排查旧版日志",
          "summary": "排查完毕，无异常。",
          "cancellable": false,
          "activities": [
            {"id": "a1", "kind": "tool", "title": "读取文件 RemoteTaskRecoveryView.swift", "detail": "Apps/ClientUI/RemoteTaskRecoveryView.swift", "status": "completed", "timestamp": 1700000001}
          ]
        }
        """
        let legacy = try JSONDecoder().decode(ConversationWorkDetail.self, from: Data(legacyJSON.utf8))
        #expect(legacy.threadMessages.isEmpty)
        #expect(legacy.executionGeneration == 1)
        #expect(legacy.activities.count == 1)

        let work = ConversationWork(id: legacy.id, state: "completed", reportState: "reported", title: legacy.title)
        let snap = OrcaTimelineBuilder.build(from: legacy, fallbackWork: work)
        #expect(snap.turns.count == 2)
        #expect(snap.turns[0].role == .user)
        #expect(snap.turns[0].text == "排查旧版日志")
        #expect(snap.turns[1].role == .assistant)
        #expect(snap.turns[1].text == "排查完毕，无异常。")
        #expect(snap.turns[1].toolRun?.steps.count == 1)
        #expect(snap.turns[1].toolRun?.steps[0].icon == .eye)
        #expect(snap.turns[1].toolRun?.steps[0].verb == "读取")
        #expect(snap.turns[1].toolRun?.steps[0].target == "RemoteTaskRecoveryView.swift")
        #expect(snap.turns[1].toolRun?.steps[0].targetMono == true)
    }

    @Test("Groups reasoning and settled tool runs per turn and keeps active steps in liveRun")
    func multiTurnReasoningAndLiveRun() {
        let detail = ConversationWorkDetail(
            id: "superagent:tk-live",
            ticketID: "tk-live",
            title: "排查欧莱雅 POC 追问遗漏问题",
            status: "running",
            statusLabel: "正在执行",
            cancellable: true,
            turnCount: 2,
            stepCount: 4,
            activities: [
                .init(
                    id: "th-1", kind: "thought", title: "思考过程",
                    status: "completed", icon: "brain",
                    output: "先查反馈原文，再核对 Prompt 示例。", startedAt: 100, endedAt: 104, turn: 1
                ),
                .init(
                    id: "c1", kind: "tool", title: "读取反馈",
                    status: "completed", icon: "eye", verb: "读取", target: "loreal-poc.md",
                    targetMono: true, output: "负向体验被跳过", startedAt: 104, endedAt: 105, turn: 1
                ),
                .init(
                    id: "c2", kind: "tool", title: "运行校验",
                    status: "completed", icon: "terminal", verb: "运行", target: "inspect_sessions.py",
                    targetMono: true, command: "uv run python inspect_sessions.py", output: "2/3 skipped",
                    startedAt: 105, endedAt: 107, turn: 1
                ),
                .init(
                    id: "c3", kind: "tool", title: "搜索分支",
                    status: "completed", icon: "search", verb: "搜索", target: "probe_trigger",
                    targetMono: true, startedAt: 110, endedAt: 111, turn: 2
                ),
                .init(
                    id: "c4", kind: "tool", title: "核对方案",
                    status: "running", icon: "search", verb: "核对", target: "负向示例缺口",
                    startedAt: 111, turn: 2
                ),
            ],
            threadMessages: [
                .init(id: "u1", role: "user", text: "查一下欧莱雅为什么只追问好评", turn: 1, timestamp: 99),
                .init(id: "a1", role: "assistant", text: "初步看到三条示例全是好评，我继续拉试访记录核实。", turn: 1, timestamp: 108),
                .init(id: "u2", role: "user", text: "顺便把原话贴出来", turn: 2, timestamp: 109),
            ]
        )

        let work = ConversationWork(id: detail.id, state: "running", reportState: "pending", title: detail.title)
        let snap = OrcaTimelineBuilder.build(from: detail, fallbackWork: work)

        #expect(snap.isActive == true)
        #expect(snap.isStopped == false)
        #expect(snap.turns.count == 3)
        #expect(snap.turns[1].role == .assistant)
        #expect(snap.turns[1].reasoning?.durationSeconds == 4)
        #expect(snap.turns[1].reasoning?.body.contains("先查反馈原文") == true)
        #expect(snap.turns[1].toolRun?.isLive == false)
        #expect(snap.turns[1].toolRun?.steps.count == 2)
        #expect(snap.turns[1].toolRun?.sentence.contains("读取") == true)
        #expect(snap.turns[1].toolRun?.sentence.contains("运行") == true)

        #expect(snap.liveRun?.isLive == true)
        #expect(snap.liveRun?.steps.count == 2)
        #expect(snap.liveRun?.activeStep?.id == "c4")
        #expect(snap.liveRun?.steps.filter { $0.state == .done }.count == 1)
    }

    @Test("Marks in-flight steps as interrupted when work is stopped")
    func stoppedWorkMarksRunningStepsInterrupted() {
        let detail = ConversationWorkDetail(
            id: "superagent:tk-stop",
            ticketID: "tk-stop",
            title: "停止测试",
            status: "cancelled",
            statusLabel: "已停止",
            cancellable: false,
            turnCount: 1,
            stepCount: 2,
            activities: [
                .init(id: "c1", kind: "tool", title: "step 1", status: "completed", icon: "eye", verb: "读取", target: "a.swift", turn: 1),
                .init(id: "c2", kind: "tool", title: "step 2", status: "running", icon: "terminal", verb: "运行", target: "swift test", turn: 1),
            ],
            threadMessages: [
                .init(id: "u1", role: "user", text: "跑一下测试", turn: 1, timestamp: 100),
            ]
        )

        let work = ConversationWork(id: detail.id, state: "cancelled", reportState: "cancelled", title: detail.title)
        let snap = OrcaTimelineBuilder.build(from: detail, fallbackWork: work)
        #expect(snap.isActive == false)
        #expect(snap.isStopped == true)
        #expect(snap.liveRun?.steps.count == 2)
        #expect(snap.liveRun?.steps[0].state == .done)
        #expect(snap.liveRun?.steps[1].state == .interrupted)
        #expect(snap.liveRun?.hasInterruptedStep == true)
    }

    @Test("Aggregated sentence summarizes distinct icon buckets cleanly")
    func aggregatedSentenceFormatting() {
        let steps: [OrcaToolStep] = [
            .init(id: "1", icon: .eye, verb: "读取", target: "a", targetMono: true, meta: nil, command: nil, output: nil, outputIsProse: false, state: .done, startedAt: nil, endedAt: nil, turn: 1),
            .init(id: "2", icon: .eye, verb: "读取", target: "b", targetMono: true, meta: nil, command: nil, output: nil, outputIsProse: false, state: .done, startedAt: nil, endedAt: nil, turn: 1),
            .init(id: "3", icon: .search, verb: "搜索", target: "c", targetMono: true, meta: nil, command: nil, output: nil, outputIsProse: false, state: .done, startedAt: nil, endedAt: nil, turn: 1),
        ]
        let sentence = OrcaTimelineBuilder.aggregatedSentence(for: steps)
        #expect(sentence == "读取了 2 处、搜索了 1 次")
        let emptySentence = OrcaTimelineBuilder.aggregatedSentence(for: [])
        #expect(emptySentence == "已处理")
        #expect(!emptySentence.contains("步"))
    }

    @Test("Strips container-prefixed and backslash-escaped momo-choices fences via shared parser")
    func stripsEscapedAndBlockquotedChoiceBlocks() {
        let raw = """
        结论先行：只需保留默认方案。

        > ```momo\\-choices
        > {"kind":"decision","title":"应用吗？","reply":"应用"}
        > ```
        """
        let cleaned = OrcaTimelineBuilder.stripChoiceBlocks(raw)
        #expect(cleaned == "结论先行：只需保留默认方案。")
    }

    @Test("Keeps stopped turn-1 steps chronologically before turn-2 continuation instead of leaking into tail liveRun")
    func stoppedTurnOneThenContinuedTurnTwoStaysChronological() {
        let detail = ConversationWorkDetail(
            id: "superagent:tk-resume",
            ticketID: "tk-resume",
            title: "停止后续跑测试",
            status: "completed",
            statusLabel: "已完成",
            cancellable: false,
            turnCount: 2,
            stepCount: 3,
            activities: [
                .init(id: "s1", kind: "tool", title: "读文件", status: "completed", icon: "eye", verb: "读取", target: "a.swift", startedAt: 100, endedAt: 101, turn: 1),
                .init(id: "s2", kind: "tool", title: "跑测试", status: "interrupted", icon: "terminal", verb: "运行", target: "swift test", startedAt: 101, endedAt: 102, turn: 1),
                .init(id: "s3", kind: "tool", title: "补校验", status: "completed", icon: "search", verb: "搜索", target: "timeline", startedAt: 200, endedAt: 201, turn: 2),
            ],
            threadMessages: [
                .init(id: "u1", role: "user", text: "帮我跑全套校验", turn: 1, timestamp: 99),
                .init(id: "u2", role: "user", text: "换只读校验继续", turn: 2, timestamp: 199),
                .init(id: "a2", role: "assistant", text: "已按只读路径跑完，全部通过。", turn: 2, timestamp: 205),
            ]
        )

        let work = ConversationWork(id: detail.id, state: "completed", reportState: "reported", title: detail.title)
        let snap = OrcaTimelineBuilder.build(from: detail, fallbackWork: work)

        #expect(snap.liveRun == nil)
        #expect(snap.turns.count == 4)
        #expect(snap.turns[0].role == .user && snap.turns[0].text == "帮我跑全套校验")
        #expect(snap.turns[1].role == .assistant && snap.turns[1].text.isEmpty)
        #expect(snap.turns[1].toolRun?.steps.map(\.id) == ["s1", "s2"])
        #expect(snap.turns[1].toolRun?.hasInterruptedStep == true)
        #expect(snap.turns[2].role == .user && snap.turns[2].text == "换只读校验继续")
        #expect(snap.turns[3].role == .assistant && snap.turns[3].text == "已按只读路径跑完，全部通过。")
        #expect(snap.turns[3].toolRun?.steps.map(\.id) == ["s3"])
    }

    @Test("Orders mid-turn live follow-up after earlier turn assistant reply and merges turn gaps before assistant")
    func ordersMidTurnFollowupAndMergesTurnGaps() {
        let detail = ConversationWorkDetail(
            id: "superagent:tk-order",
            ticketID: "tk-order",
            title: "多轮归属边界",
            status: "completed",
            statusLabel: "已完成",
            cancellable: false,
            turnCount: 3,
            stepCount: 3,
            activities: [
                .init(id: "s1", kind: "tool", title: "step 1", status: "completed", icon: "eye", verb: "读取", target: "a.py", turn: 1),
                .init(id: "s2", kind: "tool", title: "step 2", status: "completed", icon: "search", verb: "搜索", target: "foo", turn: 2),
                .init(id: "s3", kind: "tool", title: "step 3", status: "completed", icon: "terminal", verb: "运行", target: "pytest", turn: 3),
            ],
            threadMessages: [
                .init(id: "u1", role: "user", text: "先查一下", turn: 1, timestamp: 10),
                // Mid-turn live attach inserted u2 (turn 2) before turn 1 assistant finished.
                .init(id: "u2", role: "user", text: "顺便跑个单测", turn: 2, timestamp: 12),
                .init(id: "a1", role: "assistant", text: "初步查到了。", turn: 1, timestamp: 14),
                // Assistant reply landed on turn 3 after a turn-2 step gap.
                .init(id: "a3", role: "assistant", text: "单测也全绿了。", turn: 3, timestamp: 20),
            ]
        )

        let work = ConversationWork(id: detail.id, state: "completed", reportState: "reported", title: detail.title)
        let snap = OrcaTimelineBuilder.build(from: detail, fallbackWork: work)

        #expect(snap.liveRun == nil)
        #expect(snap.turns.map(\.id) == ["u1", "a1", "u2", "a3"])
        #expect(snap.turns[1].toolRun?.steps.map(\.id) == ["s1"])
        #expect(snap.turns[3].toolRun?.steps.map(\.id) == ["s2", "s3"])
    }

    @Test("Surfaces failure report fallback for pre-fix failed work whose threadMessages only contains user seed")
    func preFixFailedWorkShowsFailureReasonFallback() {
        let detail = ConversationWorkDetail(
            id: "superagent:tk-legacy-fail",
            ticketID: "tk-legacy-fail",
            title: "历史失败任务",
            status: "failed",
            statusLabel: "执行中断",
            summary: "请求触发限流（429）",
            fullReport: "「历史失败任务」执行中断：请求触发限流（429）",
            cancellable: false,
            turnCount: 1,
            stepCount: 1,
            activities: [],
            threadMessages: [
                .init(id: "seed-tk-legacy-fail", role: "user", text: "帮我拉取本周数据", turn: 1, timestamp: 100),
            ]
        )
        let work = ConversationWork(id: detail.id, state: "failed", reportState: "failed", title: detail.title)
        let snap = OrcaTimelineBuilder.build(from: detail, fallbackWork: work)
        #expect(snap.isStopped == true)
        #expect(snap.turns.count == 2)
        #expect(snap.turns[1].role == .assistant)
        #expect(snap.turns[1].text.contains("429"))

        // Cancelled task with generic "已停止" should not duplicate footer text as an assistant bubble.
        let cancelled = ConversationWorkDetail(
            id: "superagent:tk-cancel-plain",
            ticketID: "tk-cancel-plain",
            title: "手动停止任务",
            status: "cancelled",
            statusLabel: "已停止",
            summary: "已停止",
            fullReport: "已停止",
            cancellable: false,
            turnCount: 1,
            stepCount: 0,
            activities: [],
            threadMessages: [
                .init(id: "seed-tk-cancel-plain", role: "user", text: "跑个检查", turn: 1, timestamp: 100),
            ]
        )
        let cancelSnap = OrcaTimelineBuilder.build(
            from: cancelled,
            fallbackWork: ConversationWork(id: cancelled.id, state: "cancelled", reportState: "cancelled", title: cancelled.title)
        )
        #expect(cancelSnap.turns.count == 1)
    }

    @Test("Treats blocked status as stopped and deduplicates echoed optimistic messages via shared helper")
    func blockedIsStoppedAndOptimisticDedupHelper() {
        let blocked = ConversationWorkDetail(
            id: "superagent:tk-blocked",
            ticketID: "tk-blocked",
            title: "等待确认",
            status: "blocked",
            statusLabel: "已暂停",
            cancellable: false,
            turnCount: 1,
            stepCount: 0,
            activities: [],
            threadMessages: [
                .init(id: "u1", role: "user", text: "发一封邮件", turn: 1, timestamp: 100),
                .init(id: "a1", role: "assistant", text: "请确认收件人邮箱。", turn: 1, timestamp: 105),
            ]
        )
        let snap = OrcaTimelineBuilder.build(
            from: blocked,
            fallbackWork: ConversationWork(id: blocked.id, state: "blocked", reportState: "reported", title: blocked.title)
        )
        #expect(snap.isStopped == true)
        #expect(snap.isActive == false)

        let optByID = ConversationWorkDetail.ThreadMessage(id: "u1", role: "user", text: "different", turn: 1, timestamp: 999)
        let optByText = ConversationWorkDetail.ThreadMessage(id: "opt-2", role: "user", text: " 发一封邮件 ", turn: 1, timestamp: 112)
        let optNew = ConversationWorkDetail.ThreadMessage(id: "opt-3", role: "user", text: "新消息", turn: 2, timestamp: 115)
        #expect(OrcaTimelineBuilder.isMessageEchoed(optByID, in: blocked.threadMessages) == true)
        #expect(OrcaTimelineBuilder.isMessageEchoed(optByText, in: blocked.threadMessages) == true)
        #expect(OrcaTimelineBuilder.isMessageEchoed(optNew, in: blocked.threadMessages) == false)
    }

    @Test("Reuses cached workOverview summary for workRef entry, prefers live work, and ignores stale active overview")
    func resolveCachedWorkReusesOverviewSummaryAndHandlesStaleActive() {
        var cachedDone = ConversationWork(id: "superagent:tk-done", state: "completed", reportState: "reported", title: "核查 HTML 附件")
        cachedDone.summary = "已定位四处根因并补发预览。"
        cachedDone.stepCount = 28

        var staleActive = ConversationWork(id: "superagent:tk-just-done", state: "running", reportState: "pending", title: "刚完成的任务")
        staleActive.summary = nil

        var liveRunning = ConversationWork(id: "superagent:tk-live", state: "running", reportState: "pending", title: nil)
        liveRunning.cancellable = true
        liveRunning.executionGeneration = 3

        var overviewRunning = ConversationWork(id: "superagent:tk-live", state: "running", reportState: "pending", title: "进行中任务")
        overviewRunning.summary = "正在跑测试"

        let overview = ConversationWorkOverview(
            attention: [],
            active: [staleActive, overviewRunning],
            recent: [cachedDone],
            skipped: []
        )

        // 1. Completed chat workRef hits cached overview.recent and preserves summary so preview renders immediately.
        let doneRef = ChatWorkReference(id: "superagent:tk-done", title: "核查 HTML 附件", status: "completed", stepCount: 28)
        let resolvedDone = RemoteTaskStore.resolveCachedWork(
            id: doneRef.id,
            backgroundWork: [],
            attentionWork: [],
            workOverview: overview,
            workRef: doneRef
        )
        #expect(resolvedDone.summary == "已定位四处根因并补发预览。")
        #expect(resolvedDone.isPending == false)
        let cachedSnap = OrcaTimelineBuilder.build(from: nil, fallbackWork: resolvedDone)
        #expect(cachedSnap.turns.count == 2)
        #expect(cachedSnap.turns[0].role == .user)
        #expect(cachedSnap.turns[1].role == .assistant)
        #expect(cachedSnap.turns[1].text == "已定位四处根因并补发预览。")

        // 2. Live backgroundWork wins over overview, backfilling missing summary from overview and title from workRef.
        let liveRef = ChatWorkReference(id: "superagent:tk-live", title: "实时任务标题", status: "running")
        let resolvedLive = RemoteTaskStore.resolveCachedWork(
            id: liveRef.id,
            backgroundWork: [liveRunning],
            attentionWork: [],
            workOverview: overview,
            workRef: liveRef
        )
        #expect(resolvedLive.executionGeneration == 3)
        #expect(resolvedLive.summary == "正在跑测试")
        #expect(resolvedLive.title == "实时任务标题")
        #expect(resolvedLive.isPending == true)

        // 3. Stale overview.active entry is ignored once chat workRef already reports a terminal status.
        let terminalRef = ChatWorkReference(id: "superagent:tk-just-done", title: "刚完成的任务", status: "completed", stepCount: 12, durationSeconds: 45)
        let resolvedJustDone = RemoteTaskStore.resolveCachedWork(
            id: terminalRef.id,
            backgroundWork: [],
            attentionWork: [],
            workOverview: overview,
            workRef: terminalRef
        )
        #expect(resolvedJustDone.state == "completed")
        #expect(resolvedJustDone.isPending == false)
        #expect(resolvedJustDone.stepCount == 12)
        #expect(resolvedJustDone.durationSeconds == 45)
        let noSummarySnap = OrcaTimelineBuilder.build(from: nil, fallbackWork: resolvedJustDone)
        #expect(noSummarySnap.turns.count == 1)

        // 4. Uncached running workRef gets reportState="pending" rather than hardcoded "reported".
        let runningRef = ChatWorkReference(id: "superagent:tk-uncached-run", title: "未缓存运行任务", status: "running")
        let resolvedUncachedRun = RemoteTaskStore.resolveCachedWork(
            id: runningRef.id,
            backgroundWork: [],
            attentionWork: [],
            workOverview: nil,
            workRef: runningRef
        )
        #expect(resolvedUncachedRun.isPending == true)
        #expect(resolvedUncachedRun.title == "未缓存运行任务")

        // 5. Fresh overview.attention wins over stale overview.recent when the same ID appears in both.
        var freshAttention = ConversationWork(id: "superagent:tk-done", state: "blocked", reportState: "reported", title: "核查 HTML 附件")
        freshAttention.summary = "需要确认后继续。"
        let overlapOverview = ConversationWorkOverview(
            attention: [freshAttention],
            active: [],
            recent: [cachedDone],
            skipped: []
        )
        let resolvedOverlap = RemoteTaskStore.resolveCachedWork(
            id: "superagent:tk-done",
            backgroundWork: [],
            attentionWork: [],
            workOverview: overlapOverview,
            workRef: doneRef
        )
        #expect(resolvedOverlap.state == "blocked")
        #expect(resolvedOverlap.summary == "需要确认后继续。")
    }
}

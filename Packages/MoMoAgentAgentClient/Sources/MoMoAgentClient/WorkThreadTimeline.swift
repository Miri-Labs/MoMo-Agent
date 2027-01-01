import Foundation

public enum OrcaToolIcon: String, Sendable, Equatable {
    case eye
    case search
    case terminal
    case pencil
    case globe
    case bot
    case brain

    public init(rawIcon: String?) {
        switch (rawIcon ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "eye": self = .eye
        case "search": self = .search
        case "terminal": self = .terminal
        case "pencil": self = .pencil
        case "globe": self = .globe
        case "bot": self = .bot
        case "brain": self = .brain
        default: self = .terminal
        }
    }
}

public enum OrcaStepState: String, Sendable, Equatable {
    case running
    case done
    case interrupted
    case failed
}

public struct OrcaToolStep: Sendable, Equatable, Identifiable {
    public let id: String
    public let icon: OrcaToolIcon
    public let verb: String
    public let target: String
    public let targetMono: Bool
    public let meta: String?
    public let command: String?
    public let output: String?
    public let outputIsProse: Bool
    public let state: OrcaStepState
    public let startedAt: Double?
    public let endedAt: Double?
    public let turn: Int

    public var hasDetail: Bool {
        !(command ?? "").isEmpty || !(output ?? "").isEmpty
    }
}

public struct OrcaReasoningBlock: Sendable, Equatable, Identifiable {
    public let id: String
    public let body: String
    public let durationSeconds: Int?
    public let isLive: Bool
    public let startedAt: Double?
    public let turn: Int
}

public struct OrcaToolRun: Sendable, Equatable, Identifiable {
    public let id: String
    public let icon: OrcaToolIcon
    public let sentence: String
    public let steps: [OrcaToolStep]
    public let isLive: Bool
    public let startedAt: Double?

    public var activeStep: OrcaToolStep? {
        steps.last(where: { $0.state == .running })
    }

    public var hasInterruptedStep: Bool {
        steps.contains(where: { $0.state == .interrupted || $0.state == .failed })
    }
}

public struct OrcaThreadTurn: Sendable, Equatable, Identifiable {
    public enum Role: String, Sendable, Equatable {
        case user
        case assistant
    }

    public let id: String
    public let role: Role
    public let text: String
    public let turn: Int
    public let timestamp: Double?
    public let reasoning: OrcaReasoningBlock?
    public let toolRun: OrcaToolRun?
}

public struct OrcaThreadSnapshot: Sendable, Equatable {
    public let turns: [OrcaThreadTurn]
    public let liveReasoning: OrcaReasoningBlock?
    public let liveRun: OrcaToolRun?
    public let attachments: [AgentAttachment]
    public let isActive: Bool
    public let isStopped: Bool
}

public enum OrcaTimelineBuilder {
    /// Strip ` ```momo-choices ... ``` ` fenced blocks so autonomous subthreads strictly never show choice cards.
    public static func stripChoiceBlocks(_ raw: String) -> String {
        ChatReplyReference.stripMomoChoicesBlocks(raw)
    }

    /// Infer clean Orca step fields for both rich v2 activities and legacy title/detail activities.
    public static func makeToolStep(from item: ConversationWorkDetail.ActivityItem, workStopped: Bool) -> OrcaToolStep {
        let stepState: OrcaStepState
        switch item.status.lowercased() {
        case "running", "in_progress":
            stepState = workStopped ? .interrupted : .running
        case "interrupted", "cancelled":
            stepState = .interrupted
        case "failed", "error":
            stepState = .failed
        default:
            stepState = .done
        }

        let resolvedTurn = max(1, item.turn ?? 1)
        let startedAt = item.startedAt ?? item.timestamp

        if let rawIcon = item.icon, let rawVerb = item.verb, !rawVerb.isEmpty,
           let rawTarget = item.target, !rawTarget.isEmpty {
            let command = item.command?.trimmingCharacters(in: .whitespacesAndNewlines)
            let output = item.output?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackDetail = (command == nil && output == nil)
                ? item.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            let effectiveOutput = (output?.isEmpty == false ? output : nil) ?? (fallbackDetail?.isEmpty == false ? fallbackDetail : nil)
            let isProse = (command == nil || command!.isEmpty) && !item.targetMono
            return OrcaToolStep(
                id: item.id,
                icon: OrcaToolIcon(rawIcon: rawIcon),
                verb: rawVerb,
                target: rawTarget,
                targetMono: item.targetMono,
                meta: item.meta,
                command: command?.isEmpty == false ? command : nil,
                output: effectiveOutput,
                outputIsProse: isProse,
                state: stepState,
                startedAt: startedAt,
                endedAt: item.endedAt,
                turn: resolvedTurn
            )
        }

        // Legacy activity fallback parser.
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = item.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = title.lowercased()

        let icon: OrcaToolIcon
        let verb: String
        var target = title
        var mono = false
        var command: String? = nil
        var output: String? = detail?.isEmpty == false ? detail : nil

        if title.hasPrefix("读取文件 ") {
            icon = .eye; verb = "读取"; target = String(title.dropFirst("读取文件 ".count)); mono = true
        } else if title.hasPrefix("读取上下文 ") {
            icon = .eye; verb = "读取"; target = String(title.dropFirst("读取上下文 ".count))
        } else if title.hasPrefix("写入文件 ") {
            icon = .pencil; verb = "写入"; target = String(title.dropFirst("写入文件 ".count)); mono = true
        } else if title.hasPrefix("修改文件 ") {
            icon = .pencil; verb = "修改"; target = String(title.dropFirst("修改文件 ".count)); mono = true
        } else if title.hasPrefix("检索内容 ") {
            icon = .search; verb = "搜索"; target = String(title.dropFirst("检索内容 ".count)); mono = true
        } else if title.hasPrefix("查找文件 ") {
            icon = .search; verb = "查找"; target = String(title.dropFirst("查找文件 ".count)); mono = true
        } else if title.hasPrefix("运行命令：") {
            icon = .terminal; verb = "运行"; target = String(title.dropFirst("运行命令：".count)); mono = true
            command = detail?.isEmpty == false ? detail : target
            output = nil
        } else if title.hasPrefix("派发子任务：") {
            icon = .bot; verb = "派发"; target = String(title.dropFirst("派发子任务：".count))
        } else if low.contains("web") || low.contains("http") || low.contains("fetch") {
            icon = .globe; verb = "查证"
        } else if low.contains("read") || low.contains("view") || low.contains("读取") {
            icon = .eye; verb = "读取"
        } else if low.contains("search") || low.contains("grep") || low.contains("搜索") || low.contains("检索") {
            icon = .search; verb = "搜索"
        } else if low.contains("edit") || low.contains("write") || low.contains("写入") || low.contains("修改") {
            icon = .pencil; verb = "修改"
        } else if item.kind == "subagent" || item.kind == "report" {
            icon = .bot; verb = item.kind == "report" ? "结案" : "派发"
        } else {
            icon = .terminal; verb = "运行"
            if let d = detail, !d.isEmpty {
                command = d
                output = nil
            }
        }

        return OrcaToolStep(
            id: item.id,
            icon: icon,
            verb: verb,
            target: target.isEmpty ? title : target,
            targetMono: mono,
            meta: nil,
            command: command,
            output: output,
            outputIsProse: command == nil && !mono,
            state: stepState,
            startedAt: startedAt,
            endedAt: item.endedAt,
            turn: resolvedTurn
        )
    }

    /// Build Orca-style natural Chinese summary sentence for a settled group of tool steps.
    public static func aggregatedSentence(for steps: [OrcaToolStep]) -> String {
        guard !steps.isEmpty else { return String(localized: "已处理") }
        var order: [OrcaToolIcon] = []
        var counts: [OrcaToolIcon: Int] = [:]
        for step in steps {
            if counts[step.icon] == nil { order.append(step.icon) }
            counts[step.icon, default: 0] += 1
        }
        let clauses: [String] = order.prefix(3).compactMap { icon in
            guard let n = counts[icon], n > 0 else { return nil }
            switch icon {
            case .eye: return String(localized: "读取了 \(n) 处")
            case .search: return String(localized: "搜索了 \(n) 次")
            case .terminal: return String(localized: "运行了 \(n) 条命令")
            case .pencil: return String(localized: "更新了 \(n) 处")
            case .globe: return String(localized: "联网查证了 \(n) 次")
            case .bot: return String(localized: "调用了 \(n) 次协作")
            case .brain: return String(localized: "思考了 \(n) 次")
            }
        }
        return clauses.joined(separator: "、")
    }

    /// Shared deduplication predicate for locally optimistic user messages vs server-echoed thread messages.
    public static func isMessageEchoed(
        _ optimistic: ConversationWorkDetail.ThreadMessage,
        in messages: [ConversationWorkDetail.ThreadMessage]
    ) -> Bool {
        if messages.contains(where: { $0.id == optimistic.id }) {
            return true
        }
        let cleanText = optimistic.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return messages.contains {
            $0.role == "user"
                && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == cleanText
                && abs(($0.timestamp ?? 0) - (optimistic.timestamp ?? 0)) < 30
        }
    }

    public static func build(
        from detail: ConversationWorkDetail?,
        fallbackWork: ConversationWork,
        optimisticUserMessages: [ConversationWorkDetail.ThreadMessage] = []
    ) -> OrcaThreadSnapshot {
        let status = (detail?.status ?? fallbackWork.state).lowercased()
        let isActive = detail?.isActive ?? fallbackWork.isPending
        let isStopped = ["cancelled", "failed", "interrupted", "incomplete", "blocked"].contains(status)

        // 1. Collect chronological messages (preferring real persisted thread_messages, falling back to legacy fields).
        var rawMessages = detail?.threadMessages ?? []
        if rawMessages.isEmpty {
            let userSeed = (detail?.triggerPreview ?? detail?.scope ?? fallbackWork.title ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !userSeed.isEmpty {
                rawMessages.append(ConversationWorkDetail.ThreadMessage(
                    id: "seed-\(fallbackWork.id)",
                    role: "user",
                    text: userSeed,
                    turn: 1,
                    timestamp: detail?.createdAt ?? fallbackWork.createdAt
                ))
            }
            let reportBody = stripChoiceBlocks(detail?.fullReport ?? detail?.summary ?? fallbackWork.summary ?? "")
            if !isActive && !reportBody.isEmpty {
                let finalTurn = max(1, detail?.turnCount ?? 1)
                rawMessages.append(ConversationWorkDetail.ThreadMessage(
                    id: "asst-\(fallbackWork.id)",
                    role: "assistant",
                    text: reportBody,
                    turn: finalTurn,
                    timestamp: detail?.endedAt ?? detail?.updatedAt ?? fallbackWork.updatedAt
                ))
            }
        } else if !isActive && isStopped && rawMessages.last?.role == "user" {
            // Defense-in-depth for pre-fix failed/interrupted records where thread_messages only holds the user seed.
            let reportBody = stripChoiceBlocks(detail?.fullReport ?? detail?.summary ?? fallbackWork.summary ?? "")
            let lastAssistantText = rawMessages.last(where: { $0.role == "assistant" })?.text
            if !reportBody.isEmpty && reportBody != "已停止" && reportBody != lastAssistantText {
                rawMessages.append(ConversationWorkDetail.ThreadMessage(
                    id: "asst-\(fallbackWork.id)-fallback",
                    role: "assistant",
                    text: reportBody,
                    turn: max(1, rawMessages.last?.turn ?? detail?.turnCount ?? 1),
                    timestamp: detail?.endedAt ?? detail?.updatedAt ?? fallbackWork.updatedAt
                ))
            }
        }

        // Merge any optimistic locally-sent user messages not yet echoed by server poll.
        for opt in optimisticUserMessages where !isMessageEchoed(opt, in: rawMessages) {
            rawMessages.append(opt)
        }

        // Stably order messages by turn (preserving arrival order within the same turn) so
        // mid-turn live follow-ups stay chronologically after the earlier turn's assistant reply.
        let orderedMessages = rawMessages.enumerated()
            .sorted { lhs, rhs in
                let lt = max(1, lhs.element.turn), rt = max(1, rhs.element.turn)
                return lt != rt ? lt < rt : lhs.offset < rhs.offset
            }
            .map(\.element)

        // 2. Partition activities into reasoning blocks & tool steps by turn.
        var thoughtsByTurn: [Int: [ConversationWorkDetail.ActivityItem]] = [:]
        var stepsByTurn: [Int: [OrcaToolStep]] = [:]
        for act in detail?.activities ?? [] {
            let t = max(1, act.turn ?? 1)
            if act.kind == "thought" || act.icon == "brain" {
                thoughtsByTurn[t, default: []].append(act)
            } else {
                stepsByTurn[t, default: []].append(makeToolStep(from: act, workStopped: isStopped))
            }
        }

        func makeReasoning(for turn: Int, items: [ConversationWorkDetail.ActivityItem], settled: Bool) -> OrcaReasoningBlock? {
            let parts = items.compactMap { ($0.output ?? $0.detail ?? $0.title).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != "思考过程" }
            let body = parts.joined(separator: "\n\n")
            let isLive = !settled && isActive && items.contains(where: { $0.status == "running" || $0.status == "in_progress" })
            guard !body.isEmpty || isLive else { return nil }
            let started = items.compactMap { $0.startedAt ?? $0.timestamp }.min()
            let ended = items.compactMap { $0.endedAt ?? $0.timestamp }.max()
            let dur: Int?
            if let s = started, let e = ended, e >= s {
                dur = max(1, Int(round(e - s)))
            } else {
                dur = nil
            }
            return OrcaReasoningBlock(
                id: "reason-\(fallbackWork.id)-t\(turn)",
                body: body,
                durationSeconds: dur,
                isLive: isLive,
                startedAt: started,
                turn: turn
            )
        }

        // 3. Attach settled reasoning + toolRun to their corresponding turns in chronological order.
        var consumedThoughtTurns: Set<Int> = []
        var consumedStepTurns: Set<Int> = []
        var turns: [OrcaThreadTurn] = []

        func consumeTurns(upTo maxTurn: Int, settleRunningAs: OrcaStepState?) -> (OrcaReasoningBlock?, OrcaToolRun?) {
            let thoughtTurns = thoughtsByTurn.keys.filter { $0 <= maxTurn && !consumedThoughtTurns.contains($0) }.sorted()
            let stepTurns = stepsByTurn.keys.filter { $0 <= maxTurn && !consumedStepTurns.contains($0) }.sorted()

            let reasoningItems = thoughtTurns.flatMap { thoughtsByTurn[$0] ?? [] }
            let reasoning = reasoningItems.isEmpty ? nil : makeReasoning(for: maxTurn, items: reasoningItems, settled: true)
            if !thoughtTurns.isEmpty { consumedThoughtTurns.formUnion(thoughtTurns) }

            let rawSteps = stepTurns.flatMap { stepsByTurn[$0] ?? [] }
            var toolRun: OrcaToolRun? = nil
            if !rawSteps.isEmpty {
                let resolvedSteps: [OrcaToolStep] = rawSteps.map { step in
                    guard step.state == .running, let targetState = settleRunningAs else { return step }
                    return OrcaToolStep(
                        id: step.id, icon: step.icon, verb: step.verb, target: step.target,
                        targetMono: step.targetMono, meta: step.meta, command: step.command,
                        output: step.output, outputIsProse: step.outputIsProse, state: targetState,
                        startedAt: step.startedAt, endedAt: step.endedAt, turn: step.turn
                    )
                }
                consumedStepTurns.formUnion(stepTurns)
                toolRun = OrcaToolRun(
                    id: "run-\(fallbackWork.id)-t\(maxTurn)",
                    icon: resolvedSteps.first?.icon ?? .eye,
                    sentence: aggregatedSentence(for: resolvedSteps),
                    steps: resolvedSteps,
                    isLive: false,
                    startedAt: resolvedSteps.compactMap(\.startedAt).min()
                )
            }
            return (reasoning, toolRun)
        }

        for msg in orderedMessages {
            let isUser = msg.role == "user"
            let cleanText = isUser
                ? msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                : stripChoiceBlocks(msg.text)
            guard !cleanText.isEmpty else { continue }
            let t = max(1, msg.turn)

            if isUser {
                // Flush any earlier stopped/settled turn that had steps but no assistant message
                // (e.g. turn 1 stopped, then user continued on turn 2) so it stays chronologically before this bubble.
                if t > 1 {
                    let earlierStepTurns = stepsByTurn.keys.filter { $0 < t && !consumedStepTurns.contains($0) }.sorted()
                    let earlierThoughtTurns = thoughtsByTurn.keys.filter { $0 < t && !consumedThoughtTurns.contains($0) }.sorted()
                    let hasLiveEarlierStep = earlierStepTurns.contains { turnKey in
                        (stepsByTurn[turnKey] ?? []).contains { $0.state == .running }
                    }
                    let hasLiveEarlierThought = isActive && earlierThoughtTurns.contains { turnKey in
                        (thoughtsByTurn[turnKey] ?? []).contains { $0.status == "running" || $0.status == "in_progress" }
                    }
                    if (!earlierStepTurns.isEmpty || !earlierThoughtTurns.isEmpty) && !hasLiveEarlierStep && !hasLiveEarlierThought {
                        let flushTurn = max(earlierStepTurns.last ?? 1, earlierThoughtTurns.last ?? 1)
                        let (earlierReason, earlierRun) = consumeTurns(upTo: flushTurn, settleRunningAs: .interrupted)
                        if earlierReason != nil || earlierRun != nil {
                            turns.append(OrcaThreadTurn(
                                id: "steps-\(fallbackWork.id)-t\(flushTurn)",
                                role: .assistant,
                                text: "",
                                turn: flushTurn,
                                timestamp: earlierRun?.startedAt ?? earlierReason?.startedAt,
                                reasoning: earlierReason,
                                toolRun: earlierRun
                            ))
                        }
                    }
                }
                turns.append(OrcaThreadTurn(
                    id: msg.id,
                    role: .user,
                    text: cleanText,
                    turn: t,
                    timestamp: msg.timestamp,
                    reasoning: nil,
                    toolRun: nil
                ))
            } else {
                let (reasoning, toolRun) = consumeTurns(upTo: t, settleRunningAs: .done)
                turns.append(OrcaThreadTurn(
                    id: msg.id,
                    role: .assistant,
                    text: cleanText,
                    turn: t,
                    timestamp: msg.timestamp,
                    reasoning: reasoning,
                    toolRun: toolRun
                ))
            }
        }

        // 4. Remaining unconsumed reasoning & tool steps belong to the live / interrupted tail run.
        let unconsumedTurns = Set(stepsByTurn.keys).subtracting(consumedStepTurns).sorted()
        let tailSteps = unconsumedTurns.flatMap { stepsByTurn[$0] ?? [] }

        let unconsumedThoughtTurns = Set(thoughtsByTurn.keys).subtracting(consumedThoughtTurns).sorted()
        let liveReasoning: OrcaReasoningBlock? = unconsumedThoughtTurns.last.flatMap { t in
            thoughtsByTurn[t].flatMap { makeReasoning(for: t, items: $0, settled: false) }
        }

        let liveRun: OrcaToolRun?
        if !tailSteps.isEmpty {
            let activeOrFirstIcon = tailSteps.last(where: { $0.state == .running })?.icon
                ?? tailSteps.first?.icon
                ?? .terminal
            let runStarted = tailSteps.compactMap(\.startedAt).min()
                ?? detail?.updatedAt
                ?? detail?.createdAt
            liveRun = OrcaToolRun(
                id: "live-\(fallbackWork.id)",
                icon: activeOrFirstIcon,
                sentence: aggregatedSentence(for: tailSteps),
                steps: tailSteps,
                isLive: isActive,
                startedAt: runStarted
            )
        } else {
            liveRun = nil
        }

        return OrcaThreadSnapshot(
            turns: turns,
            liveReasoning: liveReasoning,
            liveRun: liveRun,
            attachments: detail?.attachments ?? [],
            isActive: isActive,
            isStopped: isStopped
        )
    }
}

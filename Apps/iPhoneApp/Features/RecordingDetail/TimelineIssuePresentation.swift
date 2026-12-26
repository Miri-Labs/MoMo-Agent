import Foundation
import MoMoArchive
import MoMoContracts

struct TimelineIssuePresentation: Identifiable {
    let issue: TimelineIssue
    let mergedEnd: Date?

    init(issue: TimelineIssue, mergedEnd: Date? = nil) {
        self.issue = issue
        self.mergedEnd = mergedEnd
    }

    private var frames: FrameRange { issue.source.frames }

    var id: String {
        if let mergedEnd {
            return "\(issue.id)/\(frames.start)/\(frames.end)/\(Int64(mergedEnd.timeIntervalSince1970.rounded()))"
        }
        return "\(issue.id)/\(frames.start)/\(frames.end)"
    }
    var start: Date { issue.source.wallClockAnchor.addingTimeInterval(Double(frames.start) / issue.source.timebaseHz) }
    var end: Date { mergedEnd ?? issue.source.wallClockAnchor.addingTimeInterval(Double(frames.end) / issue.source.timebaseHz) }
    var isPendingWaiting: Bool {
        issue.kind == .waitingForAnalysis || issue.kind == .waitingForTranscription || issue.kind == .waitingForSync
    }
    var title: String {
        switch issue.kind {
        case .waitingForSync: return String(localized: "等待同步")
        case .waitingForAnalysis: return String(localized: "等待转录")
        case .waitingForTranscription: return String(localized: "正在整理文字")
        case .transcriptionFailed: return String(localized: "这一段未能整理")
        case .audioUnavailable: return String(localized: "原音不可用")
        case .transcriptUnavailable: return String(localized: "文字暂不可读")
        }
    }
    var explanation: String {
        if let reason = issue.failureReason {
            switch reason {
            case .speechProcessing: return String(localized: "语音处理未能完成")
            case .audioRead: return String(localized: "无法读取这段原音")
            case .archiveStorage: return String(localized: "本地存档写入未完成")
            case .unspecified: return String(localized: "转录未能完成")
            }
        }
        switch issue.kind {
        case .waitingForSync: return String(localized: "同步后自动转录")
        case .waitingForAnalysis, .waitingForTranscription: return String(localized: "转录完成后，文字会显示在这里。")
        case .transcriptionFailed: return String(localized: "转录未能完成")
        case .audioUnavailable: return String(localized: "原音未同步或已清理")
        case .transcriptUnavailable: return String(localized: "本地导出文件与记录不一致，恢复后可继续查看。")
        }
    }
    var retryTitle: String { String(localized: "重试这一段") }

    static func rows(for window: TimelineWindow) -> [Self] {
        // Coalesce adjacent same-kind waiting issues (including across epoch boundaries within one window)
        // so consecutive untranscribed chunks always present as one clean status block instead of N identical rows.
        let sorted = window.issues.sorted { $0.start < $1.start }
        var coalesced: [Self] = []
        coalesced.reserveCapacity(sorted.count)
        for issue in sorted {
            let candidate = Self(issue: issue)
            if let last = coalesced.last,
               last.issue.kind == candidate.issue.kind,
               (last.isPendingWaiting && candidate.isPendingWaiting
                || (last.issue.kind == .transcriptionFailed
                    && last.issue.source.sessionID == candidate.issue.source.sessionID)),
               candidate.start.timeIntervalSince(last.end) <= 5.0 {
                let extendedEnd = max(last.end, candidate.end)
                coalesced[coalesced.count - 1] = Self(
                    issue: last.issue,
                    mergedEnd: extendedEnd
                )
            } else {
                coalesced.append(candidate)
            }
        }
        return coalesced
    }
}

enum TimelineDetailEntry: Identifiable {
    enum ID: Hashable { case paragraph(UUID), issue(String) }
    case paragraph(TranscriptReadingTurn)
    case issue(TimelineIssuePresentation)
    var id: ID {
        switch self {
        case .paragraph(let value): .paragraph(value.id)
        case .issue(let value): .issue(value.id)
        }
    }
    private var start: Date {
        switch self {
        case .paragraph(let value): value.recordedAt
        case .issue(let value): value.start
        }
    }
    static func ordered(window: TimelineWindow, issues: [TimelineIssuePresentation]) -> [Self] {
        (TranscriptReadingTurn.group(window.paragraphs, breaks: issues.map(\.start)).map(Self.paragraph) + issues.map(Self.issue))
            .sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                // Keep readable text first at a shared timestamp; IDs are stable across refreshes.
                switch ($0, $1) {
                case (.paragraph(let left), .paragraph(let right)): return left.id.uuidString < right.id.uuidString
                case (.paragraph, .issue): return true
                case (.issue, .paragraph): return false
                case (.issue(let left), .issue(let right)): return left.id < right.id
                }
            }
    }
}

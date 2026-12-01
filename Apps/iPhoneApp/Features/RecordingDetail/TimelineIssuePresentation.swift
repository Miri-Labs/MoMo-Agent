import Foundation
import MoMoArchive
import MoMoContracts

/// Presentation keeps the authoritative issue ID when a native failure narrows its range.
struct TimelineIssuePresentation: Identifiable {
    let issue: TimelineIssue
    let frames: FrameRange
    let failure: TimelineIssue.FailureReason?
    let mergedEnd: Date?

    init(issue: TimelineIssue, frames: FrameRange, failure: TimelineIssue.FailureReason?, mergedEnd: Date? = nil) {
        self.issue = issue
        self.frames = frames
        self.failure = failure
        self.mergedEnd = mergedEnd
    }

    var id: String {
        if let mergedEnd {
            return "\(issue.id)/\(frames.start)/\(frames.end)/\(Int64(mergedEnd.timeIntervalSince1970.rounded()))"
        }
        return "\(issue.id)/\(frames.start)/\(frames.end)"
    }
    var start: Date { issue.source.wallClockAnchor.addingTimeInterval(Double(frames.start) / issue.source.timebaseHz) }
    var end: Date { mergedEnd ?? issue.source.wallClockAnchor.addingTimeInterval(Double(frames.end) / issue.source.timebaseHz) }
    var isPendingWaiting: Bool {
        failure == nil && (issue.kind == .waitingForAnalysis || issue.kind == .waitingForTranscription || issue.kind == .waitingForSync)
    }
    var title: String {
        if failure != nil { return String(localized: "这一段未能整理") }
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
        if let reason = failure ?? issue.failureReason {
            switch reason {
            case .speechProcessing: return String(localized: "语音处理未完成；已有文字和原音保留。")
            case .audioRead: return String(localized: "访问这部分音频文件时未完成处理；已有文字保留。")
            case .archiveStorage: return String(localized: "这部分本地档案处理未完成；已有内容保留。")
            case .unspecified: return String(localized: "这部分处理未完成；已有内容保留。")
            }
        }
        switch issue.kind {
        case .waitingForSync: return String(localized: "原音同步后会自动转录。")
        case .waitingForAnalysis: return String(localized: "转录完成后，文字会显示在这里。")
        case .waitingForTranscription: return String(localized: "转录完成后，文字会显示在这里。")
        case .transcriptionFailed: return String(localized: "这部分处理未完成；已有文字和原音保留。")
        case .audioUnavailable: return String(localized: "这部分原音文件目前不可用；已有文字仍可阅读。")
        case .transcriptUnavailable: return String(localized: "这段录音的本地导出文件与记录不一致，恢复或确认文件版本后即可继续显示文字。")
        }
    }
    var retryTitle: String { failure != nil || issue.kind == .transcriptionFailed ? String(localized: "重试这一段") : String(localized: "整理这一段") }

    static func rows(for window: TimelineWindow) -> [Self] {
        // Coalesce adjacent same-kind waiting issues (including across epoch boundaries within one window)
        // so consecutive untranscribed chunks always present as one clean status block instead of N identical rows.
        let sorted = window.issues.sorted { $0.start < $1.start }
        var coalesced: [Self] = []
        coalesced.reserveCapacity(sorted.count)
        for issue in sorted {
            let candidate = Self(issue: issue, frames: issue.source.frames, failure: nil)
            if let last = coalesced.last,
               last.issue.kind == candidate.issue.kind,
               (last.isPendingWaiting && candidate.isPendingWaiting
                || (last.issue.kind == .transcriptionFailed
                    && last.issue.source.sessionID == candidate.issue.source.sessionID)),
               candidate.start.timeIntervalSince(last.end) <= 5.0 {
                let extendedEnd = max(last.end, candidate.end)
                coalesced[coalesced.count - 1] = Self(
                    issue: last.issue,
                    frames: last.frames,
                    failure: last.failure,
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

import CryptoKit
import Foundation
import Observation
import MoMoAgentClient
import MoMoArchive

/// A thin frontend cache/puller for Mac-computed recording summaries.
/// Resolves already-finished Mac summaries in one lightweight batch RPC (zero transcript upload),
/// and only falls back to uploading transcript text for windows Mac has not seen yet.
@MainActor @Observable
final class PhoneRecordingSummaries {
    private(set) var failure: String?
    @ObservationIgnored var onChanged: (() -> Void)?
    @ObservationIgnored var onAuthenticationRequired: ((Error) -> Void)?
    @ObservationIgnored private let archive: ArchiveStore
    @ObservationIgnored private let client: AgentClient
    @ObservationIgnored private let file: URL
    @ObservationIgnored private var saved: State
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var active = false
    nonisolated private static let terminalStates: Set<String> = ["done", "needs_review", "superseded"]

    nonisolated private static func isTerminal(_ state: String?) -> Bool {
        guard let state else { return false }
        return terminalStates.contains(state)
    }

    nonisolated private static func textFingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private struct Item: Codable {
        let windowID: TimelineWindowID
        var window: TimelineWindow?
        var receipt: RemoteSummaryReceipt?

        init(window: TimelineWindow, receipt: RemoteSummaryReceipt? = nil) {
            self.windowID = window.id
            self.window = PhoneRecordingSummaries.isTerminal(receipt?.state) ? nil : window
            self.receipt = receipt
        }

        private enum CodingKeys: String, CodingKey {
            case windowID, window, receipt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let decodedReceipt = try container.decodeIfPresent(RemoteSummaryReceipt.self, forKey: .receipt)
            let decodedWindow = try container.decodeIfPresent(TimelineWindow.self, forKey: .window)
            if let explicitID = try container.decodeIfPresent(TimelineWindowID.self, forKey: .windowID) {
                self.windowID = explicitID
            } else if let decodedWindow {
                self.windowID = decodedWindow.id
            } else {
                throw DecodingError.keyNotFound(
                    CodingKeys.windowID,
                    DecodingError.Context(codingPath: container.codingPath, debugDescription: "Missing windowID and window")
                )
            }
            self.receipt = decodedReceipt
            self.window = PhoneRecordingSummaries.isTerminal(decodedReceipt?.state) ? nil : decodedWindow
        }
    }
    private struct State: Codable {
        let libraryID: UUID
        let connection: AgentConnection
        var items: [String: Item] = [:]
    }
    private var hasActiveItems: Bool {
        saved.items.values.contains { $0.window != nil && !Self.isTerminal($0.receipt?.state) }
    }
    init(directory: URL, archive: ArchiveStore, connection: AgentConnection, client: AgentClient) throws {
        self.archive = archive; self.client = client
        file = directory.appendingPathComponent("recording-summaries.json")
        if FileManager.default.fileExists(atPath: file.path) {
            let rawData = try Data(contentsOf: file)
            saved = try JSONDecoder().decode(State.self, from: rawData)
            guard saved.libraryID == archive.libraryInstanceID, saved.connection.hasSameIdentity(as: connection) else {
                throw PhoneContextSync.SyncError.identity
            }
            // Compact legacy multi-MB files that retained full TimelineWindow payloads on terminal items.
            if rawData.count > 256 * 1024 {
                try? commit(saved)
            }
        } else { saved = State(libraryID: archive.libraryInstanceID, connection: connection) }
    }

    func cachedSummaries(for revisions: [String]) -> [String: String] {
        var result: [String: String] = [:]
        for revision in revisions {
            if let receipt = saved.items[revision]?.receipt,
               receipt.state == "done",
               let text = receipt.text, !text.isEmpty {
                result[revision] = text
            }
        }
        return result
    }

    func summaries(for windows: [TimelineWindow]) async throws -> [String: String] {
        let eligible = windows.filter(\.canSummarize)
        let valid = try await archive.validTimelineSummaryRevisions(eligible)
        var updated = saved
        for window in eligible where valid.contains(window.summaryRevision) {
            let revision = window.summaryRevision
            if updated.items[revision] == nil {
                // Coalesce superseded windows before admission; already accepted jobs stay on Mac.
                updated.items = updated.items.filter { $0.value.windowID != window.id }
                updated.items[revision] = Item(window: window)
            }
        }
        if updated.items.keys != saved.items.keys { try commit(updated) }
        if active { refresh() }
        return saved.items.reduce(into: [:]) { result, entry in
            if valid.contains(entry.key), let receipt = entry.value.receipt,
               receipt.state == "done", let text = receipt.text, !text.isEmpty { result[entry.key] = text }
        }
    }

    func foreground() {
        active = true
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }
    func background() {
        active = false; polling?.cancel(); polling = nil
        inFlight?.cancel() // Detaches only. Never cancels a Mac run.
    }

    /// Fast single-RTT batch pull for Mac-ready summaries (zero transcript text uploaded).
    /// Safe to invoke from background delivery passes or immediately after Mac transcript sync.
    func resolveReadySummaries(timeout: TimeInterval = 10) async {
        guard hasActiveItems else { return }
        _ = try? await resolveBatchPass(timeout: timeout)
    }

    private func refresh() {
        guard inFlight == nil, hasActiveItems else { return }
        inFlight = Task { [weak self] in
            guard let self else { return }
            defer { inFlight = nil }
            do { try await synchronize(); failure = nil }
            catch is CancellationError { }
            catch {
                if case AgentClientError.http(401, _, _, _) = error {
                    background(); onAuthenticationRequired?(error)
                }
                failure = String(localized: "录音总结尚未完成，连接 Mac 后会继续。")
            }
        }
    }

    private func orderedValidPendingRevisions() async throws -> [String] {
        var pendingWindows: [String: TimelineWindow] = [:]
        for (revision, item) in saved.items where !Self.isTerminal(item.receipt?.state) {
            if let window = item.window {
                pendingWindows[revision] = window
            }
        }
        guard !pendingWindows.isEmpty else { return [] }
        let valid = try await archive.validTimelineSummaryRevisions(Array(pendingWindows.values))
        var updated = saved
        var dirty = false
        for revision in pendingWindows.keys where !valid.contains(revision) {
            updated.items[revision] = nil
            dirty = true
        }
        if dirty { try commit(updated) }
        return pendingWindows.keys.filter { valid.contains($0) && saved.items[$0] != nil }.sorted { lhs, rhs in
            let lStart = saved.items[lhs]?.windowID.start ?? .distantPast
            let rStart = saved.items[rhs]?.windowID.start ?? .distantPast
            return lStart == rStart ? lhs < rhs : lStart > rStart
        }
    }

    private func resolveBatchPass(timeout: TimeInterval = 15) async throws -> (orderedRevisions: [String], inProgress: Set<String>, resolvedAll: Bool) {
        let orderedRevisions = try await orderedValidPendingRevisions()
        guard !orderedRevisions.isEmpty else { return ([], [], true) }
        var inProgress = Set<String>()
        var anyCompleted = false
        var dirty = false
        var batchSucceeded = true

        var offset = 0
        while offset < orderedRevisions.count {
            try Task.checkCancellation()
            let batchRevisions = Array(orderedRevisions[offset..<min(orderedRevisions.count, offset + 32)])
            offset += batchRevisions.count
            let queries: [RemoteSummaryResolveQuery] = batchRevisions.compactMap { revision in
                guard let item = saved.items[revision], let window = item.window else { return nil }
                return RemoteSummaryResolveQuery(
                    windowID: window.id.key,
                    revision: revision,
                    textFingerprint: Self.textFingerprint(window.text)
                )
            }
            guard !queries.isEmpty else { continue }
            do {
                let response = try await client.resolveRecordingSummaries(
                    libraryID: saved.libraryID,
                    items: queries,
                    timeout: timeout
                )
                for rev in response.in_progress { inProgress.insert(rev) }
                for revision in batchRevisions {
                    guard let receipt = response.receipts[revision],
                          let item = saved.items[revision],
                          let window = item.window else { continue }
                    guard receipt.revision == revision,
                          ["pending", "running", "done", "needs_review", "superseded"].contains(receipt.state),
                          receipt.state != "done" || receipt.text?.isEmpty == false else { continue }
                    let current = try await archive.validTimelineSummaryRevisions([window])
                    guard current.contains(revision), saved.items[revision] != nil else { continue }
                    if saved.items[revision]?.receipt != receipt {
                        saved.items[revision]?.receipt = receipt
                        if Self.isTerminal(receipt.state) {
                            saved.items[revision]?.window = nil
                        }
                        dirty = true
                        if receipt.state == "done" { anyCompleted = true }
                    }
                }
            } catch let AgentClientError.http(status, _, _, _) where status == 404 {
                // Older Mac without /v1/summaries/resolve: gracefully fall back to legacy per-item sync.
                batchSucceeded = false
                break
            } catch is CancellationError {
                if dirty { try? commit(saved) }
                if anyCompleted { onChanged?() }
                throw CancellationError()
            } catch {
                if dirty { try? commit(saved) }
                if anyCompleted { onChanged?() }
                throw error
            }
        }
        if dirty { try commit(saved) }
        if anyCompleted { onChanged?() }
        return (orderedRevisions, inProgress, batchSucceeded)
    }

    private func synchronize() async throws {
        // 1. Pull every Mac-ready summary in ONE tiny interactive batch RPC (zero transcript upload).
        let (orderedRevisions, inProgress, batchSupported) = try await resolveBatchPass(timeout: 15)
        guard !orderedRevisions.isEmpty else { return }

        // 2. Fallback submit/poll ONLY for windows Mac has never seen (or legacy Mac without batch resolve).
        // Never upload transcript text when Mac is already summarizing the exact same window (`inProgress`).
        var firstError: Error?
        var anyCompleted = false
        var dirty = false
        for revision in orderedRevisions {
            try Task.checkCancellation()
            guard let item = saved.items[revision],
                  let window = item.window,
                  !Self.isTerminal(item.receipt?.state) else { continue }
            if batchSupported && inProgress.contains(revision) {
                continue
            }
            if batchSupported && item.receipt != nil {
                // Batch resolve already refreshed this receipt's latest pending/running status.
                continue
            }
            do {
                let receipt: RemoteSummaryReceipt
                if let id = item.receipt?.id {
                    do {
                        receipt = try await client.recordingSummary(id: id)
                    } catch let AgentClientError.http(status, _, _, _) where status == 404 || status == 409 {
                        receipt = try await client.summarizeRecording(libraryID: saved.libraryID, windowID: window.id.key, revision: revision, text: window.text)
                    }
                } else {
                    receipt = try await client.summarizeRecording(libraryID: saved.libraryID, windowID: window.id.key, revision: revision, text: window.text)
                }
                guard receipt.revision == revision, item.receipt == nil || item.receipt?.id == receipt.id,
                      ["pending", "running", "done", "needs_review", "superseded"].contains(receipt.state),
                      receipt.state != "done" || receipt.text?.isEmpty == false else { throw AgentClientError.invalidResponse }
                // The source may have changed while the network was suspended.
                let current = try await archive.validTimelineSummaryRevisions([window])
                guard current.contains(revision), saved.items[revision] != nil else { continue }
                if saved.items[revision]?.receipt != receipt {
                    saved.items[revision]?.receipt = receipt
                    if Self.isTerminal(receipt.state) {
                        saved.items[revision]?.window = nil
                    }
                    dirty = true
                    if receipt.state == "done" { anyCompleted = true }
                    // Persist incrementally so background suspension never discards progress.
                    try? commit(saved)
                    dirty = false
                    if receipt.state == "done" { onChanged?() }
                }
            } catch is CancellationError {
                if dirty { try? commit(saved) }
                throw CancellationError()
            } catch {
                if case AgentClientError.http(401, _, _, _) = error {
                    if dirty { try? commit(saved) }
                    throw error
                }
                if firstError == nil { firstError = error }
            }
        }
        if dirty { try commit(saved) }
        if anyCompleted { onChanged?() }
        if let firstError { throw firstError }
    }
    private func commit(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        saved = state
    }
}

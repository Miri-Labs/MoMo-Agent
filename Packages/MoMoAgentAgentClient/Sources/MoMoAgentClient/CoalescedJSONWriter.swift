import Foundation

/// Atomic data-protection file writer shared across client stores and iPhone sync caches.
public enum AtomicFileIO {
    public static func writeProtected(_ data: Data, to url: URL, ensureDirectory: Bool = false) throws {
        if ensureDirectory {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Off-MainActor serialized JSON writer with monotonic generation gating for large cache files.
public actor AtomicJSONDiskWriter {
    private var latestGeneration: UInt64 = 0
    public init() {}

    public func write<T: Encodable & Sendable>(_ value: T, generation: UInt64 = 0, to url: URL, ensureDirectory: Bool = false) throws {
        if generation > 0 {
            guard generation >= latestGeneration else { return }
            latestGeneration = generation
        }
        try AtomicFileIO.writeProtected(try JSONEncoder().encode(value), to: url, ensureDirectory: ensureDirectory)
    }
}

/// Generic lock-separated coalesced atomic JSON writer backing `tasks.json`, `.draft`, and `.outbox` sidecars.
public final class CoalescedJSONWriter<Value: Encodable & Sendable>: @unchecked Sendable {
    public let file: URL
    private let stateLock = NSLock()
    private let ioLock = NSLock()
    private let ioQueue: DispatchQueue
    private let preflight: (@Sendable () throws -> Void)?
    private var latestCommitted: UInt64 = 0
    private var staged: (value: Value, rev: UInt64)?
    private var drainScheduled = false
    private var invalidated = false
    #if DEBUG
    private var writes = 0
    public var writeCount: Int { stateLock.withLock { writes } }
    #endif

    public init(file: URL, label: String, preflight: (@Sendable () throws -> Void)? = nil) {
        self.file = file; self.ioQueue = DispatchQueue(label: label, qos: .utility); self.preflight = preflight
    }

    public func seedCommittedRevision(_ rev: UInt64) { stateLock.withLock { if rev > latestCommitted { latestCommitted = rev } } }

    public func stage(_ value: Value, revision rev: UInt64) {
        stateLock.withLock {
            guard !invalidated, rev > latestCommitted, (staged?.rev ?? 0) < rev else { return }
            staged = (value, rev)
        }
    }

    public func scheduleBackgroundDrain(onResult: @escaping @Sendable (Value, UInt64, Error?) -> Void) {
        guard stateLock.withLock({ guard !invalidated, !drainScheduled else { return false }; drainScheduled = true; return true }) else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            while true {
                let next: (value: Value, rev: UInt64)? = self.stateLock.withLock {
                    guard !self.invalidated, let s = self.staged, s.rev > self.latestCommitted else {
                        self.staged = nil; self.drainScheduled = false; return nil
                    }
                    return s
                }
                guard let next else { return }
                do {
                    if try self.writeEncoded(next.value, revision: next.rev) { onResult(next.value, next.rev, nil) }
                } catch { self.stateLock.withLock { self.drainScheduled = false }; onResult(next.value, next.rev, error); return }
            }
        }
    }

    public func writeOffMain(_ value: Value, revision rev: UInt64) async throws {
        stage(value, revision: rev)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            ioQueue.async { [weak self] in
                guard let self else { c.resume(); return }
                do { _ = try self.writeEncoded(value, revision: rev); c.resume() } catch { c.resume(throwing: error) }
            }
        }
    }

    public func writeSync(_ value: Value, revision rev: UInt64) throws { stage(value, revision: rev); _ = try writeEncoded(value, revision: rev) }

    public func flushStagedIfNeeded() throws {
        let pending: (value: Value, rev: UInt64)? = stateLock.withLock {
            guard !invalidated, let s = staged, s.rev > latestCommitted else { staged = nil; return nil }
            return s
        }
        if let pending { _ = try writeEncoded(pending.value, revision: pending.rev) }
    }

    @discardableResult
    private func writeEncoded(_ value: Value, revision rev: UInt64) throws -> Bool {
        guard stateLock.withLock({ !invalidated && rev > latestCommitted }) else { return false }
        try preflight?()
        return try writeData(try JSONEncoder().encode(value), revision: rev)
    }

    @discardableResult
    public func writeData(_ data: Data, revision rev: UInt64) throws -> Bool {
        try ioLock.withLock {
            guard stateLock.withLock({ !invalidated && rev > latestCommitted }) else { return false }
            try AtomicFileIO.writeProtected(data, to: file)
            stateLock.withLock {
                if rev > latestCommitted { latestCommitted = rev }
                if let s = staged, s.rev <= rev { staged = nil }
                #if DEBUG
                writes += 1
                #endif
            }
            return true
        }
    }

    public func clearIfNotNewer(than rev: UInt64, sync: Bool = false) {
        let shouldRemove = stateLock.withLock { () -> Bool in
            if rev > latestCommitted { latestCommitted = rev }
            if let s = staged, s.rev <= rev { staged = nil }
            return !invalidated && latestCommitted <= rev && (staged?.rev ?? 0) <= rev
        }
        guard shouldRemove else { return }
        let work: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.ioLock.withLock {
                guard self.stateLock.withLock({ !self.invalidated && self.latestCommitted <= rev && (self.staged?.rev ?? 0) <= rev }) else { return }
                try? FileManager.default.removeItem(at: self.file)
            }
        }
        if sync { work() } else { ioQueue.async(execute: work) }
    }

    public func invalidate() { stateLock.withLock { invalidated = true; staged = nil; drainScheduled = false } }
}

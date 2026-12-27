import Foundation
import XCTest
@testable import MoMoAgentClient

final class CoalescedJSONWriterTests: XCTestCase {
    private struct SamplePayload: Codable, Equatable, Sendable {
        let rev: Int
        let text: String
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("coalesced-writer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testCoalescedDrainWritesLatestRevisionAndRejectsStaleRevisions() async throws {
        let file = try tempDir().appendingPathComponent("state.json")
        let writer = CoalescedJSONWriter<SamplePayload>(file: file, label: "test.coalesced.latest")

        writer.stage(SamplePayload(rev: 1, text: "first"), revision: 1)
        writer.stage(SamplePayload(rev: 3, text: "third"), revision: 3)
        // Stale revision must not overwrite staged revision 3.
        writer.stage(SamplePayload(rev: 2, text: "stale"), revision: 2)

        let exp = expectation(description: "background drain completes")
        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            var values: [(SamplePayload, UInt64, Error?)] = []
            func append(_ item: (SamplePayload, UInt64, Error?)) { lock.withLock { values.append(item) } }
            func snapshot() -> [(SamplePayload, UInt64, Error?)] { lock.withLock { values } }
        }
        let capture = Capture()
        writer.scheduleBackgroundDrain { val, rev, err in
            capture.append((val, rev, err))
            exp.fulfill()
        }
        await fulfillment(of: [exp], timeout: 3.0)

        let results = capture.snapshot()
        XCTAssertEqual(results.count, 1)
        XCTAssertNil(results[0].2)
        XCTAssertEqual(results[0].1, 3)
        XCTAssertEqual(results[0].0, SamplePayload(rev: 3, text: "third"))

        // Older writeSync after commit 3 must be ignored without clobbering disk.
        try writer.writeSync(SamplePayload(rev: 2, text: "older"), revision: 2)
        let onDisk = try JSONDecoder().decode(SamplePayload.self, from: Data(contentsOf: file))
        XCTAssertEqual(onDisk, SamplePayload(rev: 3, text: "third"))
        #if DEBUG
        XCTAssertEqual(writer.writeCount, 1)
        #endif
    }

    func testWriteOffMainFlushStagedAndClearIfNotNewer() async throws {
        let file = try tempDir().appendingPathComponent("sidecar.json")
        let writer = CoalescedJSONWriter<SamplePayload>(file: file, label: "test.coalesced.clear")

        try await writer.writeOffMain(SamplePayload(rev: 5, text: "off-main"), revision: 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try JSONDecoder().decode(SamplePayload.self, from: Data(contentsOf: file)).rev, 5)

        // Staging rev 7 and clearing for older rev 6 must NOT delete the file.
        writer.stage(SamplePayload(rev: 7, text: "staged-7"), revision: 7)
        writer.clearIfNotNewer(than: 6, sync: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        // flushStagedIfNeeded persists rev 7.
        try writer.flushStagedIfNeeded()
        XCTAssertEqual(try JSONDecoder().decode(SamplePayload.self, from: Data(contentsOf: file)).rev, 7)

        // Clearing at rev 7 removes the sidecar cleanly.
        writer.clearIfNotNewer(than: 7, sync: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testInvalidateBlocksSubsequentWritesAndPreflightFailurePropagates() throws {
        struct BoomError: Error {}
        let file = try tempDir().appendingPathComponent("preflight.json")
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            var fail = true
            func shouldFail() -> Bool { lock.withLock { fail } }
            func set(_ v: Bool) { lock.withLock { fail = v } }
        }
        let flag = Flag()
        let writer = CoalescedJSONWriter<SamplePayload>(file: file, label: "test.coalesced.preflight") {
            if flag.shouldFail() { throw BoomError() }
        }
        XCTAssertThrowsError(try writer.writeSync(SamplePayload(rev: 1, text: "fail"), revision: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        flag.set(false)
        try writer.writeSync(SamplePayload(rev: 1, text: "ok"), revision: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        writer.invalidate()
        try writer.writeSync(SamplePayload(rev: 99, text: "after-invalidate"), revision: 99)
        XCTAssertEqual(try JSONDecoder().decode(SamplePayload.self, from: Data(contentsOf: file)).rev, 1)
    }

    func testAtomicJSONDiskWriterMonotonicGenerationGating() async throws {
        let dir = try tempDir()
        let nested = dir.appendingPathComponent("nested/cache.json")
        let diskWriter = AtomicJSONDiskWriter()

        try await diskWriter.write(SamplePayload(rev: 10, text: "gen10"), generation: 10, to: nested, ensureDirectory: true)
        // Lower generation must be ignored so out-of-order async tasks never regress persisted state.
        try await diskWriter.write(SamplePayload(rev: 4, text: "stale-gen4"), generation: 4, to: nested)
        let decoded = try JSONDecoder().decode(SamplePayload.self, from: Data(contentsOf: nested))
        XCTAssertEqual(decoded, SamplePayload(rev: 10, text: "gen10"))

        // Equal or higher generation succeeds.
        try await diskWriter.write(SamplePayload(rev: 11, text: "gen11"), generation: 11, to: nested)
        let decoded2 = try JSONDecoder().decode(SamplePayload.self, from: Data(contentsOf: nested))
        XCTAssertEqual(decoded2, SamplePayload(rev: 11, text: "gen11"))
    }

    func testBackgroundDrainRecoversAfterErrorAndPreflightSkippedWhenInvalidatedOrStale() async throws {
        struct TransientError: Error {}
        let file = try tempDir().appendingPathComponent("retry.json")
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var fail = true, preflightCalls = 0
            func check() throws { try lock.withLock { preflightCalls += 1; if fail { throw TransientError() } } }
            func setFail(_ v: Bool) { lock.withLock { fail = v } }
            func calls() -> Int { lock.withLock { preflightCalls } }
        }
        let state = State()
        let writer = CoalescedJSONWriter<SamplePayload>(file: file, label: "test.coalesced.retry") { try state.check() }
        writer.seedCommittedRevision(5)
        // Stale revisions <= seeded 5 must never invoke preflight or write.
        writer.stage(SamplePayload(rev: 4, text: "stale"), revision: 4)
        try writer.writeSync(SamplePayload(rev: 5, text: "equal"), revision: 5)
        XCTAssertEqual(state.calls(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        // First background drain fails and resets drainScheduled so a retry succeeds.
        writer.stage(SamplePayload(rev: 6, text: "attempt"), revision: 6)
        let failExp = expectation(description: "first drain reports error")
        writer.scheduleBackgroundDrain { _, rev, err in
            XCTAssertEqual(rev, 6)
            XCTAssertNotNil(err)
            failExp.fulfill()
        }
        await fulfillment(of: [failExp], timeout: 3.0)

        state.setFail(false)
        let okExp = expectation(description: "second drain succeeds after error reset")
        writer.scheduleBackgroundDrain { val, rev, err in
            XCTAssertNil(err)
            XCTAssertEqual(rev, 6)
            XCTAssertEqual(val, SamplePayload(rev: 6, text: "attempt"))
            okExp.fulfill()
        }
        await fulfillment(of: [okExp], timeout: 3.0)
        XCTAssertEqual(try JSONDecoder().decode(SamplePayload.self, from: Data(contentsOf: file)).rev, 6)

        // After invalidate(), preflight must never run again, nor should flush/drain/clear mutate disk.
        let callsBeforeInvalidate = state.calls()
        state.setFail(true)
        writer.invalidate()
        writer.stage(SamplePayload(rev: 9, text: "post-inv"), revision: 9)
        try writer.writeSync(SamplePayload(rev: 10, text: "post-inv-sync"), revision: 10)
        try writer.flushStagedIfNeeded()
        writer.clearIfNotNewer(than: 100, sync: true)
        XCTAssertEqual(state.calls(), callsBeforeInvalidate)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testAsyncClearIfNotNewerDoesNotDeleteNewerWrite() async throws {
        let file = try tempDir().appendingPathComponent("async-clear.json")
        let writer = CoalescedJSONWriter<SamplePayload>(file: file, label: "test.coalesced.asyncclear")
        try writer.writeSync(SamplePayload(rev: 1, text: "v1"), revision: 1)
        writer.clearIfNotNewer(than: 1, sync: false)
        try writer.writeSync(SamplePayload(rev: 2, text: "v2"), revision: 2)
        // Wait for async clear closure on ioQueue to drain via writeOffMain barrier.
        try await writer.writeOffMain(SamplePayload(rev: 3, text: "v3"), revision: 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try JSONDecoder().decode(SamplePayload.self, from: Data(contentsOf: file)).rev, 3)
    }
}

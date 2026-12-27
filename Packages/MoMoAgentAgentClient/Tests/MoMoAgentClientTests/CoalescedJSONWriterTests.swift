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
}

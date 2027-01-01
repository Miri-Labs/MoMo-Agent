import Foundation
import XCTest
@testable import MoMoAgentClient

final class TransportPriorityGateTests: XCTestCase {
    func testBackgroundWaiterYieldsDuringForegroundChatSyncAndWakesImmediatelyOnRelease() async throws {
        let gate = TransportPriorityGate(maxHold: .seconds(5))
        await gate.setForegroundChatSyncActive(true)

        let started = ContinuousClock.now
        let waiter = Task {
            try await gate.waitForBackgroundSlot()
            return started.duration(to: .now)
        }
        try await Task.sleep(for: .milliseconds(80))
        await gate.setForegroundChatSyncActive(false)

        let waited = try await waiter.value
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(60))
        XCTAssertLessThan(waited, .seconds(1), "Background waiter must resume immediately on chat release, not wait out maxHold")
    }

    func testCriticalRequestPreemptsBackgroundAndRespectsMaxHoldCeiling() async throws {
        let gate = TransportPriorityGate(maxHold: .milliseconds(150))
        await gate.beginCriticalRequest()

        let started = ContinuousClock.now
        try await gate.waitForBackgroundSlot()
        let waited = started.duration(to: .now)
        await gate.endCriticalRequest()

        XCTAssertGreaterThanOrEqual(waited, .milliseconds(120))
        XCTAssertLessThan(waited, .seconds(1), "maxHold ceiling must prevent background starvation if chat stalls")
    }

    func testCancelledBackgroundTaskUnblocksImmediately() async throws {
        let gate = TransportPriorityGate(maxHold: .seconds(10))
        await gate.setForegroundChatSyncActive(true)

        let waiter = Task {
            try await gate.waitForBackgroundSlot()
        }
        try await Task.sleep(for: .milliseconds(30))
        waiter.cancel()

        do {
            try await waiter.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        await gate.setForegroundChatSyncActive(false)
    }

    func testRequestPriorityClassification() {
        let snap = URLRequest(url: URL(string: "http://100.64.0.2:8767/momo/v1/conversation/snapshot")!)
        let sub = URLRequest(url: URL(string: "http://100.64.0.2:8767/momo/v1/conversation/subscribe")!)
        var workDetailInteractive = URLRequest(url: URL(string: "http://100.64.0.2:8767/momo/v1/conversation/work/superagent%3Aagy-chat-2050e75cb5")!)
        workDetailInteractive.networkServiceType = .responsiveData
        let workDetailPoll = URLRequest(url: URL(string: "http://100.64.0.2:8767/momo/v1/conversation/work/superagent%3Aagy-chat-2050e75cb5")!)
        var workMessage = URLRequest(url: URL(string: "http://100.64.0.2:8767/momo/v1/conversation/work/superagent%3Aagy-chat-2050e75cb5/message")!)
        workMessage.httpMethod = "POST"
        let chunks = URLRequest(url: URL(string: "http://100.64.0.2:8767/context/v1/audio/chunks/batch")!)
        let memories = URLRequest(url: URL(string: "http://100.64.0.2:8767/context/v1/memories")!)
        let stickers = URLRequest(url: URL(string: "http://100.64.0.2:8767/context/v1/life-illustrations/manifest")!)
        let dictate = URLRequest(url: URL(string: "http://100.64.0.2:8767/context/v1/speech/dictate")!)
        let clip = URLRequest(url: URL(string: "http://100.64.0.2:8767/context/v1/audio/clip")!)
        var prefetch = URLRequest(url: URL(string: "http://100.64.0.2:8767/momo/v1/briefing/edition")!)
        prefetch.setValue("1", forHTTPHeaderField: "X-MoMo-Prefetch")

        XCTAssertTrue(TransportPriorityGate.isCriticalChatRequest(snap))
        XCTAssertTrue(TransportPriorityGate.isCriticalChatRequest(sub))
        XCTAssertTrue(TransportPriorityGate.isCriticalChatRequest(workDetailInteractive))
        XCTAssertFalse(TransportPriorityGate.isCriticalChatRequest(workDetailPoll))
        XCTAssertTrue(TransportPriorityGate.isCriticalChatRequest(workMessage))
        XCTAssertFalse(TransportPriorityGate.isDeferrableBackgroundRequest(snap))
        XCTAssertFalse(TransportPriorityGate.isDeferrableBackgroundRequest(workDetailInteractive))
        XCTAssertFalse(TransportPriorityGate.isDeferrableBackgroundRequest(workDetailPoll))
        XCTAssertFalse(TransportPriorityGate.isDeferrableBackgroundRequest(workMessage))

        XCTAssertTrue(TransportPriorityGate.isDeferrableBackgroundRequest(chunks))
        XCTAssertTrue(TransportPriorityGate.isDeferrableBackgroundRequest(memories))
        XCTAssertTrue(TransportPriorityGate.isDeferrableBackgroundRequest(stickers))
        XCTAssertTrue(TransportPriorityGate.isDeferrableBackgroundRequest(prefetch))

        // Interactive dictation and audio playback stay responsive even during chat sync.
        XCTAssertFalse(TransportPriorityGate.isDeferrableBackgroundRequest(dictate))
        XCTAssertFalse(TransportPriorityGate.isDeferrableBackgroundRequest(clip))
    }

    func testRapidRearmingTimerCannotClobberNewHoldWindow() async throws {
        let gate = TransportPriorityGate(maxHold: .milliseconds(250))
        await gate.setForegroundChatSyncActive(true, generation: 1)
        await gate.setForegroundChatSyncActive(false, generation: 2)
        // Re-arm immediately: cancelled timer #1 must NOT clobber hold window #2.
        await gate.setForegroundChatSyncActive(true, generation: 3)

        let started = ContinuousClock.now
        let waiter = Task {
            try await gate.waitForBackgroundSlot()
            return started.duration(to: .now)
        }
        try await Task.sleep(for: .milliseconds(100))
        await gate.setForegroundChatSyncActive(false, generation: 4)
        let waited = try await waiter.value
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(80), "Cancelled timer from cycle 1 prematurely opened cycle 2")
    }

    func testCriticalRetriesAfterExpiredForegroundHoldDoNotStarveBackground() async throws {
        let gate = TransportPriorityGate(maxHold: .milliseconds(100))
        await gate.setForegroundChatSyncActive(true, generation: 1)
        // Wait for foreground hold ceiling to expire.
        try await Task.sleep(for: .milliseconds(150))

        // Simulate multiple offline retrying critical RPCs while foregroundChatSyncActive is still true.
        // Neither Retry #1 nor Retry #2 (after endCriticalRequest) may ever re-block background.
        for attempt in 1...3 {
            await gate.beginCriticalRequest()
            let started = ContinuousClock.now
            try await gate.waitForBackgroundSlot()
            let waited = started.duration(to: .now)
            await gate.endCriticalRequest()
            XCTAssertLessThan(waited, .milliseconds(50), "Retrying critical RPC #\(attempt) after expired foreground ceiling must not starve background")
        }
    }

    func testStaleGenerationForegroundUpdateIsIgnored() async throws {
        let gate = TransportPriorityGate(maxHold: .seconds(5))
        await gate.setForegroundChatSyncActive(true, generation: 1)
        await gate.setForegroundChatSyncActive(false, generation: 3)
        // Out-of-order delayed Task from generation 2 must not re-arm the gate.
        await gate.setForegroundChatSyncActive(true, generation: 2)

        let started = ContinuousClock.now
        try await gate.waitForBackgroundSlot()
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
    }

    func testForegroundHoldCanRearmAfterExpiryWithNewerGeneration() async throws {
        let gate = TransportPriorityGate(maxHold: .milliseconds(100))
        await gate.setForegroundChatSyncActive(true, generation: 1)
        try await Task.sleep(for: .milliseconds(140))

        // After maxHold expiry, background passes freely.
        let freeStart = ContinuousClock.now
        try await gate.waitForBackgroundSlot()
        XCTAssertLessThan(freeStart.duration(to: .now), .milliseconds(40))

        // A new foreground chat sync generation while foregroundActive is still true must re-arm the hold.
        await gate.setForegroundChatSyncActive(true, generation: 2)
        let rearmStart = ContinuousClock.now
        let waiter = Task {
            try await gate.waitForBackgroundSlot()
            return rearmStart.duration(to: .now)
        }
        try await Task.sleep(for: .milliseconds(55))
        await gate.setForegroundChatSyncActive(false, generation: 3)
        let waited = try await waiter.value
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(40), "Re-armed foreground sync after expiry must block background until released")
        XCTAssertLessThan(waited, .milliseconds(250))
    }
}

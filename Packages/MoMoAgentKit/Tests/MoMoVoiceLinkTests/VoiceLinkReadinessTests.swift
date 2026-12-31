import Foundation
import Testing
@testable import MoMoVoiceLink

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct VoiceLinkReadinessTests {
    private let configuration = VoiceLinkConfiguration(host: "desk", port: 1, token: "secret")

    /// Answers each dial in turn; the last answer repeats.
    @MainActor private final class Network {
        var answers: [Bool]
        var dials = 0
        var deskEnds: [Int32] = []
        init(_ answers: [Bool]) { self.answers = answers }

        func dial() throws -> Int32 {
            dials += 1
            guard answers.count > 1 ? answers.removeFirst() : answers[0] else { throw VoiceLinkError.unreachable }
            var ends: [Int32] = [0, 0]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
            deskEnds.append(ends[0])
            return ends[1]
        }
    }

    private func readiness(_ network: Network, _ pace: VoiceLinkReadiness.Pace,
                           onCheck: @escaping @MainActor (VoiceLinkReadiness.Check) -> Void) -> VoiceLinkReadiness {
        VoiceLinkReadiness(configuration: configuration, pace: pace, watchesNetwork: false, dial: { _, _ in try await network.dial() }, onCheck: onCheck)
    }

    private func until(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func itKeepsTryingUntilTheDeskAnswersAndHangsUpAgain() async throws {
        let network = Network([false, false, true])
        var reached: [Bool] = []
        var reasons: [VoiceLinkReadiness.Reason] = []
        let readiness = readiness(network, .init(afterReaching: .seconds(600), afterFailing: [.milliseconds(10)])) {
            reached.append($0.reached)
            reasons.append($0.reason)
        }
        readiness.start()
        readiness.start() // already running
        try await until { reached.count == 3 }
        #expect(reached == [false, false, true])
        #expect(reasons == [.start, .scheduled, .scheduled])
        var byte: UInt8 = 0
        #expect(read(network.deskEnds[0], &byte, 1) == 0) // the phone hung up without a word
        close(network.deskEnds[0])
        readiness.stop()
    }

    @Test func aResumedAppChecksAtOnceAndAStoppedOneNever() async throws {
        let network = Network([false])
        var checks = 0
        let readiness = readiness(network, .init(afterFailing: [.seconds(600)])) { _ in checks += 1 }
        readiness.checkNow()
        try await Task.sleep(for: .milliseconds(50))
        #expect(network.dials == 0) // not listening yet
        readiness.start()
        try await until { checks == 1 }
        readiness.checkNow()
        try await until { checks == 2 }
        readiness.stop()
        readiness.checkNow()
        try await Task.sleep(for: .milliseconds(50))
        #expect(network.dials == 2)
    }
    @Test func onlyAnotherNetworkIsCheckedAndNotRightAfterReachingTheDesk() async throws {
        let network = Network([true])
        var reasons: [VoiceLinkReadiness.Reason] = []
        let readiness = readiness(network, .init(afterReaching: .seconds(600), afterNetworkChange: .milliseconds(10),
                                                 betweenNetworkChecks: .milliseconds(300))) { reasons.append($0.reason) }
        let home = VoiceLinkReadiness.Way(isUp: true, interface: "en0")
        let away = VoiceLinkReadiness.Way(isUp: true, interface: "pdp_ip0")
        readiness.start()
        try await until { reasons.count == 1 }
        let reached = ContinuousClock.now
        for way in [home, home, away, home, away, away] { readiness.networkUpdated(way) }
        try await until { reasons.count == 2 }
        #expect(ContinuousClock.now - reached > .milliseconds(250))
        readiness.networkUpdated(away)
        try await Task.sleep(for: .milliseconds(400))
        #expect(reasons == [.start, .network])
        readiness.stop()
        for end in network.deskEnds { close(end) }
    }
}

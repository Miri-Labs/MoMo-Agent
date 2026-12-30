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
        VoiceLinkReadiness(configuration: configuration, pace: pace, dial: { _, _ in try await network.dial() }, onCheck: onCheck)
    }

    private func until(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func itKeepsTryingUntilTheDeskAnswersAndHangsUpAgain() async throws {
        let network = Network([false, false, true])
        var reached: [Bool] = []
        let readiness = readiness(network, .init(afterReaching: .seconds(600), afterFailing: [.milliseconds(10)])) {
            reached.append($0.reached)
        }
        readiness.start()
        readiness.start() // already running
        try await until { reached.count == 3 }
        #expect(reached == [false, false, true])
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
}

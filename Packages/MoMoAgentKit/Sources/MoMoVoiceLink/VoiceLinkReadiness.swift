#if os(iOS) || os(macOS)
import Foundation
import Network

/// Keeps the way to the voice desk open between conversations, so a wake does not have to wait for the
/// network. It connects and hangs up again; the desk only talks to a phone that says hello.
@MainActor public final class VoiceLinkReadiness {
    public struct Check: Equatable, Sendable {
        public let reached: Bool
        public let seconds: TimeInterval
    }

    struct Pace {
        var limit: Duration = .seconds(20)
        var afterReaching: Duration = .seconds(300)
        /// The last one repeats: a desk that is switched off must not cost battery all day.
        var afterFailing: [Duration] = [.seconds(2), .seconds(5), .seconds(15), .seconds(60), .seconds(300)]
        /// A new network announces itself in several steps.
        var afterNetworkChange: Duration = .seconds(1)
    }

    private let configuration: VoiceLinkConfiguration
    private let dial: VoiceLinkCall.Dial
    private let pace: Pace
    private let onCheck: @MainActor (Check) -> Void
    private var checking: Task<Void, Never>?
    private var network: NWPathMonitor?

    public convenience init(configuration: VoiceLinkConfiguration, dial: @escaping VoiceLinkCall.Dial,
                            onCheck: @escaping @MainActor (Check) -> Void) {
        self.init(configuration: configuration, pace: Pace(), dial: dial, onCheck: onCheck)
    }

    init(configuration: VoiceLinkConfiguration, pace: Pace, dial: @escaping VoiceLinkCall.Dial,
         onCheck: @escaping @MainActor (Check) -> Void) {
        self.configuration = configuration
        self.pace = pace
        self.dial = dial
        self.onCheck = onCheck
    }

    public func start() {
        guard checking == nil else { return }
        check()
        let network = NWPathMonitor()
        var known = false
        network.pathUpdateHandler = { [weak self] _ in
            MainActor.assumeIsolated {
                // The first update only describes the network there is.
                if known, let self { self.check(after: self.pace.afterNetworkChange) }
                known = true
            }
        }
        network.start(queue: .main)
        self.network = network
    }

    public func stop() {
        checking?.cancel()
        checking = nil
        network?.cancel()
        network = nil
    }

    /// Connections do not survive the app being suspended.
    public func checkNow() {
        if checking != nil { check() }
    }

    private func check(after delay: Duration = .zero) {
        checking?.cancel()
        checking = Task { [weak self, configuration, dial, pace] in
            var failures = 0
            var delay = delay
            while true {
                do { try await Task.sleep(for: delay) } catch { return }
                let began = ProcessInfo.processInfo.systemUptime
                let descriptor = await VoiceLinkCall.descriptor(from: dial, to: configuration, within: pace.limit)
                if let descriptor { Darwin.close(descriptor) }
                guard !Task.isCancelled, let self else { return }
                onCheck(Check(reached: descriptor != nil, seconds: ProcessInfo.processInfo.systemUptime - began))
                delay = descriptor != nil ? pace.afterReaching : pace.afterFailing[min(failures, pace.afterFailing.count - 1)]
                failures = descriptor != nil ? 0 : failures + 1
            }
        }
    }
}
#endif

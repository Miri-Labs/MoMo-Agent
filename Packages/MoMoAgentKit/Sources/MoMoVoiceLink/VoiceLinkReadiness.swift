#if os(iOS) || os(macOS)
import Foundation
import Network

/// Keeps the way to the voice desk open between conversations, so a wake does not have to wait for the
/// network. It connects and hangs up again; the desk only talks to a phone that says hello.
@MainActor public final class VoiceLinkReadiness {
    public enum Reason: String, Sendable {
        case start, resumed, network, scheduled
    }

    public struct Check: Equatable, Sendable {
        public let reason: Reason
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
        /// A change this soon after the desk was reached waits, so that an unsteady network does not
        /// cause a stream of checks.
        var betweenNetworkChecks: Duration = .seconds(60)
    }

    /// What makes it another network. The system also reports updates that change none of this, many an hour.
    struct Way: Equatable {
        var isUp: Bool
        var interface: String?
        var gateways: Set<NWEndpoint> = []
    }

    private let configuration: VoiceLinkConfiguration
    private let dial: VoiceLinkCall.Dial
    private let pace: Pace
    private let onCheck: @MainActor (Check) -> Void
    private var checking: Task<Void, Never>?
    private let watchesNetwork: Bool
    private var network: NWPathMonitor?
    private var way: Way?
    private var reachedAt: ContinuousClock.Instant?

    public convenience init(configuration: VoiceLinkConfiguration, dial: @escaping VoiceLinkCall.Dial,
                            onCheck: @escaping @MainActor (Check) -> Void) {
        self.init(configuration: configuration, pace: Pace(), dial: dial, onCheck: onCheck)
    }

    init(configuration: VoiceLinkConfiguration, pace: Pace, watchesNetwork: Bool = true, dial: @escaping VoiceLinkCall.Dial,
         onCheck: @escaping @MainActor (Check) -> Void) {
        self.configuration = configuration
        self.pace = pace
        self.watchesNetwork = watchesNetwork
        self.dial = dial
        self.onCheck = onCheck
    }

    public func start() {
        guard checking == nil else { return }
        check(.start)
        guard watchesNetwork else { return }
        let network = NWPathMonitor()
        network.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                self?.networkUpdated(Way(isUp: path.status == .satisfied, interface: path.availableInterfaces.first?.name,
                                         gateways: Set(path.gateways)))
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
        way = nil
    }

    /// Connections do not survive the app being suspended.
    public func checkNow() {
        if checking != nil { check(.resumed) }
    }

    func networkUpdated(_ new: Way) {
        let old = way
        way = new
        // The first update only describes the network there is.
        guard checking != nil, let old, old != new else { return }
        let wait = reachedAt.map { pace.betweenNetworkChecks - (.now - $0) } ?? .zero
        check(.network, after: max(pace.afterNetworkChange, wait))
    }

    private func check(_ reason: Reason, after delay: Duration = .zero) {
        checking?.cancel()
        checking = Task { [weak self, configuration, dial, pace] in
            var failures = 0
            var delay = delay
            var reason = reason
            while true {
                do { try await Task.sleep(for: delay) } catch { return }
                let began = ProcessInfo.processInfo.systemUptime
                let descriptor = await VoiceLinkCall.descriptor(from: dial, to: configuration, within: pace.limit)
                if let descriptor { Darwin.close(descriptor) }
                guard !Task.isCancelled, let self else { return }
                if descriptor != nil { reachedAt = .now }
                onCheck(Check(reason: reason, reached: descriptor != nil, seconds: ProcessInfo.processInfo.systemUptime - began))
                delay = descriptor != nil ? pace.afterReaching : pace.afterFailing[min(failures, pace.afterFailing.count - 1)]
                reason = .scheduled
                failures = descriptor != nil ? 0 : failures + 1
            }
        }
    }
}
#endif

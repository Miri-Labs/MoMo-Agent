import Foundation
import Network
import MoMoAgentClient

/// Owns macOS-native `NativeRelayHost` instances for primary and backup encrypted relays.
@MainActor
final class DesktopRelayCoordinator {
    struct DesiredConfig: Decodable, Equatable, Sendable {
        struct Target: Decodable, Equatable, Sendable {
            let endpoint: String, code: String, registrationKey: String
            enum CodingKeys: String, CodingKey { case endpoint, code, registrationKey = "registration_key" }
        }
        let enabled: Bool, nativeRelay: Bool, accessPort: Int, primary: Target?, backup: Target?
        enum CodingKeys: String, CodingKey { case enabled, nativeRelay = "native_relay", accessPort = "access_port", primary, backup }
    }

    struct ReportedStates: Equatable, Sendable { let primary: String?, backup: String? }

    private struct ActiveHost { let id: UUID, config: NativeRelayHost.Configuration, host: NativeRelayHost }
    private struct PendingReconcile { let desired: DesiredConfig, reported: ReportedStates, report: @MainActor (String, NativeRelayHost.Snapshot) -> Void }

    private var hosts: [String: ActiveHost] = [:]
    private var pathMonitor: NWPathMonitor?, lastSig: String?, lastPrimary: String?, lastVPNs: [String]?
    private var reconcileRunning = false, pending: PendingReconcile?, shutDown = false

    var hasActiveHosts: Bool { !hosts.isEmpty }
    func markShuttingDown() { shutDown = true; pending = nil }

    func reconcile(_ desired: DesiredConfig, reportedStates: ReportedStates, report: @escaping @MainActor (String, NativeRelayHost.Snapshot) -> Void) async {
        guard !shutDown else { return }
        pending = PendingReconcile(desired: desired, reported: reportedStates, report: report)
        guard !reconcileRunning else { return }
        reconcileRunning = true; defer { reconcileRunning = false }
        while !shutDown, let next = pending {
            pending = nil
            guard next.desired.enabled, next.desired.nativeRelay else { await stopAllLocked(); continue }
            await reconcileRole("primary", target: next.desired.primary, reported: next.reported.primary, port: next.desired.accessPort, report: next.report)
            if !shutDown { await reconcileRole("backup", target: next.desired.backup, reported: next.reported.backup, port: next.desired.accessPort, report: next.report) }
            syncPathMonitor()
        }
        if shutDown { await stopAllLocked() }
    }

    private func reconcileRole(_ role: String, target: DesiredConfig.Target?, reported: String?, port: Int,
                               report: @escaping @MainActor (String, NativeRelayHost.Snapshot) -> Void) async {
        guard !shutDown, let target, let url = URL(string: target.endpoint),
              let cfg = try? NativeRelayHost.Configuration(endpoint: url, code: target.code, registrationKey: target.registrationKey, localPort: port) else {
            if let old = hosts.removeValue(forKey: role) { await old.host.stop() }; return
        }
        if let existing = hosts[role], existing.config == cfg {
            let snap = await existing.host.currentSnapshot()
            guard !shutDown, hosts[role]?.id == existing.id else { return }
            if (snap.state == "needs_setup" || snap.state == "stopped") && reported == "starting" {
                await existing.host.stop()
                guard !shutDown, hosts[role]?.id == existing.id else { return }
                await existing.host.start()
            } else if reported != snap.state { report(role, snap) }
            return
        }
        if let old = hosts.removeValue(forKey: role) { await old.host.stop() }
        guard !shutDown else { return }
        let hostID = UUID()
        let host = NativeRelayHost(configuration: cfg) { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self, !self.shutDown, self.hosts[role]?.id == hostID else { return }
                report(role, snap)
            }
        }
        hosts[role] = ActiveHost(id: hostID, config: cfg, host: host)
        await host.start()
    }

    func wakeAll() {
        guard !shutDown else { return }
        for e in hosts.values { let h = e.host; Task { await h.wake() } }
    }

    func stopAll() async {
        markShuttingDown()
        guard !reconcileRunning else { return }
        await stopAllLocked()
    }

    private func resetPathMonitorLocked() {
        pathMonitor?.cancel()
        pathMonitor = nil
        lastSig = nil
        lastPrimary = nil
        lastVPNs = nil
    }

    private func stopAllLocked() async {
        resetPathMonitorLocked()
        let existing = hosts; hosts.removeAll()
        for e in existing.values { await e.host.stop() }
    }

    private func syncPathMonitor() {
        guard !hosts.isEmpty, !shutDown else { resetPathMonitorLocked(); return }
        guard pathMonitor == nil else { return }
        let m = NWPathMonitor(); pathMonitor = m
        m.pathUpdateHandler = { [weak self] path in Task { @MainActor [weak self] in self?.handlePath(path) } }
        m.start(queue: DispatchQueue(label: "com.momoagent.relay.path"))
    }

    private func handlePath(_ path: NWPath) {
        let ifaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
        let primary = path.status != .satisfied ? "none"
            : path.usesInterfaceType(.wiredEthernet) ? "wired"
            : path.usesInterfaceType(.wifi) ? "wifi"
            : path.usesInterfaceType(.cellular) ? "cellular" : "other"
        let vpns = path.status == .satisfied ? path.availableInterfaces.filter { $0.type == .other && path.usesInterfaceType(.other) }.map(\.name).sorted() : []
        let sig = "\(path.status):\(ifaces)"
        let d = NetworkPathChangeEvaluator.evaluate(previousSignature: lastSig, previousPrimary: lastPrimary, previousVPNInterfaces: lastVPNs,
                                                    signature: sig, primaryInterface: primary, vpnInterfaces: vpns, satisfied: path.status == .satisfied)
        lastSig = sig; lastPrimary = primary; lastVPNs = vpns
        if d.signatureChanged && d.shouldBreakDERPAndReset && path.status == .satisfied { wakeAll() }
    }
}

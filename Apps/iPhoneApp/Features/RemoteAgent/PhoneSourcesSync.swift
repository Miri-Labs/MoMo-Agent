import AVFAudio
import CryptoKit
import Foundation
import Observation
import UIKit
import MoMoAgentClient
import MoMoArchive
import MoMoContracts

@MainActor protocol PhoneSourcesReading: AnyObject {
    var onChange: (() -> Void)? { get set }
    var onKindsChanged: ((Set<PhoneSourceKind>) -> Void)? { get set }
    func canPromptAuthorization(_ kind: PhoneSourceKind) -> Bool
    func authorization(_ kind: PhoneSourceKind) -> String
    func authorize(_ kind: PhoneSourceKind) async throws
    func setVisitsEnabled(_ enabled: Bool) throws
    func foregroundVisitsIfEnabled()
    func recordWatchLocationAnchor(latitude: Double, longitude: Double, accuracy: Double, sampledAt: TimeInterval)
    func canPromptBackgroundVisits() -> Bool
    func requestBackgroundVisits()
    func read(_ kind: PhoneSourceKind, from: Date, to: Date) async throws -> [PhoneSourceSnapshot.Record]
    func bestVisitCoordinate(forDayKey dayKey: String, calendar: Calendar) -> (latitude: Double, longitude: Double)?
}

extension PhoneSourcesReading {
    var onKindsChanged: ((Set<PhoneSourceKind>) -> Void)? { get { nil } set {} }
    func foregroundVisitsIfEnabled() {}
    func recordWatchLocationAnchor(latitude: Double, longitude: Double, accuracy: Double, sampledAt: TimeInterval) {}
    func canPromptAuthorization(_ kind: PhoneSourceKind) -> Bool { false }
    func canPromptBackgroundVisits() -> Bool { true }
    func bestVisitCoordinate(forDayKey dayKey: String, calendar: Calendar) -> (latitude: Double, longitude: Double)? { nil }
}

@MainActor @Observable
final class PhoneSourcesSync {
    struct Preference: Codable, Sendable {
        var enabled = false
        var revision: Int64 = 0
        var pending: PhoneSourceSnapshot?
        var lastSynced: Date?
        var count = 0
        var availability = "disabled"
        var lastSyncedDigest: String? = nil
    }
    private struct State: Codable, Sendable { let workspaceID: UUID; var sources: [String: Preference] = [:] }

    nonisolated private static func contentDigest(state: String, records: [PhoneSourceSnapshot.Record]) -> String {
        struct Payload: Encodable { let state: String; let records: [PhoneSourceSnapshot.Record] }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: (try? encoder.encode(Payload(state: state, records: records))) ?? Data()).map { String(format: "%02x", $0) }.joined()
    }

    @ObservationIgnored private let file: URL
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let client: AgentClient
    @ObservationIgnored private let reader: any PhoneSourcesReading
    @ObservationIgnored private let diskWriter = AtomicJSONDiskWriter()
    @ObservationIgnored private var writeGeneration: UInt64 = 0
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var coalescedChangeTask: Task<Void, Never>?
    @ObservationIgnored private var dirtyKinds: Set<PhoneSourceKind> = []
    @ObservationIgnored private var active = false
    @ObservationIgnored var onAuthenticationRequired: ((Error) -> Void)?
    @ObservationIgnored var onLinkFailure: ((Error) -> Void)?
    private var state: State
    private(set) var busy: Set<PhoneSourceKind> = []
    private(set) var failures: [PhoneSourceKind: String] = [:]
    private(set) var authorizationRevision: Int = 0
    @ObservationIgnored private var pendingRefresh: Set<PhoneSourceKind> = []
    @ObservationIgnored private var pendingRefreshForceUpload: Set<PhoneSourceKind> = []

    init(directory: URL, deviceID: UUID, connection: AgentConnection, key: String,
         transport: (any AgentTransport)?, reader: any PhoneSourcesReading, sharedClient: AgentClient? = nil) throws {
        file = directory.appendingPathComponent("phone-sources.json"); self.deviceID = deviceID; self.reader = reader
        if let sharedClient { client = sharedClient }
        else {
            guard let endpoint = connection.dataURL else { throw AgentClientError.invalidEndpoint }
            client = try AgentClient(baseURL: endpoint, credential: key, assistantID: connection.assistantID, transport: transport)
        }
        if FileManager.default.fileExists(atPath: file.path) {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
            guard state.workspaceID == connection.workspaceID else { throw AgentClientError.invalidInput }
        } else { state = State(workspaceID: connection.workspaceID) }
        try reader.setVisitsEnabled(preference(.visits).enabled)
        reader.onKindsChanged = { [weak self] in self?.handleSourceChange($0) }
        reader.onChange = { [weak self] in self?.handleSourceChange(Set(PhoneSourceKind.allCases)) }
    }

    private func handleSourceChange(_ kinds: Set<PhoneSourceKind>) {
        authorizationRevision &+= 1
        guard active else { return }
        let relevant = kinds.filter { preference($0).enabled || preference($0).pending != nil }
        guard !relevant.isEmpty else { return }
        dirtyKinds.formUnion(relevant)
        coalescedChangeTask?.cancel()
        coalescedChangeTask = Task(priority: .utility) { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            guard let self, !Task.isCancelled, self.active else { return }
            self.coalescedChangeTask = nil
            while !self.dirtyKinds.isEmpty, !Task.isCancelled, self.active {
                let batch = self.dirtyKinds; self.dirtyKinds.removeAll()
                for kind in PhoneSourceKind.allCases where batch.contains(kind) {
                    guard !Task.isCancelled, self.active else { return }
                    await self.refresh(kind, skipIfUnchanged: true)
                }
            }
        }
    }

    func preference(_ kind: PhoneSourceKind) -> Preference { state.sources[kind.rawValue] ?? Preference() }
    func bestVisitCoordinate(forDayKey dayKey: String, calendar: Calendar = .current) -> (latitude: Double, longitude: Double)? {
        preference(.visits).enabled ? reader.bestVisitCoordinate(forDayKey: dayKey, calendar: calendar) : nil
    }
    func canPromptAuthorization(_ kind: PhoneSourceKind) -> Bool { _ = authorizationRevision; return reader.canPromptAuthorization(kind) }
    func canPromptBackgroundVisits() -> Bool { _ = authorizationRevision; return reader.canPromptBackgroundVisits() }
    func authorization(_ kind: PhoneSourceKind) -> String { _ = authorizationRevision; return reader.authorization(kind) }
    func refreshAuthorizationState() { authorizationRevision &+= 1 }
    func requestBackgroundVisits() { reader.requestBackgroundVisits(); authorizationRevision &+= 1 }

    private func authorizeKind(_ kind: PhoneSourceKind, markEnabled: Bool) async {
        guard !busy.contains(kind) else { return }
        busy.insert(kind)
        do {
            try await reader.authorize(kind)
            if markEnabled { var next = preference(kind); next.enabled = true; try await commit(next, kind) }
            if kind == .visits, preference(kind).enabled { try reader.setVisitsEnabled(true) }
            failures[kind] = nil
        } catch { failures[kind] = String(localized: "授权未完成，可在系统设置中检查权限。") }
        busy.remove(kind)
        if preference(kind).enabled { await refresh(kind) }
    }

    func requestPermission(_ kind: PhoneSourceKind) async { await authorizeKind(kind, markEnabled: false) }
    func enable(_ kind: PhoneSourceKind) async { await authorizeKind(kind, markEnabled: true) }

    func foreground() {
        active = true; authorizationRevision &+= 1; reader.foregroundVisitsIfEnabled()
        guard polling == nil else { return }
        polling = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let now = Date()
                for kind in PhoneSourceKind.allCases {
                    guard !Task.isCancelled else { return }
                    let saved = self.preference(kind)
                    if saved.pending == nil && saved.lastSynced.map({ now.timeIntervalSince($0) < 60 }) == true { continue }
                    await self.refresh(kind, skipIfUnchanged: true)
                }
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
            }
        }
    }

    func background() {
        active = false; polling?.cancel(); polling = nil
        coalescedChangeTask?.cancel(); coalescedChangeTask = nil; dirtyKinds.removeAll()
    }

    func ingestWatchLocationAnchor(from observation: WatchStatusObservation?, expectedLibraryID: UUID) {
        guard preference(.visits).enabled, let observation, case .watch(let status) = observation.snapshot.payload else { return }
        if let receiverID = status.receiverLibraryInstanceID, receiverID != expectedLibraryID { return }
        guard let lat = status.locationLatitude, let lon = status.locationLongitude,
              let acc = status.locationAccuracy, let sampledAt = status.locationSampledAt else { return }
        reader.recordWatchLocationAnchor(latitude: lat, longitude: lon, accuracy: acc, sampledAt: sampledAt)
    }

    func refreshAll(skipIfUnchanged: Bool = false) async {
        for kind in PhoneSourceKind.allCases {
            guard !Task.isCancelled else { return }
            await refresh(kind, skipIfUnchanged: skipIfUnchanged)
        }
    }

    func refreshOpportunistically(minimumInterval: TimeInterval = 15 * 60) async {
        let now = Date()
        for kind in PhoneSourceKind.allCases {
            guard !Task.isCancelled else { return }
            let saved = preference(kind)
            guard saved.pending != nil || (saved.enabled && (saved.lastSynced.map { now.timeIntervalSince($0) >= minimumInterval } ?? true)) else { continue }
            await refresh(kind, skipIfUnchanged: true)
        }
    }

    func disable(_ kind: PhoneSourceKind) async {
        guard !busy.contains(kind) else { return }
        busy.insert(kind); defer { busy.remove(kind) }
        do {
            var next = preference(kind); next.enabled = false; next.revision += 1; next.count = 0
            next.availability = "disabled"; next.lastSyncedDigest = nil
            next.pending = snapshot(kind, next.revision, "disabled")
            try await commit(next, kind)
            if kind == .visits { try reader.setVisitsEnabled(false) }
            try await deliver(kind)
            failures[kind] = nil
        } catch {
            failures[kind] = preference(kind).enabled ? String(localized: "设置未保存，请重试。") : String(localized: "已停止采集，连接 Mac 后移除副本。")
        }
    }

    private func statusFailure(for kind: PhoneSourceKind, status: String) -> String? {
        if ["enabled", "foreground_only"].contains(status) { return nil }
        if reader.canPromptAuthorization(kind) {
            return kind == .visits
                ? String(localized: "尚未完成系统定位授权（例如上次选了「允许一次」已过期），请点上方「请求定位权限」。")
                : String(localized: "尚未授予系统权限，请点上方「请求系统权限」。")
        }
        return String(localized: "暂时无法读取，请检查系统授权后重试。")
    }

    func refresh(_ kind: PhoneSourceKind, skipIfUnchanged: Bool = false) async {
        let saved = preference(kind)
        guard saved.enabled || saved.pending != nil else { return }
        if busy.contains(kind) {
            pendingRefresh.insert(kind)
            if !skipIfUnchanged { pendingRefreshForceUpload.insert(kind) }
            return
        }
        busy.insert(kind); defer { busy.remove(kind) }
        var effectiveSkip = skipIfUnchanged
        repeat {
            pendingRefresh.remove(kind)
            if pendingRefreshForceUpload.remove(kind) != nil { effectiveSkip = false }
            let currentSaved = preference(kind)
            guard currentSaved.enabled || currentSaved.pending != nil else { break }
            do {
                try Task.checkCancellation()
                let access = reader.authorization(kind)
                let authorized = ["enabled", "foreground_only"].contains(access)
                if currentSaved.enabled && !authorized {
                    var next = currentSaved; next.revision += 1; next.lastSyncedDigest = nil
                    next.pending = snapshot(kind, next.revision, access); try await commit(next, kind)
                }
                if !currentSaved.enabled || !authorized {
                    try await deliver(kind)
                } else if preference(kind).pending != nil {
                    do { try await deliver(kind) }
                    catch let AgentClientError.http(code, _, _, _) where code == 400 || code == 409 || code == 413 || code == 422 {
                        var recovered = preference(kind); recovered.pending = nil; recovered.lastSyncedDigest = nil
                        if code == 409 { recovered.revision = max(recovered.revision + 1, Int64(Date().timeIntervalSince1970)) }
                        try await commit(recovered, kind)
                    }
                }
                guard preference(kind).enabled else { failures[kind] = nil; continue }
                let now = Date()
                let start = now.addingTimeInterval((kind == .calendar || kind == .motion) ? -86400 : -7 * 86400)
                let end = kind == .calendar ? now.addingTimeInterval(7 * 86400) : now
                var status = access, records: [PhoneSourceSnapshot.Record] = []
                if authorized {
                    do { records = try await reader.read(kind, from: start, to: end) }
                    catch is CancellationError { throw CancellationError() }
                    catch { status = "temporarily_unavailable" }
                }
                try Task.checkCancellation()
                let digest = await Task.detached(priority: .utility) { [status, records] in Self.contentDigest(state: status, records: records) }.value
                try Task.checkCancellation()
                let existing = preference(kind)
                if effectiveSkip, existing.pending == nil, existing.lastSynced != nil, existing.lastSyncedDigest == digest {
                    failures[kind] = statusFailure(for: kind, status: status)
                    effectiveSkip = true; continue
                }
                var next = existing; next.revision += 1
                next.pending = .init(device: deviceID, kind: kind, revision: next.revision, state: status, observedAt: now, windowStart: start, windowEnd: end, records: records)
                try await commit(next, kind)
                do { try await deliver(kind, digest: digest) }
                catch let AgentClientError.http(code, _, _, _) where code == 409 {
                    var bumped = preference(kind)
                    bumped.revision = max(bumped.revision + 1, Int64(Date().timeIntervalSince1970))
                    bumped.pending = .init(device: deviceID, kind: kind, revision: bumped.revision, state: status, observedAt: now, windowStart: start, windowEnd: end, records: records)
                    try await commit(bumped, kind); try await deliver(kind, digest: digest)
                }
                failures[kind] = statusFailure(for: kind, status: status)
                effectiveSkip = true
            } catch is CancellationError {
                pendingRefresh.remove(kind); pendingRefreshForceUpload.remove(kind); return
            } catch {
                if case AgentClientError.http(401, _, _, _) = error { background(); onAuthenticationRequired?(error); return }
                if case AgentClientError.http(let code, _, _, _) = error, (400..<500).contains(code) {} else { onLinkFailure?(error) }
                failures[kind] = preference(kind).enabled ? String(localized: "尚未同步到 Mac，连接后重试。") : String(localized: "连接 Mac 后移除副本。")
                return
            }
        } while pendingRefresh.contains(kind) && !Task.isCancelled
    }

    private func snapshot(_ kind: PhoneSourceKind, _ revision: Int64, _ state: String) -> PhoneSourceSnapshot {
        let now = Date()
        return .init(device: deviceID, kind: kind, revision: revision, state: state, observedAt: now, windowStart: now, windowEnd: now, records: [])
    }

    private func deliver(_ kind: PhoneSourceKind, digest: String? = nil) async throws {
        guard let pending = preference(kind).pending else { return }
        try await client.syncPhoneSource(pending)
        let resolvedDigest: String?
        if let digest { resolvedDigest = digest }
        else if pending.state == "disabled" { resolvedDigest = nil }
        else { resolvedDigest = await Task.detached(priority: .utility) { Self.contentDigest(state: pending.state, records: pending.records) }.value }
        var next = preference(kind); next.pending = nil; next.lastSynced = Date()
        next.count = pending.records.count; next.availability = pending.state; next.lastSyncedDigest = resolvedDigest
        try await commit(next, kind)
    }

    private func commit(_ value: Preference, _ kind: PhoneSourceKind) async throws {
        var snapshot = state; snapshot.sources[kind.rawValue] = value
        writeGeneration &+= 1; let gen = writeGeneration
        try await diskWriter.write(snapshot, generation: gen, to: file)
        state.sources[kind.rawValue] = value
    }
}

@MainActor @Observable
final class PhoneDeviceTelemetrySync {
    private struct State: Codable, Sendable {
        let workspaceID: UUID
        var enabled = true
        var revision: Int64 = 0
        var pending: DeviceTelemetrySnapshot?
        var lastSynced: Date?
        var lastPhoneBatteryState: String?
        var lastWatchBatteryState: String?
    }
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let client: AgentClient
    @ObservationIgnored private let diskWriter = AtomicJSONDiskWriter()
    @ObservationIgnored private var writeGeneration: UInt64 = 0
    @ObservationIgnored private var expectedLibraryID: UUID?
    @ObservationIgnored private var latestWatchStatus: WatchStatusObservation?
    @ObservationIgnored private var watchPeerStateProvider: (@MainActor () -> String?)?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var active = false
    @ObservationIgnored nonisolated(unsafe) private var notificationTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var pendingRefresh = false
    @ObservationIgnored var onAuthenticationRequired: ((Error) -> Void)?
    @ObservationIgnored var onLinkFailure: ((Error) -> Void)?

    private var state: State
    private(set) var isSyncing = false
    private(set) var failure: String?

    var enabled: Bool { state.enabled }
    var lastSynced: Date? { state.lastSynced }
    var deletionPending: Bool { state.pending?.state == "disabled" }

    init(directory: URL, deviceID: UUID, connection: AgentConnection, key: String, transport: (any AgentTransport)?,
         expectedLibraryID: UUID? = nil, initialWatchStatus: WatchStatusObservation? = nil,
         watchPeerStateProvider: (@MainActor () -> String?)? = nil, sharedClient: AgentClient? = nil) throws {
        self.directory = directory; self.file = directory.appendingPathComponent("device-telemetry.json")
        self.deviceID = deviceID; self.expectedLibraryID = expectedLibraryID; self.latestWatchStatus = initialWatchStatus
        self.watchPeerStateProvider = watchPeerStateProvider
        if let sharedClient { self.client = sharedClient }
        else {
            guard let endpoint = connection.dataURL else { throw AgentClientError.invalidEndpoint }
            self.client = try AgentClient(baseURL: endpoint, credential: key, assistantID: connection.assistantID, transport: transport)
        }
        if FileManager.default.fileExists(atPath: file.path) {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
            guard state.workspaceID == connection.workspaceID else { throw AgentClientError.invalidInput }
        } else {
            let initial = State(workspaceID: connection.workspaceID, enabled: true); state = initial
            writeGeneration &+= 1; let gen = writeGeneration, writer = diskWriter, target = file
            Task.detached(priority: .utility) { try? await writer.write(initial, generation: gen, to: target) }
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let names: [Notification.Name] = [UIDevice.batteryStateDidChangeNotification, .NSProcessInfoPowerStateDidChange, AVAudioSession.routeChangeNotification]
        notificationTasks = names.map { name in
            Task(priority: .utility) { @MainActor [weak self] in
                for await _ in NotificationCenter.default.notifications(named: name) {
                    guard let self, self.active, self.state.enabled else { continue }
                    await self.refresh()
                }
            }
        }
    }

    deinit { notificationTasks.forEach { $0.cancel() } }

    func updateWatchStatus(_ observation: WatchStatusObservation?, expectedLibraryID: UUID) {
        let prev = Self.watchTelemetry(from: latestWatchStatus, expectedLibraryID: self.expectedLibraryID)
        self.expectedLibraryID = expectedLibraryID; self.latestWatchStatus = observation
        let next = Self.watchTelemetry(from: observation, expectedLibraryID: expectedLibraryID)
        if active, state.enabled,
           prev?.batteryState != next?.batteryState || prev?.fallbackStalled != next?.fallbackStalled {
            Task(priority: .utility) { await refresh() }
        }
    }

    func shouldRefreshOpportunistically(minimumInterval: TimeInterval = 5 * 60) -> Bool {
        if state.pending != nil { return true }
        guard state.enabled else { return false }
        if Self.currentPhoneBatteryState() != state.lastPhoneBatteryState { return true }
        if let ws = Self.watchTelemetry(from: latestWatchStatus, expectedLibraryID: expectedLibraryID)?.batteryState, ws != state.lastWatchBatteryState { return true }
        return state.lastSynced.map { Date().timeIntervalSince($0) >= minimumInterval } ?? true
    }

    func foreground() {
        active = true; guard polling == nil else { return }
        polling = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled { await self?.refresh(); do { try await Task.sleep(for: .seconds(300)) } catch { return } }
        }
    }
    func background() { active = false; polling?.cancel(); polling = nil }

    func enable() async {
        guard !isSyncing else { return }
        do { var next = state; next.enabled = true; try await commit(next); failure = nil }
        catch { failure = String(localized: "设置未保存，请重试。"); return }
        await refresh()
    }

    private func makeTelemetrySnapshot(revision: Int64, state status: String, observedAt: Date = Date(),
                                       phone: DeviceTelemetrySnapshot.PhoneTelemetry? = nil,
                                       watch: DeviceTelemetrySnapshot.WatchTelemetry? = nil,
                                       watchPeerState: String? = nil) -> DeviceTelemetrySnapshot {
        DeviceTelemetrySnapshot(device: deviceID, revision: revision, state: status, observedAt: observedAt,
                                timezone: TimeZone.current.identifier, phone: phone, watch: watch,
                                watchPeerState: watchPeerState)
    }

    private func deliverWithConflictRetry(state status: String, observedAt: Date = Date(),
                                          phone: DeviceTelemetrySnapshot.PhoneTelemetry? = nil,
                                          watch: DeviceTelemetrySnapshot.WatchTelemetry? = nil,
                                          watchPeerState: String? = nil) async throws {
        do { try await deliverPending() }
        catch let AgentClientError.http(code, _, _, _) where code == 409 {
            var bumped = state
            bumped.revision = max(bumped.revision + 1, Int64(Date().timeIntervalSince1970))
            bumped.pending = makeTelemetrySnapshot(revision: bumped.revision, state: status, observedAt: observedAt,
                                                   phone: phone, watch: watch, watchPeerState: watchPeerState)
            try await commit(bumped); try await deliverPending()
        }
    }

    func disable() async {
        guard !isSyncing else { return }
        isSyncing = true; defer { isSyncing = false }
        do {
            var next = state; next.enabled = false; next.revision += 1
            next.pending = makeTelemetrySnapshot(revision: next.revision, state: "disabled")
            try await commit(next)
            try await deliverWithConflictRetry(state: "disabled")
            failure = nil
        } catch {
            failure = enabled ? String(localized: "设置未保存，请重试。") : String(localized: "已停止采集，连接 Mac 后移除设备状态副本。")
        }
    }

    func refresh() async {
        guard state.enabled || state.pending != nil else { return }
        if isSyncing { pendingRefresh = true; return }
        isSyncing = true; defer { isSyncing = false }
        repeat {
            pendingRefresh = false
            guard state.enabled || state.pending != nil else { break }
            do {
                try Task.checkCancellation()
                if !state.enabled {
                    try await deliverWithConflictRetry(state: "disabled")
                } else if state.pending != nil {
                    do { try await deliverPending() }
                    catch let AgentClientError.http(code, _, _, _) where code == 400 || code == 409 || code == 413 || code == 422 {
                        var recovered = state; recovered.pending = nil
                        if code == 409 { recovered.revision = max(recovered.revision + 1, Int64(Date().timeIntervalSince1970)) }
                        try await commit(recovered)
                    }
                }
                if state.enabled {
                    let now = Date(), phone = Self.readPhoneTelemetry(near: directory)
                    let watch = Self.watchTelemetry(from: latestWatchStatus, expectedLibraryID: expectedLibraryID)
                    let peerState = watchPeerStateProvider?()
                    var next = state; next.revision += 1
                    next.pending = makeTelemetrySnapshot(revision: next.revision, state: "enabled", observedAt: now,
                                                         phone: phone, watch: watch, watchPeerState: peerState)
                    try await commit(next)
                    try await deliverWithConflictRetry(state: "enabled", observedAt: now, phone: phone, watch: watch,
                                                       watchPeerState: peerState)
                }
                failure = nil
            } catch is CancellationError { pendingRefresh = false; return }
            catch {
                if case AgentClientError.http(401, _, _, _) = error { background(); onAuthenticationRequired?(error); return }
                if case AgentClientError.http(let code, _, _, _) = error, (400..<500).contains(code) {} else { onLinkFailure?(error) }
                failure = deletionPending ? String(localized: "连接 Mac 后移除设备状态副本。") : String(localized: "尚未同步到 Mac，连接后自动重试。")
                return
            }
        } while pendingRefresh && !Task.isCancelled
    }

    private func deliverPending() async throws {
        guard let pending = state.pending else { return }
        try await client.syncDeviceTelemetry(pending)
        var next = state; next.pending = nil; next.lastSynced = Date()
        next.lastPhoneBatteryState = pending.phone?.batteryState; next.lastWatchBatteryState = pending.watch?.batteryState
        try await commit(next)
    }

    private func commit(_ next: State) async throws {
        writeGeneration &+= 1; let gen = writeGeneration
        try await diskWriter.write(next, generation: gen, to: file)
        state = next
    }

    private static func currentPhoneBatteryState() -> String {
        let device = UIDevice.current; if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        switch device.batteryState {
        case .unknown: return "unknown"; case .unplugged: return "unplugged"
        case .charging: return "charging"; case .full: return "full"
        @unknown default: return "unknown"
        }
    }

    private static func readPhoneTelemetry(near directory: URL) -> DeviceTelemetrySnapshot.PhoneTelemetry {
        let device = UIDevice.current; if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        let rawBattery = device.batteryLevel
        let probe = FileManager.default.fileExists(atPath: directory.path) ? directory : URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let freeBytes: Int64? = (values?.volumeAvailableCapacityForImportantUsage).flatMap { $0 >= 0 ? Int64($0) : nil }
            ?? (values?.volumeAvailableCapacity).flatMap { $0 >= 0 ? Int64($0) : nil }
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.first.map {
            DeviceTelemetrySnapshot.AudioRoute(portType: $0.portType.rawValue, portName: $0.portName)
        }
        return DeviceTelemetrySnapshot.PhoneTelemetry(
            batteryLevel: rawBattery >= 0 ? min(1.0, Double(rawBattery)) : nil, batteryState: currentPhoneBatteryState(),
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: min(3, max(0, ProcessInfo.processInfo.thermalState.rawValue)),
            freeStorageBytes: freeBytes, audioRoute: route
        )
    }

    static func watchTelemetry(from observation: WatchStatusObservation?, expectedLibraryID: UUID?) -> DeviceTelemetrySnapshot.WatchTelemetry? {
        guard let observation, let expectedLibraryID, case .watch(let r) = observation.snapshot.payload,
              r.receiverLibraryInstanceID == expectedLibraryID else { return nil }
        return DeviceTelemetrySnapshot.WatchTelemetry(
            deviceId: observation.snapshot.sourceDeviceID.uuidString.lowercased(),
            sampledAt: observation.snapshot.sampledAt.timeIntervalSince1970, activity: r.activity.rawValue,
            pendingChunkCount: r.pendingChunkCount, pendingBytes: r.pendingBytes, batteryLevel: r.batteryLevel,
            batteryState: r.batteryState ?? "unknown", lowPowerMode: r.lowPowerMode ?? false,
            thermalState: r.thermalState ?? 0, freeStorageBytes: r.freeStorageBytes,
            sourceBuild: observation.snapshot.sourceBuild,
            syncRoute: r.syncRoute,
            wcReachable: r.wcReachable,
            outstandingFiles: r.outstandingFileCount,
            fallbackStalled: r.fallbackQueueStalled,
            hasLocalSync: r.hasLocalSyncEndpoint
        )
    }
}

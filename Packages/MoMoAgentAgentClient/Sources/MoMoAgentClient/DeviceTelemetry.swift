import Foundation

public struct DeviceTelemetrySnapshot: Codable, Equatable, Sendable {
    public struct AudioRoute: Codable, Equatable, Sendable {
        public let portType, portName: String
        public init(portType: String, portName: String) { self.portType = portType; self.portName = portName }
    }
    public struct PhoneTelemetry: Codable, Equatable, Sendable {
        public let batteryLevel: Double?, batteryState: String, lowPowerMode: Bool, thermalState: Int
        public let freeStorageBytes: Int64?, audioRoute: AudioRoute?
        public init(batteryLevel: Double?, batteryState: String, lowPowerMode: Bool, thermalState: Int,
                    freeStorageBytes: Int64? = nil, audioRoute: AudioRoute? = nil) {
            self.batteryLevel = batteryLevel; self.batteryState = batteryState; self.lowPowerMode = lowPowerMode
            self.thermalState = thermalState; self.freeStorageBytes = freeStorageBytes; self.audioRoute = audioRoute
        }
    }
    public struct WatchTelemetry: Codable, Equatable, Sendable {
        public let deviceId: String, sampledAt: Double, activity: String, pendingChunkCount: Int, pendingBytes: Int64
        public let batteryLevel: Double?, batteryState: String, lowPowerMode: Bool, thermalState: Int, freeStorageBytes: Int64?
        public let sourceBuild: String?, syncRoute: String?, wcReachable: Bool?
        public let outstandingFiles: Int?, fallbackStalled: Bool?, hasLocalSync: Bool?
        public init(deviceId: String, sampledAt: Double, activity: String, pendingChunkCount: Int, pendingBytes: Int64,
                    batteryLevel: Double? = nil, batteryState: String = "unknown", lowPowerMode: Bool = false,
                    thermalState: Int = 0, freeStorageBytes: Int64? = nil,
                    sourceBuild: String? = nil, syncRoute: String? = nil, wcReachable: Bool? = nil,
                    outstandingFiles: Int? = nil, fallbackStalled: Bool? = nil, hasLocalSync: Bool? = nil) {
            self.deviceId = deviceId; self.sampledAt = sampledAt; self.activity = activity; self.pendingChunkCount = pendingChunkCount
            self.pendingBytes = pendingBytes; self.batteryLevel = batteryLevel; self.batteryState = batteryState
            self.lowPowerMode = lowPowerMode; self.thermalState = thermalState; self.freeStorageBytes = freeStorageBytes
            self.sourceBuild = sourceBuild; self.syncRoute = syncRoute; self.wcReachable = wcReachable
            self.outstandingFiles = outstandingFiles; self.fallbackStalled = fallbackStalled; self.hasLocalSync = hasLocalSync
        }
    }

    public let deviceId: String, revision: Int64, state: String, observedAt: Double, timezone: String
    public let phone: PhoneTelemetry?, watch: WatchTelemetry?, watchPeerState: String?

    public init(deviceId: String, revision: Int64, state: String, observedAt: Double, timezone: String,
                phone: PhoneTelemetry? = nil, watch: WatchTelemetry? = nil, watchPeerState: String? = nil) {
        self.deviceId = deviceId; self.revision = revision; self.state = state; self.observedAt = observedAt
        self.timezone = timezone; self.phone = phone; self.watch = watch; self.watchPeerState = watchPeerState
    }

    public init(device: UUID, revision: Int64, state: String, observedAt: Date, timezone: String = TimeZone.current.identifier,
                phone: PhoneTelemetry? = nil, watch: WatchTelemetry? = nil, watchPeerState: String? = nil) {
        self.init(deviceId: device.uuidString.lowercased(), revision: revision, state: state,
                  observedAt: observedAt.timeIntervalSince1970, timezone: timezone,
                  phone: phone, watch: watch, watchPeerState: watchPeerState)
    }
}

extension AgentClient {
    public func syncDeviceTelemetry(_ snapshot: DeviceTelemetrySnapshot) async throws {
        struct Receipt: Decodable { let deviceId: String, revision: Int64 }
        let receipt = try await post(Receipt.self, path: ["v1", "device-telemetry"], payload: snapshot, snakeCase: true)
        guard receipt.deviceId == snapshot.deviceId, receipt.revision == snapshot.revision else { throw AgentClientError.invalidResponse }
    }

    public func uploadKeyboardDiagnostics(log: String, appVersion: String, build: String, osVersion: String, deviceModel: String) async throws {
        struct Payload: Encodable { let log, appVersion, build, osVersion, deviceModel: String }
        _ = try await request(path: ["v1", "keyboard-diag"], method: "POST",
                              body: try Self.snakeEncoder().encode(Payload(log: log, appVersion: appVersion, build: build, osVersion: osVersion, deviceModel: deviceModel)),
                              timeout: 15)
    }
}

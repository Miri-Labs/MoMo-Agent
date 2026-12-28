import CryptoKit
import Foundation

// MARK: - Audio Chunk Ingestion & Streaming DTOs

public struct AudioChunkUploadMeta: Codable, Sendable {
    public let chunkId, libraryId, sessionId, deviceId: String, chunkSeq: Int, recordedAt, durationSec: Double
    public let timezoneOffset: Int?, sourceKind, codec: String, sampleRate: Int, sha256: String

    public init(chunkId: String, libraryId: UUID, sessionId: UUID, deviceId: UUID, chunkSeq: Int, recordedAt: Date,
                durationSec: Double, timezoneOffset: Int? = TimeZone.current.secondsFromGMT(), sourceKind: String = "watch",
                codec: String = "aac", sampleRate: Int = 16_000, sha256: String) {
        self.chunkId = chunkId; self.libraryId = libraryId.uuidString.lowercased(); self.sessionId = sessionId.uuidString.lowercased()
        self.deviceId = deviceId.uuidString.lowercased(); self.chunkSeq = chunkSeq; self.recordedAt = recordedAt.timeIntervalSince1970
        self.durationSec = durationSec; self.timezoneOffset = timezoneOffset; self.sourceKind = sourceKind
        self.codec = codec; self.sampleRate = sampleRate; self.sha256 = sha256.lowercased()
    }
}

public struct AudioChunkUploadReceipt: Codable, Sendable, Equatable {
    public let accepted, deduplicated: Bool, chunkId, sourceId, sha256, transcriptionStatus: String
}
public struct AudioChunkBatchItemResult: Codable, Sendable, Equatable {
    public let accepted: Bool, deduplicated: Bool?, chunkId: String, sourceId, sha256, transcriptionStatus: String?, status: Int?, error: String?
}
public struct AudioChunkBatchUploadResponse: Codable, Sendable, Equatable { public let results: [AudioChunkBatchItemResult] }
public struct AudioChunkStatusEntry: Codable, Sendable, Equatable {
    public let uploaded: Bool, verifiedSourceId, sha256, vadStatus, transcriptionStatus: String?, speechSeconds: Double?, error: String?
}
public struct AudioChunkBatchStatusResponse: Codable, Sendable { public let statuses: [String: AudioChunkStatusEntry], filesVerified: Bool? }
public struct SourceAudioChunkItem: Codable, Sendable, Identifiable, Equatable {
    public let chunkId: String, chunkSeq: Int, recordedAt, durationSec, endAt: Double, codec: String, byteSize: Int
    public let exists: Bool, path: String?, vadStatus, transcriptionStatus: String
    public var id: String { chunkId }
}
public struct SourceAudioChunksResponse: Codable, Sendable { public let sourceId: String, chunks: [SourceAudioChunkItem] }

// MARK: - Mac Speech Settings & Transcription Status DTOs

public struct MacSpeechSettings: Codable, Sendable, Equatable {
    public var enabled, paused: Bool, vadThreshold, speakerLockThreshold, speakerLockMargin: Double
    public var windowMaxSeconds, windowFlushSilenceSeconds: Int, languageHint: String, customHotwords: [String]
    public var audioRetentionDays: Int, audioMaxGb: Double, autoEnrollFromConfirm, autoAdaptVoiceprints, autoClaimGuests: Bool

    public init(enabled: Bool = true, paused: Bool = false, vadThreshold: Double = 0.45, speakerLockThreshold: Double = 0.56,
                speakerLockMargin: Double = 0.08, windowMaxSeconds: Int = 60, windowFlushSilenceSeconds: Int = 12,
                languageHint: String = "auto", customHotwords: [String] = [], audioRetentionDays: Int = 30,
                audioMaxGb: Double = 10.0, autoEnrollFromConfirm: Bool = true, autoAdaptVoiceprints: Bool = true, autoClaimGuests: Bool = true) {
        self.enabled = enabled; self.paused = paused; self.vadThreshold = vadThreshold
        self.speakerLockThreshold = speakerLockThreshold; self.speakerLockMargin = speakerLockMargin
        self.windowMaxSeconds = windowMaxSeconds; self.windowFlushSilenceSeconds = windowFlushSilenceSeconds
        self.languageHint = languageHint; self.customHotwords = customHotwords; self.audioRetentionDays = audioRetentionDays
        self.audioMaxGb = audioMaxGb; self.autoEnrollFromConfirm = autoEnrollFromConfirm
        self.autoAdaptVoiceprints = autoAdaptVoiceprints; self.autoClaimGuests = autoClaimGuests
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        vadThreshold = try c.decodeIfPresent(Double.self, forKey: .vadThreshold) ?? 0.45
        speakerLockThreshold = try c.decodeIfPresent(Double.self, forKey: .speakerLockThreshold) ?? 0.56
        speakerLockMargin = try c.decodeIfPresent(Double.self, forKey: .speakerLockMargin) ?? 0.08
        windowMaxSeconds = try c.decodeIfPresent(Int.self, forKey: .windowMaxSeconds) ?? 180
        windowFlushSilenceSeconds = try c.decodeIfPresent(Int.self, forKey: .windowFlushSilenceSeconds) ?? 12
        languageHint = try c.decodeIfPresent(String.self, forKey: .languageHint) ?? "auto"
        customHotwords = try c.decodeIfPresent([String].self, forKey: .customHotwords) ?? []
        audioRetentionDays = try c.decodeIfPresent(Int.self, forKey: .audioRetentionDays) ?? 30
        audioMaxGb = try c.decodeIfPresent(Double.self, forKey: .audioMaxGb) ?? 10.0
        autoEnrollFromConfirm = try c.decodeIfPresent(Bool.self, forKey: .autoEnrollFromConfirm) ?? true
        autoAdaptVoiceprints = try c.decodeIfPresent(Bool.self, forKey: .autoAdaptVoiceprints) ?? true
        autoClaimGuests = try c.decodeIfPresent(Bool.self, forKey: .autoClaimGuests) ?? true
    }
}

public struct MacTranscriptionStatus: Codable, Sendable, Equatable {
    public struct Queue: Codable, Sendable, Equatable { public let pending, processing, done, silent, failed: Int }
    public struct Storage: Codable, Sendable, Equatable { public let chunkCount: Int, totalBytes: Int64, totalMb: Double }
    public struct EngineHealth: Codable, Sendable, Equatable {
        public let reachable, sileroAvailable, mossAvailable, redimnetAvailable, mossLoaded, redimnetLoaded: Bool?
        public let thermalState, error: String?
    }
    public var settings: MacSpeechSettings
    public let queue: Queue, storage: Storage, engine: EngineHealth?, voiceprintCount: Int
}
public struct DictateResponse: Codable, Sendable, Equatable { public let text: String, durationSec, elapsedSec: Double }

// MARK: - Voiceprint Roster & Locking DTOs

public struct VoiceprintSample: Codable, Sendable, Identifiable, Equatable {
    public let id, sourceKind, sourceDevice: String, cleanSeconds, snrDb: Double, hasClip: Bool
    public let originSourceId, originSpanId: String?, createdAt: Double
}

public struct VoiceprintProfile: Codable, Sendable, Identifiable, Equatable {
    public let id, name: String, isOwner, autoClaimed: Bool, aliases: [String], memoryFile: String?, notes: String
    public let sampleCount: Int, totalCleanSeconds: Double, rejectionCount: Int, createdAt, updatedAt: Double, samples: [VoiceprintSample]

    public init(id: String, name: String, isOwner: Bool, autoClaimed: Bool = false, aliases: [String] = [],
                memoryFile: String? = nil, notes: String = "", sampleCount: Int = 0, totalCleanSeconds: Double = 0,
                rejectionCount: Int = 0, createdAt: Double = Date().timeIntervalSince1970,
                updatedAt: Double = Date().timeIntervalSince1970, samples: [VoiceprintSample] = []) {
        self.id = id; self.name = name; self.isOwner = isOwner; self.autoClaimed = autoClaimed; self.aliases = aliases
        self.memoryFile = memoryFile; self.notes = notes; self.sampleCount = sampleCount; self.totalCleanSeconds = totalCleanSeconds
        self.rejectionCount = rejectionCount; self.createdAt = createdAt; self.updatedAt = updatedAt; self.samples = samples
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); name = try c.decode(String.self, forKey: .name); isOwner = try c.decode(Bool.self, forKey: .isOwner)
        autoClaimed = try c.decodeIfPresent(Bool.self, forKey: .autoClaimed) ?? false
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        memoryFile = try c.decodeIfPresent(String.self, forKey: .memoryFile)
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        sampleCount = try c.decodeIfPresent(Int.self, forKey: .sampleCount) ?? 0
        totalCleanSeconds = try c.decodeIfPresent(Double.self, forKey: .totalCleanSeconds) ?? 0
        rejectionCount = try c.decodeIfPresent(Int.self, forKey: .rejectionCount) ?? 0
        createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        samples = try c.decodeIfPresent([VoiceprintSample].self, forKey: .samples) ?? []
    }
}

public struct VoiceprintGuestClusterRef: Codable, Sendable, Equatable {
    public let sourceId, clusterKey: String, spanIds: [String]?
    public init(sourceId: String, clusterKey: String, spanIds: [String]? = nil) { self.sourceId = sourceId; self.clusterKey = clusterKey; self.spanIds = spanIds }
}
public struct VoiceprintGuestPreviewClip: Codable, Sendable, Equatable { public let chunkId: String, startUs, endUs: Int64, durationSec: Double }
public struct VoiceprintUnclaimedGuest: Codable, Sendable, Identifiable, Equatable {
    public let id: String, recordingCount, dayCount, clusterCount, spanCount: Int, totalCleanSeconds, lastSeenAt: Double
    public let sampleExcerpt, representativeSourceId, representativeClusterKey: String, previewClip: VoiceprintGuestPreviewClip?, clusters: [VoiceprintGuestClusterRef]
}
public struct VoiceprintProfilesResponse: Codable, Sendable { public let profiles: [VoiceprintProfile], unclaimedGuests: [VoiceprintUnclaimedGuest]? }
public struct VoiceprintGuestsResponse: Codable, Sendable { public let guests: [VoiceprintUnclaimedGuest] }
public struct VoiceprintRematchSummary: Codable, Sendable, Equatable {
    public let scannedClusters, updatedClusters, updatedSpans: Int, touchedSources: [String], elapsedMs: Double
}
public struct VoiceprintGuestClaimResponse: Codable, Sendable {
    public let success: Bool, profileId: String?, targetName: String, isOwner: Bool, claimedClusters, enrolledSamples, updatedSpanCount: Int
    public let touchedSources: [String], rematch: VoiceprintRematchSummary?, rematchScheduled: Bool?
}
public struct VoiceprintGuestDismissResponse: Codable, Sendable { public let success: Bool, dismissalId: String }
public struct VoiceprintSampleEnrollResponse: Codable, Sendable {
    public struct Quality: Codable, Sendable { public let cleanSeconds, snrDb, rmsDb: Double?, bucketFrames: Int?, latencyMs: Double? }
    public let quality: Quality, rematch: VoiceprintRematchSummary, profile: VoiceprintProfile
}
public struct VoiceprintBindResponse: Codable, Sendable {
    public let success: Bool, sourceId: String, profileId: String?, targetName: String, isOwner, enrolledVoiceprint: Bool
    public let enrolledSamples, updatedSpanCount: Int, rematch: VoiceprintRematchSummary?, rematchScheduled: Bool?
}
public struct VoiceprintRejectResponse: Codable, Sendable {
    public let success: Bool, profileId, speaker: String?, rejectedVectors, affectedSpans: Int
}

// MARK: - AgentClient Speech & Voiceprint Methods

extension AgentClient {
    private static func shortHexDigest(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    private static func audioContentType(for filenameOrCodec: String) -> String {
        let lower = filenameOrCodec.lowercased()
        return (lower.hasSuffix(".wav") || ["wav", "pcm", "pcmint16", "pcmfloat32"].contains(lower)) ? "audio/wav" : "audio/mp4"
    }

    public func uploadAudioChunk(meta: AudioChunkUploadMeta, audioData: Data, timeout: TimeInterval = 45) async throws -> AudioChunkUploadReceipt {
        let metaB64 = try Self.snakeEncoder().encode(meta).base64EncodedString()
        return try await rawDecode(AudioChunkUploadReceipt.self, path: ["v1", "audio", "chunks"], method: "POST", body: audioData,
                                   contentType: Self.audioContentType(for: meta.codec),
                                   extraHeaders: ["X-MoMo-Chunk-Meta": metaB64, "Idempotency-Key": "chunk-\(meta.chunkId.lowercased())-\(meta.sha256.prefix(16))"],
                                   timeout: timeout, bypassDataChannel: true)
    }

    public func uploadAudioChunksBatch(items: [(meta: AudioChunkUploadMeta, audioData: Data)], timeout: TimeInterval = 60) async throws -> AudioChunkBatchUploadResponse {
        guard !items.isEmpty else { return AudioChunkBatchUploadResponse(results: []) }
        struct Entry: Encodable {
            let chunkId, libraryId, sessionId, deviceId: String, chunkSeq: Int, recordedAt, durationSec: Double
            let timezoneOffset: Int?, sourceKind, codec: String, sampleRate: Int, sha256: String, byteSize: Int
        }
        struct Manifest: Encodable { let chunks: [Entry] }
        let entries = items.map { p in
            Entry(chunkId: p.meta.chunkId, libraryId: p.meta.libraryId, sessionId: p.meta.sessionId, deviceId: p.meta.deviceId,
                  chunkSeq: p.meta.chunkSeq, recordedAt: p.meta.recordedAt, durationSec: p.meta.durationSec,
                  timezoneOffset: p.meta.timezoneOffset, sourceKind: p.meta.sourceKind, codec: p.meta.codec,
                  sampleRate: p.meta.sampleRate, sha256: p.meta.sha256, byteSize: p.audioData.count)
        }
        let manifestData = try Self.snakeEncoder().encode(Manifest(chunks: entries))
        var body = Data(capacity: 4 + manifestData.count + items.reduce(0) { $0 + $1.audioData.count })
        var headerLenBE = UInt32(manifestData.count).bigEndian
        withUnsafeBytes(of: &headerLenBE) { body.append(contentsOf: $0) }
        body.append(manifestData)
        for pair in items { body.append(pair.audioData) }
        return try await rawDecode(AudioChunkBatchUploadResponse.self, path: ["v1", "audio", "chunks", "batch"], method: "POST",
                                   body: body, contentType: "application/octet-stream",
                                   extraHeaders: ["Idempotency-Key": "batch-\(Self.shortHexDigest(manifestData))"],
                                   timeout: timeout, bypassDataChannel: true)
    }

    public func audioChunkBatchStatus(chunkIDs: [String], verifyFiles: Bool = false) async throws -> AudioChunkBatchStatusResponse {
        struct Payload: Encodable { let chunkIds: [String], verifyFiles: Bool? }
        let body = try Self.snakeEncoder().encode(Payload(chunkIds: chunkIDs, verifyFiles: verifyFiles ? true : nil))
        let data = try await readSpeechState(path: ["v1", "audio", "chunks", "batch-status"], method: "POST", body: body,
                                             extraHeaders: ["Idempotency-Key": "batch-status-\(UUID().uuidString.lowercased())"],
                                             timeout: verifyFiles ? 5 : 20)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawStatuses = root["statuses"] as? [String: Any] else {
            return AudioChunkBatchStatusResponse(statuses: [:], filesVerified: nil)
        }
        let dec = Self.snakeDecoder()
        var decoded: [String: AudioChunkStatusEntry] = [:]; decoded.reserveCapacity(rawStatuses.count)
        for (k, v) in rawStatuses {
            if let d = try? JSONSerialization.data(withJSONObject: v), let e = try? dec.decode(AudioChunkStatusEntry.self, from: d) { decoded[k] = e }
        }
        return AudioChunkBatchStatusResponse(statuses: decoded, filesVerified: root["files_verified"] as? Bool)
    }

    public func sourceAudioChunks(sourceID: String, timeout: TimeInterval = 30) async throws -> SourceAudioChunksResponse {
        try await rawDecode(SourceAudioChunksResponse.self, path: ["v1", "audio", "chunks"],
                            query: [.init(name: "source_id", value: sourceID)], timeout: timeout, bypassDataChannel: true)
    }

    public func audioStreamURLRequest(chunkID: String? = nil, sourceID: String? = nil, atTimestamp: Double? = nil) throws -> URLRequest {
        var q: [URLQueryItem] = []
        if let chunkID { q.append(.init(name: "chunk_id", value: chunkID)) }
        if let sourceID { q.append(.init(name: "source_id", value: sourceID)) }
        if let atTimestamp { q.append(.init(name: "at", value: String(format: "%.3f", atTimestamp))) }
        return try authorizedURLRequest(path: ["v1", "audio", "stream"], query: q)
    }

    public func fetchAudioChunkStream(chunkID: String, timeout: TimeInterval = 30) async throws -> Data {
        try await rawRequest(path: ["v1", "audio", "stream"], query: [.init(name: "chunk_id", value: chunkID.lowercased())],
                             timeout: timeout, bypassDataChannel: true)
    }

    public func fetchAudioClip(chunkID: UUID, startMicroseconds: Int64, endMicroseconds: Int64) async throws -> Data {
        try await fetchAudioClip(chunkIDString: chunkID.uuidString.lowercased(), startMicroseconds: startMicroseconds, endMicroseconds: endMicroseconds)
    }

    public func fetchAudioClip(chunkIDString: String, startMicroseconds: Int64, endMicroseconds: Int64) async throws -> Data {
        try await rawRequest(path: ["v1", "audio", "clip"],
                             query: [.init(name: "chunk_id", value: chunkIDString), .init(name: "start_us", value: String(startMicroseconds)), .init(name: "end_us", value: String(endMicroseconds))],
                             timeout: 30, bypassDataChannel: true)
    }

    public func transcriptionStatus() async throws -> MacTranscriptionStatus { try await transcriptionStatus(timeout: 15) }

    func transcriptionStatus(timeout: TimeInterval) async throws -> MacTranscriptionStatus {
        try Self.snakeDecoder().decode(MacTranscriptionStatus.self, from: await readSpeechState(path: ["v1", "transcription", "status"], timeout: timeout))
    }

    private func readSpeechState(path: [String], method: String = "GET", body: Data? = nil,
                                 extraHeaders: [String: String] = [:], timeout: TimeInterval) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await rawRequest(path: path, method: method, body: body, extraHeaders: extraHeaders, timeout: timeout) }
            group.addTask { try await Task.sleep(for: .seconds(timeout)); throw URLError(.timedOut) }
            defer { group.cancelAll() }
            guard let response = try await group.next() else { throw CancellationError() }
            return response
        }
    }

    public func requestRetranscribe(sourceID: String, onlyFailed: Bool = false, timeout: TimeInterval = 20) async throws {
        struct Payload: Encodable { let sourceId: String, onlyFailed: Bool }
        _ = try await rawRequest(path: ["v1", "transcription", "retranscribe"], method: "POST",
                                 body: try Self.snakeEncoder().encode(Payload(sourceId: sourceID, onlyFailed: onlyFailed)),
                                 extraHeaders: ["Idempotency-Key": "retranscribe-\(sourceID.lowercased())-\(onlyFailed ? "failed" : "all")-\(UUID().uuidString.prefix(8).lowercased())"],
                                 timeout: timeout)
    }

    public func speechSettings() async throws -> MacSpeechSettings {
        try await rawDecode(MacSpeechSettings.self, path: ["v1", "speech", "settings"])
    }

    public func updateSpeechSettings(_ settings: MacSpeechSettings) async throws -> MacSpeechSettings {
        try await rawDecode(MacSpeechSettings.self, path: ["v1", "speech", "settings"], method: "PATCH", body: try Self.snakeEncoder().encode(settings))
    }

    public func dictateAudio(_ audioData: Data, filename: String = "dictate.m4a") async throws -> DictateResponse {
        try await rawDecode(DictateResponse.self, path: ["v1", "speech", "dictate"], method: "POST", body: audioData,
                            contentType: Self.audioContentType(for: filename),
                            extraHeaders: ["X-MoMo-Filename": filename, "Idempotency-Key": "dictate-\(Self.shortHexDigest(audioData))"],
                            timeout: 60, bypassDataChannel: true)
    }

    // MARK: - Voiceprints API

    public func voiceprintProfiles(compact: Bool = false, timeout: TimeInterval = 15) async throws -> [VoiceprintProfile] {
        try await voiceprintRoster(compact: compact, includeGuests: false, timeout: timeout).profiles
    }

    public func voiceprintRoster(compact: Bool = false, includeGuests: Bool = true, timeout: TimeInterval = 15) async throws -> VoiceprintProfilesResponse {
        var q: [URLQueryItem] = []
        if compact { q.append(.init(name: "compact", value: "1")) }
        if includeGuests { q.append(.init(name: "include_guests", value: "1")) }
        return try await rawDecode(VoiceprintProfilesResponse.self, path: ["v1", "voiceprints", "profiles"], query: q, timeout: timeout)
    }

    public func unclaimedVoiceprintGuests(limit: Int = 8, minRecordings: Int = 2, timeout: TimeInterval = 15) async throws -> [VoiceprintUnclaimedGuest] {
        try await rawDecode(VoiceprintGuestsResponse.self, path: ["v1", "voiceprints", "guests"],
                            query: [.init(name: "limit", value: String(limit)), .init(name: "min_recordings", value: String(minRecordings))], timeout: timeout).guests
    }

    public func claimUnclaimedGuest(clusters: [VoiceprintGuestClusterRef], profileID: String? = nil, targetName: String? = nil,
                                    isOwner: Bool = false, enrollVoiceprint: Bool = true, rematchHistory: Bool = true,
                                    asyncRematch: Bool = false, timeout: TimeInterval = 30) async throws -> VoiceprintGuestClaimResponse {
        struct Payload: Encodable {
            let clusters: [VoiceprintGuestClusterRef], profileId, targetName: String?, isOwner, enrollVoiceprint, rematchHistory, asyncRematch: Bool
        }
        let body = try Self.snakeEncoder().encode(Payload(clusters: clusters, profileId: profileID, targetName: targetName, isOwner: isOwner,
                                                          enrollVoiceprint: enrollVoiceprint, rematchHistory: rematchHistory, asyncRematch: asyncRematch))
        return try await rawDecode(VoiceprintGuestClaimResponse.self, path: ["v1", "voiceprints", "guests", "claim"], method: "POST",
                                   body: body, extraHeaders: ["Idempotency-Key": "claim-guest-\(Self.shortHexDigest(body))"], timeout: timeout)
    }

    public func dismissUnclaimedGuest(clusters: [VoiceprintGuestClusterRef], timeout: TimeInterval = 20) async throws -> VoiceprintGuestDismissResponse {
        struct Payload: Encodable { let clusters: [VoiceprintGuestClusterRef] }
        let body = try Self.snakeEncoder().encode(Payload(clusters: clusters))
        return try await rawDecode(VoiceprintGuestDismissResponse.self, path: ["v1", "voiceprints", "guests", "dismiss"], method: "POST",
                                   body: body, extraHeaders: ["Idempotency-Key": "dismiss-guest-\(Self.shortHexDigest(body))"], timeout: timeout)
    }

    public func voiceprintProfile(id: String, timeout: TimeInterval = 15) async throws -> VoiceprintProfile {
        try await rawDecode(VoiceprintProfile.self, path: ["v1", "voiceprints", "profiles", id], timeout: timeout)
    }

    private struct ProfileUpsertPayload: Encodable { let name: String, isOwner: Bool, aliases: [String], memoryFile: String?, notes: String }

    public func createVoiceprintProfile(name: String, isOwner: Bool = false, aliases: [String] = [], memoryFile: String? = nil,
                                        notes: String = "", timeout: TimeInterval = 25) async throws -> VoiceprintProfile {
        try await rawDecode(VoiceprintProfile.self, path: ["v1", "voiceprints", "profiles"], method: "POST",
                            body: try Self.snakeEncoder().encode(ProfileUpsertPayload(name: name, isOwner: isOwner, aliases: aliases, memoryFile: memoryFile, notes: notes)),
                            timeout: timeout)
    }

    public func updateVoiceprintProfile(id: String, name: String, isOwner: Bool, aliases: [String], memoryFile: String? = nil,
                                        notes: String = "", timeout: TimeInterval = 25) async throws -> VoiceprintProfile {
        try await rawDecode(VoiceprintProfile.self, path: ["v1", "voiceprints", "profiles", id], method: "PATCH",
                            body: try Self.snakeEncoder().encode(ProfileUpsertPayload(name: name, isOwner: isOwner, aliases: aliases, memoryFile: memoryFile, notes: notes)),
                            timeout: timeout)
    }

    public func deleteVoiceprintProfile(id: String, timeout: TimeInterval = 25) async throws {
        _ = try await rawRequest(path: ["v1", "voiceprints", "profiles", id], method: "DELETE", timeout: timeout)
    }

    public func enrollVoiceprintSample(profileID: String, audioData: Data, filename: String = "sample.m4a", sourceDevice: String = "iphone") async throws -> VoiceprintSampleEnrollResponse {
        try await rawDecode(VoiceprintSampleEnrollResponse.self, path: ["v1", "voiceprints", "profiles", profileID, "samples"], method: "POST",
                            body: audioData, contentType: Self.audioContentType(for: filename),
                            extraHeaders: ["X-MoMo-Filename": filename, "X-MoMo-Device-Kind": sourceDevice], timeout: 90, bypassDataChannel: true)
    }

    public func deleteVoiceprintSample(profileID: String, sampleID: String, timeout: TimeInterval = 25) async throws {
        _ = try await rawRequest(path: ["v1", "voiceprints", "profiles", profileID, "samples", sampleID], method: "DELETE", timeout: timeout)
    }

    public func voiceprintSampleAudioRequest(profileID: String, sampleID: String) throws -> URLRequest {
        try authorizedURLRequest(path: ["v1", "voiceprints", "profiles", profileID, "samples", sampleID, "audio"])
    }

    public func fetchVoiceprintSampleAudio(profileID: String, sampleID: String) async throws -> Data {
        try await rawRequest(path: ["v1", "voiceprints", "profiles", profileID, "samples", sampleID, "audio"], timeout: 30, bypassDataChannel: true)
    }

    public func bindTranscriptSpeaker(sourceID: String, spanIDs: [String]? = nil, clusterKey: String? = nil, profileID: String? = nil,
                                      targetName: String? = nil, isOwner: Bool = false, enrollVoiceprint: Bool = false,
                                      rematchHistory: Bool = true, asyncRematch: Bool = false, scope: String = "cluster",
                                      timeout: TimeInterval = 25) async throws -> VoiceprintBindResponse {
        struct Payload: Encodable {
            let sourceId: String, spanIds: [String]?, clusterKey, profileId, targetName: String?
            let isOwner, enrollVoiceprint, rematchHistory, asyncRematch: Bool, scope: String
        }
        let body = try Self.snakeEncoder().encode(Payload(sourceId: sourceID, spanIds: spanIDs, clusterKey: clusterKey, profileId: profileID, targetName: targetName,
                                                          isOwner: isOwner, enrollVoiceprint: enrollVoiceprint, rematchHistory: rematchHistory, asyncRematch: asyncRematch, scope: scope))
        return try await rawDecode(VoiceprintBindResponse.self, path: ["v1", "voiceprints", "bind-transcript"], method: "POST", body: body, timeout: timeout)
    }

    public func rejectSpeakerMatch(sourceID: String, profileID: String? = nil, speakerName: String? = nil, spanIDs: [String]? = nil,
                                   clusterKey: String? = nil, timeout: TimeInterval = 25) async throws -> VoiceprintRejectResponse {
        struct Payload: Encodable { let sourceId: String, profileId, speakerName: String?, spanIds: [String]?, clusterKey: String? }
        let body = try Self.snakeEncoder().encode(Payload(sourceId: sourceID, profileId: profileID, speakerName: speakerName, spanIds: spanIDs, clusterKey: clusterKey))
        return try await rawDecode(VoiceprintRejectResponse.self, path: ["v1", "voiceprints", "reject"], method: "POST", body: body, timeout: timeout)
    }

    public func rematchVoiceprints(profileIDs: [String]? = nil) async throws -> VoiceprintRematchSummary {
        struct Payload: Encodable { let profileIds: [String]? }
        return try await rawDecode(VoiceprintRematchSummary.self, path: ["v1", "voiceprints", "rematch"], method: "POST",
                                   body: try Self.snakeEncoder().encode(Payload(profileIds: profileIDs)),
                                   extraHeaders: ["Idempotency-Key": "rematch-\(UUID().uuidString.lowercased())"])
    }
}

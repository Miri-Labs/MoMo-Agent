import Foundation
import Network

/// Loopback-only HTTP/1.1 service exposing native CoreML speech capabilities to `context_server.py`:
///   - `GET  /internal/v1/health`
///   - `POST /internal/v1/vad` (Silero VAD + fail-open in-memory acoustic context tagging)
///   - `POST /internal/v1/acoustic` (MIT AST AudioSet CoreML / Apple SoundAnalysis)
///   - `POST /internal/v1/transcribe-window`
///   - `POST /internal/v1/embed`
///   - `POST /internal/v1/dictate`
///   - `POST /internal/v1/unload`
public final class MacSpeechHTTPServer: @unchecked Sendable {
    public let port: UInt16
    public let authToken: String
    public let bundleManager: CoreMLBundleManager

    private let listenerQueue = DispatchQueue(label: "com.momoagent.macspeech.http", qos: .userInitiated)
    private let vadQueue = DispatchQueue(label: "com.momoagent.macspeech.vad", qos: .userInitiated)
    private let acousticQueue = DispatchQueue(label: "com.momoagent.macspeech.acoustic", qos: .utility)
    private let prepQueue = DispatchQueue(label: "com.momoagent.macspeech.prep", qos: .userInitiated, attributes: .concurrent)
    private let inferenceScheduler = PriorityInferenceScheduler(label: "com.momoagent.macspeech.inference")
    private var listener: NWListener?

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    private static func logError(_ message: String) {
        if let data = "[MacSpeechHTTPServer] \(message)\n".data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    public init(port: UInt16, authToken: String, bundleManager: CoreMLBundleManager) {
        self.port = port
        self.authToken = authToken
        self.bundleManager = bundleManager
    }

    public func start() throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SpeechEngineError.invalidRequest("Invalid port: \(port)")
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let l = try NWListener(using: params)
        let readySem = DispatchSemaphore(value: 0)
        final class StartState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var error: Error?
            func finish(error: Error? = nil) -> Bool {
                lock.lock(); defer { lock.unlock() }
                if finished { return false }
                finished = true
                self.error = error
                return true
            }
            func currentError() -> Error? {
                lock.lock(); defer { lock.unlock() }
                return error
            }
        }
        let stateBox = StartState()

        l.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if stateBox.finish(error: nil) { readySem.signal() }
            case .waiting(let err):
                if stateBox.finish(error: err) { readySem.signal() }
            case .failed(let err):
                if stateBox.finish(error: err) { readySem.signal() }
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        l.start(queue: listenerQueue)
        self.listener = l

        let waitResult = readySem.wait(timeout: .now() + 3)
        if waitResult == .timedOut {
            _ = stateBox.finish(error: SpeechEngineError.invalidRequest("Timed out binding MacSpeechHTTPServer on port \(port)"))
            l.cancel()
            self.listener = nil
            throw stateBox.currentError() ?? SpeechEngineError.invalidRequest("Timed out starting speech server")
        }
        if let startError = stateBox.currentError() {
            l.cancel()
            self.listener = nil
            throw startError
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - HTTP/1.1 connection framing

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: listenerQueue)
        receiveRequest(conn: conn, buffer: Data())
    }

    private func receiveRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else {
                conn.cancel()
                return
            }
            if error != nil {
                conn.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }

            let headerSep = Data("\r\n\r\n".utf8)
            if let sepRange = acc.range(of: headerSep) {
                let headerData = acc[..<sepRange.lowerBound]
                let bodyStart = sepRange.upperBound
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    self.sendResponse(conn: conn, status: 400, json: ["error": "Invalid HTTP headers"])
                    return
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let reqLine = lines.first else {
                    self.sendResponse(conn: conn, status: 400, json: ["error": "Empty request"])
                    return
                }
                let parts = reqLine.split(separator: " ", maxSplits: 2)
                guard parts.count >= 2 else {
                    self.sendResponse(conn: conn, status: 400, json: ["error": "Malformed request line"])
                    return
                }
                let method = String(parts[0])
                let rawPath = String(parts[1]).split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }
                let maxBodyBytes = 16 * 1024 * 1024
                let rawLength = headers["content-length"] ?? "0"
                guard let contentLength = Int(rawLength), contentLength >= 0, contentLength <= maxBodyBytes else {
                    self.sendResponse(conn: conn, status: 400, json: ["error": "Invalid or oversized Content-Length"])
                    return
                }
                let receivedBodyBytes = acc.count - bodyStart
                if receivedBodyBytes < contentLength {
                    if isComplete {
                        self.sendResponse(conn: conn, status: 400, json: ["error": "Truncated HTTP request body"])
                        return
                    }
                    self.receiveRequest(conn: conn, buffer: acc)
                    return
                }
                let body = Data(acc[bodyStart..<(bodyStart + contentLength)])
                self.dispatchRequest(conn: conn, method: method, path: rawPath, headers: headers, body: body)
                return
            }

            if isComplete || acc.count > 16 * 1024 * 1024 {
                self.sendResponse(conn: conn, status: 400, json: ["error": "Incomplete or oversized request"])
                return
            }
            self.receiveRequest(conn: conn, buffer: acc)
        }
    }

    private func dispatchRequest(
        conn: NWConnection,
        method: String,
        path: String,
        headers: [String: String],
        body: Data
    ) {
        if method == "GET" && path == "/internal/v1/health" {
            let st = bundleManager.status()
            sendEncodable(conn: conn, status: 200, value: st)
            return
        }

        // Authenticate all mutating/inference endpoints if token configured
        if !authToken.isEmpty {
            let expected = "Bearer \(authToken)"
            if headers["authorization"] != expected {
                sendResponse(conn: conn, status: 401, json: ["error": "Unauthorized"])
                return
            }
        }

        // Run CPU-only Silero VAD (~0.13s) + fail-open in-memory acoustic tagging on `vadQueue`
        // so chunks are never head-of-line blocked behind multi-minute MOSS CoreML decodes on `workerQueue`.
        if method == "POST" && path == "/internal/v1/vad" {
            vadQueue.async { [weak self] in
                guard let self else { return }
                do {
                    let req = try Self.makeDecoder().decode(VADRequest.self, from: body)
                    let decoded = try AudioDecoder.decodeFile(at: URL(fileURLWithPath: req.audioPath))
                    let res = self.bundleManager.getVAD().detectSpeech(
                        samples: decoded.samples,
                        threshold: req.threshold ?? 0.45,
                        minSpeechSec: req.minSpeechSec ?? 0.25,
                        minSilenceSec: req.minSilenceSec ?? 0.50
                    )
                    let acoustic: AcousticAnalysisResult?
                    if req.analyzeAcoustic ?? true {
                        let pref = req.acousticEngine.flatMap(AcousticEnginePreference.init(rawValue:)) ?? .auto
                        let analyzed = AcousticContextAnalyzer.analyze(
                            samples: decoded.samples,
                            bundleManager: self.bundleManager,
                            preference: pref
                        )
                        acoustic = analyzed.totalWindows > 0 ? analyzed : nil
                    } else {
                        acoustic = nil
                    }
                    let resp = VADWithAcousticResponse(vad: res, acoustic: acoustic)
                    self.sendEncodable(conn: conn, status: 200, value: resp)
                } catch {
                    self.handleRequestError(conn: conn, method: method, path: path, error: error)
                }
            }
            return
        }

        if method == "POST" && path == "/internal/v1/acoustic" {
            let cancelToken = MOSSTranscriber.CancellationToken()
            monitorClientDisconnect(conn: conn, cancelToken: cancelToken)
            acousticQueue.async { [weak self] in
                guard let self else { return }
                do {
                    if cancelToken.isCancelled {
                        throw SpeechEngineError.cancelled
                    }
                    let req = try Self.makeDecoder().decode(AcousticRequest.self, from: body)
                    let decoded = try AudioDecoder.decodeFile(at: URL(fileURLWithPath: req.audioPath))
                    if cancelToken.isCancelled {
                        throw SpeechEngineError.cancelled
                    }
                    let pref = req.engine.flatMap(AcousticEnginePreference.init(rawValue:)) ?? .auto
                    let res = AcousticContextAnalyzer.analyze(
                        samples: decoded.samples,
                        bundleManager: self.bundleManager,
                        preference: pref
                    )
                    self.sendEncodable(conn: conn, status: 200, value: res)
                } catch {
                    self.handleRequestError(conn: conn, method: method, path: path, error: error)
                }
            }
            return
        }

        if method == "POST" && path == "/internal/v1/unload" {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                self.bundleManager.unloadHeavyModels()
                self.sendResponse(conn: conn, status: 200, json: ["ok": true])
            }
            return
        }

        let cancelToken = MOSSTranscriber.CancellationToken()
        monitorClientDisconnect(conn: conn, cancelToken: cancelToken)

        // Decode audio on concurrent CPU `prepQueue` BEFORE acquiring the serialized ANE scheduler,
        // so the next Live/Backfill/Dictate window finishes AAC->PCM decode while ANE is still busy
        // and enters ANE in strict priority order (dictate > live/embed > backfill) with zero dead time.
        prepQueue.async { [weak self] in
            guard let self else { return }
            do {
                if cancelToken.isCancelled {
                    throw SpeechEngineError.cancelled
                }
                let decoder = Self.makeDecoder()
                switch (method, path) {
                case ("POST", "/internal/v1/transcribe-window"):
                    let req = try decoder.decode(TranscribeWindowRequest.self, from: body)
                    guard !req.audioPaths.isEmpty else {
                        throw SpeechEngineError.invalidRequest("audio_paths must not be empty")
                    }
                    let urls = req.audioPaths.map { URL(fileURLWithPath: $0) }
                    let (decoded, _) = try AudioDecoder.decodeConcatenated(urls: urls)
                    let normalized = AudioDecoder.applyGentleGainNormalization(decoded.samples)
                    let priority: InferencePriority = (req.lane?.lowercased() == "live") ? .live : .backfill

                    self.inferenceScheduler.enqueue(priority: priority) { [weak self] in
                        guard let self else { return }
                        do {
                            if cancelToken.isCancelled {
                                throw SpeechEngineError.cancelled
                            }
                            let tx = try self.runMOSSWithSelfHealing(cancelToken: cancelToken) { moss in
                                try moss.transcribe(
                                    samples: normalized,
                                    hotwords: req.hotwords ?? [],
                                    languageHint: req.languageHint,
                                    allowBisectRetry: req.allowBisectRetry ?? true,
                                    cancelToken: cancelToken
                                )
                            }

                            var speakerEmbeddings: [SpeakerClusterEmbedding] = []
                            if !cancelToken.isCancelled && (req.extractSpeakerEmbeddings ?? true) && self.bundleManager.redimnetAvailable && !tx.segments.isEmpty {
                                if let encoder = try? self.bundleManager.getReDimNet() {
                                    let segInputs = tx.segments.map {
                                        SpeakerSegmentInput(speakerTag: $0.speakerTag, startSec: $0.startSec, endSec: $0.endSec)
                                    }
                                    speakerEmbeddings = encoder.extractPerSpeakerEmbeddings(
                                        windowSamples: decoded.samples,
                                        segments: segInputs,
                                        vad: self.bundleManager.getVAD()
                                    )
                                }
                            }

                            let resp = TranscribeWindowResponse(
                                segments: tx.segments,
                                speakerEmbeddings: speakerEmbeddings,
                                rawText: tx.rawText,
                                durationSec: tx.durationSec,
                                encodeSec: tx.encodeSec,
                                decodeSec: tx.decodeSec,
                                totalSec: tx.totalSec,
                                generatedTokens: tx.generatedTokens,
                                possiblyTruncated: tx.possiblyTruncated,
                                retriedWithBisection: tx.retriedWithBisection,
                                acceleratorMask: tx.acceleratorMask
                            )
                            self.sendEncodable(conn: conn, status: 200, value: resp)
                        } catch {
                            self.handleRequestError(conn: conn, method: method, path: path, error: error)
                        }
                    }

                case ("POST", "/internal/v1/embed"):
                    let req = try decoder.decode(EmbedRequest.self, from: body)
                    let decoded = try AudioDecoder.decodeFile(at: URL(fileURLWithPath: req.audioPath))
                    let slice: [Float]
                    if let s = req.startSec, let e = req.endSec, e > s {
                        slice = AudioDecoder.slice(decoded.samples, startSec: s, endSec: e)
                    } else {
                        slice = decoded.samples
                    }
                    self.inferenceScheduler.enqueue(priority: .live) { [weak self] in
                        guard let self else { return }
                        do {
                            if cancelToken.isCancelled {
                                throw SpeechEngineError.cancelled
                            }
                            let encoder = try self.bundleManager.getReDimNet()
                            let vad = (req.applyVad ?? true) ? self.bundleManager.getVAD() : nil
                            let res = try encoder.extractEmbedding(
                                samples: slice,
                                vad: vad,
                                requireMinSeconds: req.minSeconds ?? ReDimNetVoiceEncoder.minCleanSeconds
                            )
                            self.sendEncodable(conn: conn, status: 200, value: res)
                        } catch {
                            self.handleRequestError(conn: conn, method: method, path: path, error: error)
                        }
                    }

                case ("POST", "/internal/v1/dictate"):
                    let req = try decoder.decode(DictateRequest.self, from: body)
                    let decoded = try AudioDecoder.decodeFile(at: URL(fileURLWithPath: req.audioPath))
                    let normalized = AudioDecoder.applyGentleGainNormalization(decoded.samples)
                    self.inferenceScheduler.enqueue(priority: .dictate) { [weak self] in
                        guard let self else { return }
                        do {
                            if cancelToken.isCancelled {
                                throw SpeechEngineError.cancelled
                            }
                            let res = try self.runMOSSWithSelfHealing(cancelToken: cancelToken) { moss in
                                try moss.dictate(samples: normalized, hotwords: req.hotwords ?? [], cancelToken: cancelToken)
                            }
                            self.sendEncodable(
                                conn: conn,
                                status: 200,
                                value: DictateResponse(text: res.text, durationSec: res.durationSec, elapsedSec: res.elapsedSec)
                            )
                        } catch {
                            self.handleRequestError(conn: conn, method: method, path: path, error: error)
                        }
                    }

                default:
                    self.sendResponse(conn: conn, status: 404, json: ["error": "Not found: \(method) \(path)"])
                }
            } catch {
                self.handleRequestError(conn: conn, method: method, path: path, error: error)
            }
        }
    }

    private func monitorClientDisconnect(conn: NWConnection, cancelToken: MOSSTranscriber.CancellationToken) {
        conn.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed:
                cancelToken.cancel()
            default:
                break
            }
        }
        // Passive receive detects client-side TCP FIN (e.g. Python urllib timeout) immediately while inference runs.
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            if isComplete || error != nil {
                cancelToken.cancel()
            }
        }
    }

    private func runMOSSWithSelfHealing<T>(
        cancelToken: MOSSTranscriber.CancellationToken,
        operation: (MOSSTranscriber) throws -> T
    ) throws -> T {
        do {
            let moss = try bundleManager.getMOSS()
            return try operation(moss)
        } catch SpeechEngineError.inferenceFailed(let reason) {
            Self.logError("MOSS inference failed (\(reason)); recycling CoreML handle for one-shot recovery")
            bundleManager.invalidateMOSS()
            if cancelToken.isCancelled {
                throw SpeechEngineError.cancelled
            }
            if reason.localizedCaseInsensitiveContains("non-finite") {
                do {
                    let gpuFallback = try bundleManager.makeFallbackMOSS(computeMode: .cpuAndGPU)
                    return try operation(gpuFallback)
                } catch SpeechEngineError.inferenceFailed(let gpuReason) where gpuReason.localizedCaseInsensitiveContains("non-finite") {
                    Self.logError("MOSS CPU+GPU fallback also hit non-finite (\(gpuReason)); retrying on CPU-only")
                    if cancelToken.isCancelled {
                        throw SpeechEngineError.cancelled
                    }
                    let cpuFallback = try bundleManager.makeFallbackMOSS(computeMode: .cpuOnly)
                    return try operation(cpuFallback)
                }
            }
            let fresh = try bundleManager.getMOSS()
            return try operation(fresh)
        }
    }

    private func handleRequestError(conn: NWConnection, method: String, path: String, error: Error) {
        if case SpeechEngineError.cancelled = error {
            Self.logError("\(method) \(path) cancelled (client disconnected)")
            conn.cancel()
            return
        }
        let status: Int
        switch error {
        case SpeechEngineError.invalidBundle: status = 503
        case SpeechEngineError.inferenceFailed: status = 500
        case is DecodingError, SpeechEngineError.invalidRequest, SpeechEngineError.audioDecodeFailed, SpeechEngineError.audioTooShort: status = 422
        default: status = 500
        }
        Self.logError("\(method) \(path) -> HTTP \(status): \(error.localizedDescription)")
        self.sendResponse(conn: conn, status: status, json: ["error": error.localizedDescription])
    }

    private func sendEncodable<T: Encodable>(conn: NWConnection, status: Int, value: T) {
        do {
            let payload = try Self.makeEncoder().encode(value)
            sendRaw(conn: conn, status: status, body: payload)
        } catch {
            sendResponse(conn: conn, status: 500, json: ["error": error.localizedDescription])
        }
    }

    private func sendResponse(conn: NWConnection, status: Int, json: [String: Any]) {
        let payload = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        sendRaw(conn: conn, status: status, body: payload)
    }

    private func sendRaw(conn: NWConnection, status: Int, body: Data) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 422: reason = "Unprocessable Entity"
        case 503: reason = "Service Unavailable"
        default: reason = "Internal Server Error"
        }
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var resp = Data(header.utf8)
        resp.append(body)
        conn.send(content: resp, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

// MARK: - Priority ANE Inference Scheduler

enum InferencePriority: Int, Comparable {
    case backfill = 1
    case live = 2
    case dictate = 3

    static func < (lhs: InferencePriority, rhs: InferencePriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Serializes ANE inference (Apple Silicon has a single Neural Engine; running 2 MOSS instances
/// concurrently yields ~1.02x throughput at 2x RAM) while enforcing strict priority ordering
/// (`dictate` > `live`/`embed` > `backfill`) and FIFO order within the same priority.
final class PriorityInferenceScheduler: @unchecked Sendable {
    private struct Item {
        let priority: InferencePriority
        let seq: UInt64
        let work: @Sendable () -> Void
    }

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pending: [Item] = []
    private var nextSeq: UInt64 = 0
    private var isDraining = false

    init(label: String) {
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    func enqueue(priority: InferencePriority, work: @escaping @Sendable () -> Void) {
        let shouldStartDrain: Bool
        lock.lock()
        nextSeq &+= 1
        pending.append(Item(priority: priority, seq: nextSeq, work: work))
        if !isDraining {
            isDraining = true
            shouldStartDrain = true
        } else {
            shouldStartDrain = false
        }
        lock.unlock()

        if shouldStartDrain {
            queue.async { [weak self] in
                self?.drainLoop()
            }
        }
    }

    private func drainLoop() {
        while true {
            let nextWork: (@Sendable () -> Void)?
            lock.lock()
            if pending.isEmpty {
                isDraining = false
                nextWork = nil
            } else {
                var bestIdx = 0
                for idx in 1..<pending.count {
                    let cand = pending[idx]
                    let best = pending[bestIdx]
                    if cand.priority > best.priority || (cand.priority == best.priority && cand.seq < best.seq) {
                        bestIdx = idx
                    }
                }
                nextWork = pending.remove(at: bestIdx).work
            }
            lock.unlock()

            guard let work = nextWork else { return }
            work()
        }
    }
}

// MARK: - Wire DTOs

private struct VADRequest: Decodable {
    let audioPath: String
    let threshold: Double?
    let minSpeechSec: Double?
    let minSilenceSec: Double?
    let analyzeAcoustic: Bool?
    let acousticEngine: String?
}

private struct VADWithAcousticResponse: Encodable {
    let durationSec: Double
    let speechSeconds: Double
    let intervals: [SpeechInterval]
    let hasSpeech: Bool
    let rmsDb: Double
    let snrDb: Double
    let engine: String
    let acoustic: AcousticAnalysisResult?

    init(vad: VADResult, acoustic: AcousticAnalysisResult?) {
        self.durationSec = vad.durationSec
        self.speechSeconds = vad.speechSeconds
        self.intervals = vad.intervals
        self.hasSpeech = vad.hasSpeech
        self.rmsDb = vad.rmsDb
        self.snrDb = vad.snrDb
        self.engine = vad.engine
        self.acoustic = acoustic
    }
}

private struct AcousticRequest: Decodable {
    let audioPath: String
    let engine: String?
}

private struct TranscribeWindowRequest: Decodable {
    let audioPaths: [String]
    let hotwords: [String]?
    let languageHint: String?
    let extractSpeakerEmbeddings: Bool?
    let allowBisectRetry: Bool?
    let lane: String?
}

private struct TranscribeWindowResponse: Encodable {
    let segments: [MOSSSegment]
    let speakerEmbeddings: [SpeakerClusterEmbedding]
    let rawText: String
    let durationSec: Double
    let encodeSec: Double
    let decodeSec: Double
    let totalSec: Double
    let generatedTokens: Int
    let possiblyTruncated: Bool
    let retriedWithBisection: Bool
    let acceleratorMask: Int32
}

private struct EmbedRequest: Decodable {
    let audioPath: String
    let startSec: Double?
    let endSec: Double?
    let applyVad: Bool?
    let minSeconds: Double?
}

private struct DictateRequest: Decodable {
    let audioPath: String
    let hotwords: [String]?
}

private struct DictateResponse: Encodable {
    let text: String
    let durationSec: Double
    let elapsedSec: Double
}

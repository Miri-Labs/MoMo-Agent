import Foundation
import Network

/// Native Apple `URLSessionWebSocketTask` outbound E2EE relay host for macOS.
/// Wire-compatible with `Deploy/relay/server.go`, `Deploy/relay/cloudflare/worker.js`, and `RelayTransport.swift`.
public actor NativeRelayHost {
    public struct Configuration: Sendable, Equatable {
        public let endpoint: URL, code: String, registrationKey: String, localPort: Int, allowInsecureLoopback: Bool

        public init(endpoint: URL, code: String, registrationKey: String = "", localPort: Int, allowInsecureLoopback: Bool = false) throws {
            try relayValidateEndpoint(endpoint, code: code, allowInsecureLoopback: allowInsecureLoopback)
            guard registrationKey.count <= 4096,
                  !registrationKey.unicodeScalars.contains(where: { $0.value < 32 }),
                  (1...65535).contains(localPort) else { throw RelayError.invalidConfiguration }
            self.endpoint = endpoint; self.code = code; self.registrationKey = registrationKey
            self.localPort = localPort; self.allowInsecureLoopback = allowInsecureLoopback
        }
    }

    public struct Snapshot: Sendable, Equatable {
        public let state: String, endpoint: String?, configuredEndpoint: String, error: String?
        public let reconnectCount: Int, connectedSince: Double?, activeRooms: Int
        public init(state: String, endpoint: String?, configuredEndpoint: String, error: String?, reconnectCount: Int, connectedSince: Double?, activeRooms: Int) {
            self.state = state; self.endpoint = endpoint; self.configuredEndpoint = configuredEndpoint
            self.error = error; self.reconnectCount = reconnectCount; self.connectedSince = connectedSince; self.activeRooms = activeRooms
        }
    }

    static let stabilityResetSeconds: Double = 30, initialRetryDelay: Double = 1, maxRetryDelay: Double = 60
    static let idleRoomSeconds: Double = 180, handshakeTimeoutSeconds: Double = 15, controlSendTimeoutSeconds: Double = 10
    static let pruneIntervalSeconds: Double = 5, pingIntervalSeconds: Double = 15, pingTimeoutSeconds: Double = 8
    static let maxRooms = 64, maxTasksPerRoom = 32
    static let maxPendingUploadsPerRoom = 8
    static let maxSingleFrameBodyBytes = 512 * 1024
    static let maxRequestBodyBytes = 8 * 1024 * 1024
    static let maxAttachmentRequestBodyBytes = 50 * 1024 * 1024
    static let maxRequestChunkBytes = 64 * 1024
    static let responseChunkSize = 32_768
    static let permanentCloseCodes: Set<Int> = [4000, 4002, 4003, 4401]
    static let allowedMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"]
    static let allowedRequestHeaders: Set<String> = [
        "authorization", "content-type", "accept", "last-event-id", "idempotency-key", "if-none-match",
        "range", "x-momo-chunk-meta", "x-momo-filename", "x-momo-device-kind", "x-momo-language",
        "x-momo-prefetch", "x-momo-connection-attempt",
        "x-momo-upload-sha256", "x-momo-upload-offset", "x-momo-upload-total",
    ]
    static let allowedResponseHeaders: Set<String> = [
        "content-type", "content-length", "retry-after", "cache-control", "etag", "accept-ranges", "content-range", "x-momo-chunk-recorded-at",
    ]

    static func maxRequestBodyBytes(method: String, path: String) -> Int {
        (method.uppercased() == "POST" && path == "/momo/v1/conversation/attachments") ? maxAttachmentRequestBodyBytes : maxRequestBodyBytes
    }

    static func isValidLocalPath(_ path: String) -> Bool {
        !path.isEmpty && path.count <= 8192 && path.hasPrefix("/") && !path.hasPrefix("//")
            && !path.contains("#") && !path.contains("\\") && !path.unicodeScalars.contains(where: { $0.value < 32 })
    }

    static func nextRetryDelay(currentDelay: Double, connectedDuration: Double) -> (sleep: Double, next: Double) {
        let base = connectedDuration >= stabilityResetSeconds ? initialRetryDelay : currentDelay
        return (base * Double.random(in: 0.75...1.25), min(base * 2.0, maxRetryDelay))
    }

    private struct OuterFrame: Codable, Sendable {
        var t: String, id: String? = nil, path: String? = nil, tokenHash: String? = nil
        var name: String? = nil, key: String? = nil, s: String? = nil, b: String? = nil
        var status: Int? = nil, headers: [String: String]? = nil, code: Int? = nil, message: String? = nil
    }

    private struct PendingUpload {
        let method: String, path: String, headers: [String: String], limit: Int
        var byteCount = 0, body = Data(), fileURL: URL? = nil, fileHandle: FileHandle? = nil
        mutating func cleanup() {
            try? fileHandle?.close(); fileHandle = nil
            if let url = fileURL { fileURL = nil; try? FileManager.default.removeItem(at: url) }
        }
    }

    private final class RoomState: @unchecked Sendable {
        var cipher: RelayResponderCipher, tasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
        var uploads: [String: PendingUpload] = [:], lastActiveAt = ContinuousClock.now, closed = false
        let createdAt = ContinuousClock.now, lock = RelayAsyncLock()
        init(code: String) { self.cipher = RelayResponderCipher(code: code) }
    }

    private final class ActiveConnection: @unchecked Sendable {
        let generation = UUID(), session: URLSession, socket: URLSessionWebSocketTask, delegate: RelayCloseDelegate
        let lock = RelayAsyncLock()
        var rooms: [String: RoomState] = [:], closed = false
        init(session: URLSession, socket: URLSessionWebSocketTask, delegate: RelayCloseDelegate) {
            self.session = session; self.socket = socket; self.delegate = delegate
        }
    }

    public let configuration: Configuration
    private let onStateChange: (@Sendable (Snapshot) -> Void)?
    private var loopback: LoopbackHTTPBridge?, snapshot: Snapshot
    private var runTask: Task<Void, Never>?, activeConn: ActiveConnection?
    private var wakePending = false, sleepWaiter: CheckedContinuation<Void, Never>?, stopped = true

    public init(configuration: Configuration, onStateChange: (@Sendable (Snapshot) -> Void)? = nil) {
        self.configuration = configuration; self.onStateChange = onStateChange
        self.snapshot = Snapshot(state: "stopped", endpoint: nil, configuredEndpoint: configuration.endpoint.absoluteString,
                                 error: nil, reconnectCount: 0, connectedSince: nil, activeRooms: 0)
    }

    public func currentSnapshot() -> Snapshot { snapshot }

    public func start() {
        guard runTask == nil else { return }
        stopped = false; wakePending = false
        if loopback == nil { loopback = LoopbackHTTPBridge() }
        emit(state: "starting", endpoint: nil, error: nil, reconnectCount: 0, connectedSince: nil, activeRooms: 0)
        runTask = Task { [weak self] in await self?.runLoop() }
    }

    public func stop() async {
        stopped = true; wakePending = false; resumeSleepWaiter()
        if let conn = activeConn { abort(conn) }
        let task = runTask; runTask = nil; task?.cancel(); await task?.value
        loopback?.invalidate(); loopback = nil
        emit(state: "stopped", endpoint: nil, error: nil, reconnectCount: snapshot.reconnectCount, connectedSince: nil, activeRooms: 0)
    }

    public func wake() {
        guard !stopped else { return }
        wakePending = true; resumeSleepWaiter()
        if let conn = activeConn { abort(conn) }
    }

    private func emit(state: String, endpoint: String?, error: String?, reconnectCount: Int, connectedSince: Double?, activeRooms: Int) {
        let next = Snapshot(state: state, endpoint: endpoint, configuredEndpoint: configuration.endpoint.absoluteString,
                            error: error, reconnectCount: reconnectCount, connectedSince: connectedSince, activeRooms: activeRooms)
        guard next != snapshot else { return }
        snapshot = next; onStateChange?(next)
    }

    private func setActiveRooms(_ n: Int) {
        emit(state: snapshot.state, endpoint: snapshot.endpoint, error: snapshot.error,
             reconnectCount: snapshot.reconnectCount, connectedSince: snapshot.connectedSince, activeRooms: n)
    }

    private func makeConnection(tokenHash: String) -> ActiveConnection {
        var comps = URLComponents(url: configuration.endpoint, resolvingAgainstBaseURL: false)!
        comps.scheme = configuration.endpoint.scheme == "https" ? "wss" : "ws"
        comps.path = "/agent"; comps.queryItems = [URLQueryItem(name: "th", value: tokenHash)]
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil; cfg.urlCache = nil; cfg.timeoutIntervalForRequest = Self.handshakeTimeoutSeconds
        let del = RelayCloseDelegate()
        let session = URLSession(configuration: cfg, delegate: del, delegateQueue: nil)
        let sock = session.webSocketTask(with: comps.url!); sock.maximumMessageSize = 1024 * 1024
        return ActiveConnection(session: session, socket: sock, delegate: del)
    }

    private func runLoop() async {
        defer { runTask = nil }
        let tokenHash = RelayResponderCipher.tokenHash(code: configuration.code)
        var delay = Self.initialRetryDelay

        while !Task.isCancelled && !stopped {
            wakePending = false
            var connectedAt: ContinuousClock.Instant?
            let conn = makeConnection(tokenHash: tokenHash); activeConn = conn
            var permanentError: String?

            do {
                conn.socket.resume()
                try await sendOuter(OuterFrame(t: "register", tokenHash: tokenHash, name: "MoMo Agent", key: configuration.registrationKey), on: conn)
                let regMsg: URLSessionWebSocketTask.Message = try await {
                    let deadline = Task { [weak self] in do { try await Task.sleep(for: .seconds(Self.handshakeTimeoutSeconds)) } catch { return }; await self?.abort(conn) }
                    defer { deadline.cancel() }
                    return try await conn.socket.receive()
                }()
                guard case .string(let text) = regMsg,
                      let reg = try? JSONDecoder().decode(OuterFrame.self, from: Data(text.utf8)),
                      reg.t == "registered" else {
                    permanentError = String(localized: "中继拒绝连接，请检查地址与注册密钥。")
                    throw RelayError.authentication
                }
                connectedAt = .now
                emit(state: "connected", endpoint: configuration.endpoint.absoluteString, error: nil,
                     reconnectCount: snapshot.reconnectCount, connectedSince: Date().timeIntervalSince1970, activeRooms: 0)
                try await serve(conn)
            } catch {
                if !stopped && !wakePending && permanentError == nil {
                    let closeCode = await conn.delegate.resolveCode(socket: conn.socket)
                    let httpStatus = (conn.socket.response as? HTTPURLResponse)?.statusCode
                    if Self.permanentCloseCodes.contains(closeCode) || httpStatus == 401 || httpStatus == 403 {
                        permanentError = connectedAt == nil
                            ? String(localized: "中继拒绝连接，请检查地址与注册密钥。")
                            : String(localized: "中继身份被替换或拒绝，请检查配置后重新连接。")
                    }
                }
            }

            await teardown(conn)
            if activeConn?.generation == conn.generation { activeConn = nil }
            if Task.isCancelled || stopped { return }
            if let permanentError {
                emit(state: "needs_setup", endpoint: nil, error: permanentError, reconnectCount: snapshot.reconnectCount, connectedSince: nil, activeRooms: 0)
                return
            }

            let dur = connectedAt.map { let d = $0.duration(to: .now); return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 } ?? 0
            let sleepSec: Double
            if wakePending { delay = Self.initialRetryDelay; sleepSec = 0.05 }
            else { let b = Self.nextRetryDelay(currentDelay: delay, connectedDuration: dur); sleepSec = b.sleep; delay = b.next }
            emit(state: "reconnecting", endpoint: configuration.endpoint.absoluteString,
                 error: String(localized: "中继连接中断，正在重试。"), reconnectCount: snapshot.reconnectCount + 1, connectedSince: nil, activeRooms: 0)
            await sleepInterruptible(seconds: sleepSec)
            if wakePending { delay = Self.initialRetryDelay }
        }
    }

    private func sleepInterruptible(seconds: Double) async {
        guard !stopped, !Task.isCancelled else { return }
        if wakePending { try? await Task.sleep(for: .milliseconds(50)); return }
        let timer = Task { [weak self] in do { try await Task.sleep(for: .seconds(seconds)) } catch { return }; await self?.resumeSleepWaiter() }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if self.stopped || self.wakePending || Task.isCancelled { c.resume() } else { self.sleepWaiter = c }
            }
        } onCancel: { Task { [weak self] in await self?.resumeSleepWaiter() } }
    }

    private func resumeSleepWaiter() { if let w = sleepWaiter { sleepWaiter = nil; w.resume() } }

    private func serve(_ conn: ActiveConnection) async throws {
        let pruneTask = Task { [weak self] in
            while !Task.isCancelled { do { try await Task.sleep(for: .seconds(Self.pruneIntervalSeconds)) } catch { return }; await self?.pruneRooms(on: conn) }
        }
        let pingTask = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(Self.pingIntervalSeconds)) } catch { return }
                guard let self else { return }
                if await relaySendWebSocketPing(socket: conn.socket, seconds: Self.pingTimeoutSeconds) { misses = 0 }
                else { misses += 1; if misses >= 2 { await self.abort(conn); return } }
            }
        }
        defer { pruneTask.cancel(); pingTask.cancel() }

        while !Task.isCancelled && !conn.closed {
            let msg = try await conn.socket.receive()
            guard !conn.closed, case .string(let text) = msg else { continue }
            guard let frame = try? JSONDecoder().decode(OuterFrame.self, from: Data(text.utf8)) else { throw RelayError.protocolFailure }
            guard let roomID = frame.id, !roomID.isEmpty, roomID.count <= 128 else { continue }
            switch frame.t {
            case "wopen":
                if frame.path != "/__alma_e2e__" || conn.rooms[roomID] != nil || conn.rooms.count >= Self.maxRooms {
                    try await sendOuter(OuterFrame(t: "werr", id: roomID, message: "E2E required"), on: conn); continue
                }
                conn.rooms[roomID] = RoomState(code: configuration.code); setActiveRooms(conn.rooms.count)
                try await sendOuter(OuterFrame(t: "wopened", id: roomID), on: conn)
            case "wclose": await closeRoom(roomID, on: conn)
            case "hreq":
                try await sendOuter(OuterFrame(t: "hres", id: roomID, status: 403, headers: [:]), on: conn)
                try await sendOuter(OuterFrame(t: "hend", id: roomID), on: conn)
            case "wmsg":
                guard let room = conn.rooms[roomID] else { continue }
                room.lastActiveAt = .now
                do {
                    if let s = frame.s, !s.isEmpty {
                        guard s.utf8.count <= 2048 else { throw RelayError.protocolFailure }
                        if let reply = try room.cipher.handshake(try JSONDecoder().decode(RelayFrame.self, from: Data(s.utf8))) {
                            try await sendOuter(OuterFrame(t: "wmsg", id: roomID, s: String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)), on: conn)
                        }
                    } else if let b = frame.b, !b.isEmpty, let wire = Data(base64Encoded: b) {
                        let inner = try room.cipher.open(wire)
                        guard let reqID = inner.id, !reqID.isEmpty, reqID.count <= 128 else { throw RelayError.protocolFailure }
                        try handleInner(inner, reqID: reqID, roomID: roomID, room: room, on: conn)
                    } else { throw RelayError.protocolFailure }
                } catch {
                    await closeRoom(roomID, on: conn)
                    try? await sendOuter(OuterFrame(t: "wclose", id: roomID, code: 1008), on: conn)
                }
            default: continue
            }
        }
    }

    private func handleInner(_ inner: RelayFrame, reqID: String, roomID: String, room: RoomState, on conn: ActiveConnection) throws {
        switch inner.t {
        case "hcancel":
            if var u = room.uploads.removeValue(forKey: reqID) { u.cleanup() }
            room.tasks.removeValue(forKey: reqID)?.task.cancel()
        case "hreq":
            guard room.tasks[reqID] == nil, room.uploads[reqID] == nil, room.tasks.count < Self.maxTasksPerRoom else { throw RelayError.protocolFailure }
            var body = Data()
            if let enc = inner.b, !enc.isEmpty {
                guard let dec = Data(base64Encoded: enc), dec.count <= Self.maxSingleFrameBodyBytes else { throw RelayError.requestTooLarge }
                body = dec
            }
            spawnForward(reqID: reqID, method: inner.method ?? "GET", path: inner.path ?? "", headers: inner.headers ?? [:],
                         body: body, fileURL: nil, byteCount: body.count, roomID: roomID, room: room, on: conn)
        case "hreq_start":
            guard room.tasks[reqID] == nil, room.uploads[reqID] == nil,
                  room.uploads.count < Self.maxPendingUploadsPerRoom, room.tasks.count < Self.maxTasksPerRoom,
                  let method = inner.method, let path = inner.path else { throw RelayError.protocolFailure }
            let limit = Self.maxRequestBodyBytes(method: method, path: path)
            var u = PendingUpload(method: method, path: path, headers: inner.headers ?? [:], limit: limit)
            if limit > Self.maxRequestBodyBytes {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("momo-relay-\(UUID().uuidString.lowercased()).bin")
                guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                      let fh = try? FileHandle(forWritingTo: url) else { try? FileManager.default.removeItem(at: url); throw RelayError.unavailable }
                u.fileURL = url; u.fileHandle = fh
            }
            room.uploads[reqID] = u
        case "hreq_chunk":
            guard var u = room.uploads[reqID], let enc = inner.b, let raw = Data(base64Encoded: enc),
                  raw.count <= Self.maxRequestChunkBytes, u.byteCount + raw.count <= u.limit else { throw RelayError.requestTooLarge }
            u.byteCount += raw.count
            if let fh = u.fileHandle { try fh.write(contentsOf: raw) } else { u.body.append(raw) }
            room.uploads[reqID] = u
        case "hreq_end":
            guard var u = room.uploads.removeValue(forKey: reqID) else { throw RelayError.protocolFailure }
            guard room.tasks[reqID] == nil, room.tasks.count < Self.maxTasksPerRoom else { u.cleanup(); throw RelayError.protocolFailure }
            try? u.fileHandle?.close(); u.fileHandle = nil
            spawnForward(reqID: reqID, method: u.method, path: u.path, headers: u.headers,
                         body: u.body, fileURL: u.fileURL, byteCount: u.byteCount, roomID: roomID, room: room, on: conn)
        default: throw RelayError.protocolFailure
        }
    }

    private func spawnForward(reqID: String, method: String, path: String, headers: [String: String],
                              body: Data, fileURL: URL?, byteCount: Int, roomID: String, room: RoomState, on conn: ActiveConnection) {
        let token = UUID()
        room.tasks[reqID] = (token, Task { [weak self] in
            defer { if let fileURL { try? FileManager.default.removeItem(at: fileURL) } }
            guard let self else { return }
            await self.forward(reqID: reqID, method: method, path: path, headers: headers, body: body, fileURL: fileURL, byteCount: byteCount, roomID: roomID, room: room, on: conn)
            await self.finishTask(reqID: reqID, token: token, roomID: roomID, on: conn)
        })
    }

    private func finishTask(reqID: String, token: UUID, roomID: String, on conn: ActiveConnection) {
        guard let room = conn.rooms[roomID] else { return }
        if room.tasks[reqID]?.token == token { room.tasks.removeValue(forKey: reqID) }
        room.lastActiveAt = .now
    }

    private func forward(reqID: String, method: String, path: String, headers: [String: String],
                         body: Data, fileURL: URL?, byteCount: Int, roomID: String, room: RoomState, on conn: ActiveConnection) async {
        do {
            let m = method.uppercased()
            guard Self.allowedMethods.contains(m), Self.isValidLocalPath(path),
                  byteCount <= Self.maxRequestBodyBytes(method: m, path: path),
                  let url = URL(string: "http://127.0.0.1:\(configuration.localPort)\(path)"),
                  url.host == "127.0.0.1", url.port == configuration.localPort, let bridge = loopback else { throw RelayError.protocolFailure }
            var req = URLRequest(url: url)
            req.httpMethod = m
            req.timeoutInterval = (path == "/momo/v1/conversation/attachments" || path.hasPrefix("/momo/v1/conversation/attachments/")) ? 300 : 125
            for (k, v) in headers where Self.allowedRequestHeaders.contains(k.lowercased()) && !v.unicodeScalars.contains(where: { $0.value < 32 }) {
                req.setValue(v, forHTTPHeaderField: k)
            }
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if let fileURL {
                guard let stream = InputStream(url: fileURL) else { throw RelayError.unavailable }
                req.httpBodyStream = stream; req.setValue(String(byteCount), forHTTPHeaderField: "Content-Length")
            } else if !body.isEmpty || ["POST", "PUT", "PATCH"].contains(m) { req.httpBody = body }

            let highPriority = !TransportPriorityGate.isDeferrableBackgroundRequest(req)
            let stream = try await bridge.open(req)
            defer { stream.cancel() }
            try Task.checkCancellation()
            try await sendSealed(RelayFrame(t: "hres", id: reqID, headers: stream.headers, status: stream.status), roomID: roomID, room: room, on: conn, highPriority: highPriority)
            for try await chunk in stream.chunks {
                try Task.checkCancellation()
                try await sendSealed(RelayFrame(t: "hchunk", id: reqID, b: chunk.base64EncodedString()), roomID: roomID, room: room, on: conn, highPriority: highPriority)
            }
            try Task.checkCancellation()
            try await sendSealed(RelayFrame(t: "hend", id: reqID), roomID: roomID, room: room, on: conn, highPriority: highPriority)
        } catch is CancellationError { return }
        catch { try? await sendSealed(RelayFrame(t: "herr", id: reqID, message: "Request failed"), roomID: roomID, room: room, on: conn) }
    }

    private func sendSealed(_ frame: RelayFrame, roomID: String, room: RoomState, on conn: ActiveConnection, highPriority: Bool = true) async throws {
        await room.lock.acquire(highPriority: highPriority); defer { room.lock.release() }
        guard !room.closed, !conn.closed else { throw CancellationError() }
        let wire = try room.cipher.seal(frame)
        try await sendOuter(OuterFrame(t: "wmsg", id: roomID, b: wire.base64EncodedString()), on: conn, highPriority: highPriority)
        room.lastActiveAt = .now
    }

    private func sendOuter(_ frame: OuterFrame, on conn: ActiveConnection, highPriority: Bool = true) async throws {
        await conn.lock.acquire(highPriority: highPriority); defer { conn.lock.release() }
        guard !conn.closed else { throw CancellationError() }
        let text = String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)
        let deadline = Task { [weak self] in do { try await Task.sleep(for: .seconds(Self.controlSendTimeoutSeconds)) } catch { return }; await self?.abort(conn) }
        defer { deadline.cancel() }
        do { try await conn.socket.send(.string(text)) } catch { abort(conn); throw error }
    }

    private func pruneRooms(on conn: ActiveConnection) async {
        guard !conn.closed else { return }
        let now = ContinuousClock.now
        for (id, r) in Array(conn.rooms) {
            let unready = !r.cipher.isReady && r.createdAt.duration(to: now) > .seconds(Self.handshakeTimeoutSeconds)
            let idle = r.cipher.isReady && r.tasks.isEmpty && r.uploads.isEmpty && r.lastActiveAt.duration(to: now) > .seconds(Self.idleRoomSeconds)
            if unready || idle {
                await closeRoom(id, on: conn)
                do { try await sendOuter(OuterFrame(t: "wclose", id: id, code: unready ? 1008 : 1000), on: conn) }
                catch { abort(conn); return }
            }
        }
    }

    private func closeRoom(_ id: String, on conn: ActiveConnection) async {
        guard let r = conn.rooms.removeValue(forKey: id) else { return }
        r.closed = true; r.lock.drain()
        for var u in r.uploads.values { u.cleanup() }; r.uploads.removeAll()
        let tasks = Array(r.tasks.values); r.tasks.removeAll()
        for e in tasks { e.task.cancel() }; for e in tasks { await e.task.value }
        setActiveRooms(conn.rooms.count)
    }

    private func abort(_ conn: ActiveConnection) {
        guard !conn.closed else { return }
        conn.closed = true; conn.lock.drain()
        conn.socket.cancel(with: .goingAway, reason: nil); conn.session.invalidateAndCancel()
    }

    private func teardown(_ conn: ActiveConnection) async {
        abort(conn)
        for id in Array(conn.rooms.keys) { await closeRoom(id, on: conn) }
        setActiveRooms(0)
    }
}

private final class RelayCloseDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var code: Int?, finished = false, waiters: [CheckedContinuation<Int?, Never>] = []

    func resolveCode(socket: URLSessionWebSocketTask) async -> Int {
        if let c = lock.withLock({ code }) { return c }
        if socket.closeCode.rawValue != 0 { return socket.closeCode.rawValue }
        let timer = Task { [weak self] in do { try await Task.sleep(for: .milliseconds(250)) } catch { return }; self?.finish(nil) }
        defer { timer.cancel() }
        let awaited = await withCheckedContinuation { (c: CheckedContinuation<Int?, Never>) in
            let immediate: (Bool, Int?) = lock.withLock {
                if let code { return (true, code) }; if finished { return (true, nil) }
                waiters.append(c); return (false, nil)
            }
            if immediate.0 { c.resume(returning: immediate.1) }
        }
        return awaited ?? socket.closeCode.rawValue
    }

    private func finish(_ c: Int?) {
        let (list, resolved): ([CheckedContinuation<Int?, Never>], Int?) = lock.withLock {
            if let c { code = c }; finished = true
            let w = waiters; waiters.removeAll(); return (w, code)
        }
        for w in list { w.resume(returning: resolved) }
    }

    func urlSession(_ s: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { finish(closeCode.rawValue) }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { let r = (task as? URLSessionWebSocketTask)?.closeCode.rawValue ?? 0; finish(r != 0 ? r : nil) }
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Proxy-bypassing loopback HTTP/SSE streamer (`127.0.0.1`) with explicit suspend/resume backpressure.
private final class LoopbackHTTPBridge: Sendable {
    struct Stream: Sendable { let status: Int, headers: [String: String], chunks: AsyncThrowingStream<Data, Error>, cancel: @Sendable () -> Void }

    private final class Entry: @unchecked Sendable {
        let task: URLSessionDataTask
        var head: CheckedContinuation<Stream, Error>?, pull: CheckedContinuation<Data?, Error>?
        var queue: [Data] = [], bytes = 0, suspended = false, eof = false, error: Error?, done = false
        init(_ task: URLSessionDataTask) { self.task = task }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Int: Entry] = [:]

        func preRegister(_ task: URLSessionDataTask) {
            let id = task.taskIdentifier
            lock.withLock { entries[id] = Entry(task) }
        }

        func attachHeaderAndStart(_ task: URLSessionDataTask, head: CheckedContinuation<Stream, Error>) {
            let id = task.taskIdentifier
            let shouldStart = lock.withLock { () -> Bool in
                guard let e = entries[id], !e.done else { return false }
                e.head = head
                return true
            }
            if shouldStart { task.resume() } else { task.cancel(); head.resume(throwing: CancellationError()) }
        }

        func next(_ id: Int) async throws -> Data? {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data?, Error>) in
                    var res: Result<Data?, Error>?, resumeTask: URLSessionDataTask?
                    lock.withLock {
                        guard let e = entries[id] else { res = Task.isCancelled ? .failure(CancellationError()) : .success(nil); return }
                        if !e.queue.isEmpty {
                            let d = e.queue.removeFirst(); e.bytes -= d.count
                            if e.suspended && e.bytes <= 65_536 && e.queue.count <= 4 && !e.done && !e.eof { e.suspended = false; resumeTask = e.task }
                            res = .success(d)
                        } else if let err = e.error { entries.removeValue(forKey: id); res = .failure(err) }
                        else if e.eof || e.done { entries.removeValue(forKey: id); res = .success(nil) }
                        else { e.pull = c }
                    }
                    resumeTask?.resume()
                    if let res { c.resume(with: res) }
                }
            } onCancel: { self.cancel(id) }
        }

        func cancel(_ id: Int) {
            let (t, h, p): (URLSessionDataTask?, CheckedContinuation<Stream, Error>?, CheckedContinuation<Data?, Error>?) = lock.withLock {
                guard let e = entries.removeValue(forKey: id) else { return (nil, nil, nil) }
                e.done = true; e.error = CancellationError(); e.queue.removeAll(); e.bytes = 0
                defer { e.head = nil; e.pull = nil }; return (e.task, e.head, e.pull)
            }
            t?.cancel(); h?.resume(throwing: CancellationError()); p?.resume(throwing: CancellationError())
        }

        func cancelAll() { for id in lock.withLock({ Array(entries.keys) }) { cancel(id) } }

        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let id = dataTask.taskIdentifier
            guard let http = response as? HTTPURLResponse,
                  let head: CheckedContinuation<Stream, Error> = lock.withLock({
                      guard let e = entries[id], !e.done, let h = e.head else { return nil }; e.head = nil; return h
                  }) else { completionHandler(.cancel); return }
            let headers = http.allHeaderFields.reduce(into: [String: String]()) { acc, pair in
                let k = String(describing: pair.key).lowercased()
                if NativeRelayHost.allowedResponseHeaders.contains(k) { acc[k] = String(describing: pair.value) }
            }
            head.resume(returning: Stream(status: http.statusCode, headers: headers,
                                          chunks: AsyncThrowingStream { [weak self] in try await self?.next(id) },
                                          cancel: { [weak self] in self?.cancel(id) }))
            completionHandler(.allow)
        }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            let id = dataTask.taskIdentifier
            var slices: [Data] = [], off = data.startIndex
            while off < data.endIndex {
                let end = data.index(off, offsetBy: NativeRelayHost.responseChunkSize, limitedBy: data.endIndex) ?? data.endIndex
                slices.append(Data(data[off..<end])); off = end
            }
            var now: (CheckedContinuation<Data?, Error>, Data)?, suspend = false
            lock.withLock {
                guard let e = entries[id], !e.done else { return }
                var idx = 0
                if let p = e.pull, !slices.isEmpty { e.pull = nil; now = (p, slices[0]); idx = 1 }
                for s in slices[idx...] { e.queue.append(s); e.bytes += s.count }
                if !e.suspended && (e.bytes >= 262_144 || e.queue.count >= 16) { e.suspended = true; suspend = true }
            }
            if suspend { dataTask.suspend() }
            if let (p, d) = now { p.resume(returning: d) }
        }

        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let id = task.taskIdentifier
            let err: Error? = ((error as? URLError)?.code == .cancelled) ? CancellationError() : error
            let (h, p): (CheckedContinuation<Stream, Error>?, CheckedContinuation<Data?, Error>?) = lock.withLock {
                guard let e = entries[id] else { return (nil, nil) }
                e.eof = true; if let err { e.error = err }
                if let h = e.head { e.head = nil; e.done = true; entries.removeValue(forKey: id); return (h, nil) }
                if let p = e.pull { e.pull = nil; if e.queue.isEmpty { entries.removeValue(forKey: id) }; return (nil, p) }
                return (nil, nil)
            }
            h?.resume(throwing: err ?? RelayError.unavailable)
            if let p { if let err { p.resume(throwing: err) } else { p.resume(returning: nil) } }
        }
    }

    private let delegate = Delegate(), session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]; cfg.proxyConfigurations = []; cfg.urlCache = nil
        cfg.httpCookieStorage = nil; cfg.urlCredentialStorage = nil; cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 0; cfg.httpMaximumConnectionsPerHost = 64
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    func open(_ request: URLRequest) async throws -> Stream {
        try Task.checkCancellation()
        let task = session.dataTask(with: request), id = task.taskIdentifier, del = delegate
        del.preRegister(task)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                if Task.isCancelled { del.cancel(id); c.resume(throwing: CancellationError()) }
                else { del.attachHeaderAndStart(task, head: c) }
            }
        } onCancel: { del.cancel(id) }
    }

    func invalidate() { delegate.cancelAll(); session.invalidateAndCancel() }
}

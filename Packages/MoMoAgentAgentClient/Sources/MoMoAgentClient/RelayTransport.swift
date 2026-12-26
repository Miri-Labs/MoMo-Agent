import Foundation

/// Exclusive encrypted transport backed by a persistent multiplexed E2E WebSocket session.
/// A relay failure must never send credentials via plain HTTPS.
public struct RelayTransport: AgentTransport, Sendable {
    public static let maxRequestBodyBytes = 8 * 1024 * 1024
    public static let maxAttachmentRequestBodyBytes = 50 * 1024 * 1024
    static let singleFrameBodyLimit = 256 * 1024
    static let requestChunkSize = 48 * 1024

    static func maxRequestBodyBytes(for request: URLRequest) -> Int {
        ((request.httpMethod ?? "GET").uppercased() == "POST" && request.url?.path == "/momo/v1/conversation/attachments")
            ? maxAttachmentRequestBodyBytes : maxRequestBodyBytes
    }

    public var requiresExclusiveRouting: Bool { true }
    private let endpoint: URL
    private let code: String
    private let pool: RelaySessionPool
    private let priorityGate: TransportPriorityGate?

    public init(endpoint: URL, code: String, priorityGate: TransportPriorityGate? = nil) throws {
        try self.init(endpoint: endpoint, code: code, allowInsecureLoopback: false, priorityGate: priorityGate)
    }

    init(endpoint: URL, code: String, allowInsecureLoopback: Bool, priorityGate: TransportPriorityGate? = nil) throws {
        let loopback = allowInsecureLoopback && endpoint.scheme == "http" && endpoint.host == "127.0.0.1"
        guard endpoint.scheme == "https" || loopback, endpoint.host != nil,
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              endpoint.path.isEmpty || endpoint.path == "/",
              code.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
              Data(relayBase64URL: code)?.count == 32 else { throw RelayError.invalidConfiguration }
        self.endpoint = endpoint; self.code = code
        self.pool = RelaySessionPool(endpoint: endpoint, code: code)
        self.priorityGate = priorityGate
    }

    public func open(_ request: URLRequest) async throws -> AgentByteStream? {
        try validateRequest(request)
        if let priorityGate {
            if TransportPriorityGate.isDeferrableBackgroundRequest(request) {
                try await priorityGate.waitForBackgroundSlot()
            } else if TransportPriorityGate.isCriticalChatRequest(request) {
                await priorityGate.beginCriticalRequest()
                do {
                    let stream = try await pool.open(request)
                    await priorityGate.endCriticalRequest()
                    return stream
                } catch {
                    await priorityGate.endCriticalRequest()
                    throw error
                }
            }
        }
        return try await pool.open(request)
    }

    public func suspend() async { await pool.suspend() }
    public func resetConnection() async { await pool.suspend() }

    /// Synchronously marks the existing WebSocket as potentially stale so the very next
    /// request atomically fences any active or connecting socket with zero Task-ordering races.
    public func markNeedsReset() { pool.markNeedsReset() }

    public func handleNetworkPathChange(shouldReset: Bool) async {
        if shouldReset { await pool.suspend() }
    }

    var hasWarmSession: Bool { get async { await pool.hasWarmSession } }

    private func validateRequest(_ request: URLRequest) throws {
        guard let url = request.url, url.scheme == endpoint.scheme, url.host == endpoint.host,
              url.port == endpoint.port, url.user == nil, url.password == nil, url.fragment == nil,
              request.httpBodyStream == nil else { throw RelayError.invalidConfiguration }
        guard (request.httpBody?.count ?? 0) <= Self.maxRequestBodyBytes(for: request) else {
            throw RelayError.requestTooLarge
        }
    }

    struct LazyRequestFrames: Sequence, IteratorProtocol, Sendable {
        private let id: String, method: String, path: String, headers: [String: String], body: Data?
        private var stage = 0, offset: Data.Index

        init(request: URLRequest, id: String) {
            let url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            self.id = id; self.method = request.httpMethod ?? "GET"
            self.path = url.percentEncodedPath + (url.percentEncodedQuery.map { "?" + $0 } ?? "")
            self.headers = request.allHTTPHeaderFields ?? [:]
            self.body = request.httpBody; self.offset = request.httpBody?.startIndex ?? 0
        }

        mutating func next() -> RelayFrame? {
            if let body, body.count > RelayTransport.singleFrameBodyLimit {
                switch stage {
                case 0:
                    stage = 1; return RelayFrame(t: "hreq_start", id: id, method: method, path: path, headers: headers)
                case 1:
                    if offset < body.endIndex {
                        let end = body.index(offset, offsetBy: RelayTransport.requestChunkSize, limitedBy: body.endIndex) ?? body.endIndex
                        defer { offset = end }
                        return RelayFrame(t: "hreq_chunk", id: id, b: body[offset..<end].base64EncodedString())
                    }
                    stage = 2; return RelayFrame(t: "hreq_end", id: id)
                default: return nil
                }
            }
            guard stage == 0 else { return nil }
            stage = 2
            return RelayFrame(t: "hreq", id: id, method: method, path: path, headers: headers, b: body?.base64EncodedString())
        }
    }

    static func lazyRequestFrames(for request: URLRequest, id: String) -> LazyRequestFrames { LazyRequestFrames(request: request, id: id) }
    static func buildRequestFrames(for request: URLRequest, id: String) -> [RelayFrame] { Array(LazyRequestFrames(request: request, id: id)) }
}

/// Traffic-aware 2-strike WebSocket liveness policy.
struct RelayPingPolicy: Sendable, Equatable {
    let intervalSeconds: Double, quickRetrySeconds: Double, pingTimeoutSeconds: Double
    let maxConsecutiveMisses: Int, trafficSuppressRatio: Double

    static let `default` = RelayPingPolicy(intervalSeconds: 20, quickRetrySeconds: 3, pingTimeoutSeconds: 8, maxConsecutiveMisses: 2, trafficSuppressRatio: 0.75)
    var trafficFreshWindow: Duration { .seconds(intervalSeconds * trafficSuppressRatio) }

    enum PingAction: Sendable, Equatable { case skipDueToRecentTraffic, sendPing }
    enum MissOutcome: Sendable, Equatable { case retryQuickly(after: Duration), fenceSession }

    func action(lastInboundAt: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> PingAction {
        lastInboundAt.duration(to: now) < trafficFreshWindow ? .skipDueToRecentTraffic : .sendPing
    }

    func evaluateMiss(consecutiveMisses: inout Int, lastInboundAt: ContinuousClock.Instant, pingStartedAt: ContinuousClock.Instant) -> MissOutcome {
        if lastInboundAt > pingStartedAt { consecutiveMisses = 0; return .retryQuickly(after: .seconds(intervalSeconds)) }
        consecutiveMisses += 1
        return consecutiveMisses >= maxConsecutiveMisses ? .fenceSession : .retryQuickly(after: .seconds(quickRetrySeconds))
    }
}

private actor RelaySessionPool {
    private static let maxConcurrentStreams = 24
    private static let handshakeTimeoutSeconds: Double = 15
    private static let idleCloseSeconds: Double = 90

    private final class PendingRequest {
        var header: CheckedContinuation<AgentByteStream, Error>?
        let stream: AsyncThrowingStream<Data, Error>
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
        var receivedHead = false, sentAnyFrame = false
        var senderTask: Task<Void, Never>?, headerDeadline: Task<Void, Never>?, idleDeadline: Task<Void, Never>?
        init() { (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(1792)) }
    }

    private final class ActiveSession: @unchecked Sendable {
        let generation = UUID(), session: URLSession, socket: URLSessionWebSocketTask
        var cipher: RelayCipher, pending: [String: PendingRequest] = [:]
        var readerTask: Task<Void, Never>?, pingTask: Task<Void, Never>?, idleTimer: Task<Void, Never>?
        var lastInboundAt = ContinuousClock.now, consecutivePingMisses = 0
        var sending = false, sendWaiters: [CheckedContinuation<Void, Never>] = [], fenced = false
        var slotWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []
        init(session: URLSession, socket: URLSessionWebSocketTask, cipher: RelayCipher) {
            self.session = session; self.socket = socket; self.cipher = cipher
        }
    }

    private final class ResetSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var version: UInt64 = 0
        func mark() { lock.withLock { version &+= 1 } }
        func current() -> UInt64 { lock.withLock { version } }
    }

    private let endpoint: URL, code: String
    private let resetSignal = ResetSignal()
    private var appliedResetVersion: UInt64 = 0
    private var active: ActiveSession?
    private var connecting: Task<Void, Never>?, connectingID: UUID?
    private var connectWaiters: [UUID: CheckedContinuation<ActiveSession, Error>] = [:]
    private var poolGeneration: UInt64 = 0

    init(endpoint: URL, code: String) { self.endpoint = endpoint; self.code = code }

    var hasWarmSession: Bool { active.map { !$0.fenced } ?? false }

    nonisolated func markNeedsReset() { resetSignal.mark() }

    func suspend() {
        appliedResetVersion = resetSignal.current()
        poolGeneration &+= 1
        connecting?.cancel(); connecting = nil; connectingID = nil
        resumeAllConnectWaiters(with: .failure(CancellationError()))
        if let current = active { fence(current, error: CancellationError()) }
    }

    private func resumeAllConnectWaiters(with result: Result<ActiveSession, Error>) {
        guard !connectWaiters.isEmpty else { return }
        let waiters = Array(connectWaiters.values); connectWaiters.removeAll()
        for waiter in waiters { waiter.resume(with: result) }
    }

    private func cancelConnectWaiter(_ id: UUID) {
        connectWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    func open(_ request: URLRequest) async throws -> AgentByteStream {
        try Task.checkCancellation()
        let desiredReset = resetSignal.current()
        if desiredReset != appliedResetVersion {
            // Fence both active sessions AND any hung pre-background connecting handshake.
            suspend()
            appliedResetVersion = desiredReset
        }
        let method = (request.httpMethod ?? "GET").uppercased()
        let canRetryFresh = ["GET", "HEAD"].contains(method) || request.value(forHTTPHeaderField: "Idempotency-Key") != nil
        let handshakeTimeout = request.timeoutInterval > 0
            ? min(max(request.timeoutInterval, 2), Self.handshakeTimeoutSeconds)
            : Self.handshakeTimeoutSeconds
        let usedExisting = active != nil
        var attempted: ActiveSession?
        do {
            let conn = try await ensureSession(handshakeTimeout: handshakeTimeout)
            attempted = conn
            return try await dispatch(request, on: conn)
        } catch {
            guard usedExisting, canRetryFresh, !Task.isCancelled,
                  (error as? RelayError) != .authentication, (error as? RelayError) != .invalidConfiguration else { throw error }
            if let failed = attempted, !failed.fenced,
               (error as? URLError)?.code == .timedOut || AgentTransportFailure.isSocketOrLinkFailure(error) || (error as? RelayError) == .unavailable {
                fence(failed, error: error)
            }
            let fresh = try await ensureSession(handshakeTimeout: handshakeTimeout)
            return try await dispatch(request, on: fresh)
        }
    }

    private func ensureSession(handshakeTimeout: Double = handshakeTimeoutSeconds) async throws -> ActiveSession {
        try Task.checkCancellation()
        if let current = active, !current.fenced { current.idleTimer?.cancel(); current.idleTimer = nil; return current }
        let expectedGen = poolGeneration
        if connecting == nil {
            let cid = UUID(); connectingID = cid
            connecting = Task {
                do { self.completeConnecting(expectedGeneration: expectedGen, connectID: cid, result: .success(try await self.establishSession(timeout: handshakeTimeout))) }
                catch { self.completeConnecting(expectedGeneration: expectedGen, connectID: cid, result: .failure(error)) }
            }
        }
        let wid = UUID()
        let established = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ActiveSession, Error>) in
                if Task.isCancelled || self.poolGeneration != expectedGen { cont.resume(throwing: CancellationError()); return }
                if let current = self.active, !current.fenced { current.idleTimer?.cancel(); current.idleTimer = nil; cont.resume(returning: current); return }
                guard self.connecting != nil else { cont.resume(throwing: CancellationError()); return }
                self.connectWaiters[wid] = cont
            }
        } onCancel: { Task { await self.cancelConnectWaiter(wid) } }
        try Task.checkCancellation()
        guard poolGeneration == expectedGen, !established.fenced else { throw CancellationError() }
        return established
    }

    private func completeConnecting(expectedGeneration: UInt64, connectID: UUID, result: Result<ActiveSession, Error>) {
        guard poolGeneration == expectedGeneration, connectingID == connectID else {
            if case .success(let s) = result { fence(s, error: CancellationError()) }
            return
        }
        connecting = nil; connectingID = nil
        switch result {
        case .success(let s):
            if let existing = active, existing !== s { fence(existing, error: CancellationError()) }
            active = s
            let gen = s.generation
            s.readerTask = Task { [weak self] in await self?.readLoop(conn: s, generation: gen) }
            s.pingTask = Task { [weak self] in await self?.pingLoop(conn: s, generation: gen) }
            resumeAllConnectWaiters(with: .success(s))
        case .failure(let error):
            resumeAllConnectWaiters(with: .failure(error))
        }
    }

    private func makeWebSocket() -> (URLSession, URLSessionWebSocketTask) {
        var comps = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        comps.scheme = endpoint.scheme == "https" ? "wss" : "ws"
        comps.path = "/c/\(RelayCipher.routingToken(code: code))/__alma_e2e__"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = Self.handshakeTimeoutSeconds; cfg.httpCookieStorage = nil; cfg.urlCache = nil
        let session = URLSession(configuration: cfg, delegate: NoRedirects.shared, delegateQueue: nil)
        let socket = session.webSocketTask(with: comps.url!)
        socket.maximumMessageSize = 1024 * 1024
        return (session, socket)
    }

    private func establishSession(timeout: Double = handshakeTimeoutSeconds) async throws -> ActiveSession {
        try Task.checkCancellation()
        let (session, socket) = makeWebSocket()
        var cipher = RelayCipher(code: code)
        let deadline = Task {
            try await Task.sleep(for: .seconds(timeout))
            socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel()
        }
        defer { deadline.cancel() }
        do {
            return try await withTaskCancellationHandler {
                socket.resume()
                try await socket.send(.string(String(decoding: JSONEncoder().encode(cipher.hello()), as: UTF8.self)))
                guard case .string(let hello) = try await socket.receive(), hello.utf8.count <= 2048 else { throw RelayError.authentication }
                let confirm = try cipher.accept(JSONDecoder().decode(RelayFrame.self, from: Data(hello.utf8)))
                try await socket.send(.string(String(decoding: JSONEncoder().encode(confirm), as: UTF8.self)))
                return ActiveSession(session: session, socket: socket, cipher: cipher)
            } onCancel: {
                deadline.cancel(); socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel()
            }
        } catch {
            socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel()
            throw error
        }
    }

    @discardableResult
    private func sendSealed(_ frame: RelayFrame, on conn: ActiveSession, requirePendingID: String? = nil) async throws -> Bool {
        while conn.sending { await withCheckedContinuation { conn.sendWaiters.append($0) } }
        conn.sending = true
        defer { conn.sending = false; if !conn.sendWaiters.isEmpty { conn.sendWaiters.removeFirst().resume() } }
        guard !conn.fenced else { throw RelayError.unavailable }
        if let reqID = requirePendingID {
            guard let item = conn.pending[reqID] else { return false }
            item.sentAnyFrame = true
        }
        try await conn.socket.send(.data(try conn.cipher.seal(frame)))
        return true
    }

    private func acquireStreamSlot(on conn: ActiveSession) async throws {
        while conn.pending.count >= Self.maxConcurrentStreams {
            guard !conn.fenced else { throw RelayError.unavailable }
            try Task.checkCancellation()
            let wid = UUID()
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        if Task.isCancelled { cont.resume(throwing: CancellationError()); return }
                        if conn.fenced { cont.resume(throwing: RelayError.unavailable); return }
                        if conn.pending.count < Self.maxConcurrentStreams { cont.resume(); return }
                        conn.slotWaiters.append((wid, cont))
                    }
                } onCancel: {
                    Task { await self.cancelSlotWaiter(wid, on: conn) }
                }
                if Task.isCancelled {
                    // Hand off the slot we were just woken for to the next queued waiter.
                    wakeNextSlotWaiter(on: conn)
                    throw CancellationError()
                }
            } catch {
                wakeNextSlotWaiter(on: conn)
                throw error
            }
        }
    }

    private func cancelSlotWaiter(_ id: UUID, on conn: ActiveSession) {
        if let idx = conn.slotWaiters.firstIndex(where: { $0.id == id }) {
            let entry = conn.slotWaiters.remove(at: idx)
            entry.cont.resume(throwing: CancellationError())
        }
    }

    private func wakeNextSlotWaiter(on conn: ActiveSession) {
        guard !conn.fenced, conn.pending.count < Self.maxConcurrentStreams, !conn.slotWaiters.isEmpty else { return }
        conn.slotWaiters.removeFirst().cont.resume()
    }

    private func dispatch(_ request: URLRequest, on conn: ActiveSession) async throws -> AgentByteStream {
        try Task.checkCancellation()
        try await acquireStreamSlot(on: conn)
        guard !conn.fenced else { throw RelayError.unavailable }
        conn.idleTimer?.cancel(); conn.idleTimer = nil
        let id = UUID().uuidString, headerTimeout = min(max(request.timeoutInterval, 5), 300), gen = conn.generation
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { cont in
                let item = PendingRequest(); item.header = cont
                item.headerDeadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(headerTimeout)) } catch { return }
                    await self?.timeoutRequest(id: id, generation: gen)
                }
                conn.pending[id] = item
                item.senderTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        for frame in RelayTransport.lazyRequestFrames(for: request, id: id) {
                            if Task.isCancelled { return }
                            let sent = try await self.sendSealed(frame, on: conn, requirePendingID: id)
                            if !sent { return }
                        }
                    } catch { if !Task.isCancelled { await self.fenceIfCurrent(generation: gen, error: error) } }
                }
            }
        } onCancel: { Task { [weak self] in await self?.cancelRequest(id: id, generation: gen) } }
    }

    private func readLoop(conn: ActiveSession, generation: UUID) async {
        do {
            while !Task.isCancelled && !conn.fenced {
                let message = try await conn.socket.receive()
                guard !conn.fenced else { return }
                conn.lastInboundAt = .now; conn.consecutivePingMisses = 0
                guard case .data(let data) = message else { throw RelayError.protocolFailure }
                let frame = try conn.cipher.open(data)
                guard let id = frame.id else { throw RelayError.protocolFailure }
                guard let item = conn.pending[id] else { continue }
                switch frame.t {
                case "hres":
                    guard !item.receivedHead, let status = frame.status, (100...599).contains(status) else { throw RelayError.protocolFailure }
                    item.receivedHead = true; item.headerDeadline?.cancel(); item.headerDeadline = nil
                    armBodyIdleTimeout(item: item, id: id, generation: generation)
                    let headers = (frame.headers ?? [:]).reduce(into: [String: String]()) { $0[$1.key.lowercased()] = $1.value }
                    let cancel: @Sendable () -> Void = { [weak self] in Task { await self?.cancelRequest(id: id, generation: generation) } }
                    item.continuation.onTermination = { _ in cancel() }
                    let waiter = item.header; item.header = nil
                    waiter?.resume(returning: AgentByteStream(
                        status: status, contentType: headers["content-type"]?.components(separatedBy: ";").first,
                        retryAfter: headers["retry-after"], chunks: item.stream, cancel: cancel
                    ))
                case "hchunk":
                    guard item.receivedHead, let b = frame.b, let chunk = Data(base64Encoded: b), chunk.count <= 32768 else { throw RelayError.protocolFailure }
                    armBodyIdleTimeout(item: item, id: id, generation: generation)
                    if case .dropped = item.continuation.yield(chunk) {
                        removeRequest(id: id, on: conn, error: AgentClientError.responseTooLarge, sendCancel: true)
                    }
                case "hend":
                    guard item.receivedHead else { throw RelayError.protocolFailure }
                    conn.pending.removeValue(forKey: id)
                    item.headerDeadline?.cancel(); item.idleDeadline?.cancel(); item.continuation.finish()
                    wakeNextSlotWaiter(on: conn)
                    scheduleIdleCloseIfEmpty(conn)
                case "herr":
                    removeRequest(id: id, on: conn, error: RelayError.unavailable, sendCancel: false)
                default:
                    throw RelayError.protocolFailure
                }
            }
        } catch { fenceIfCurrent(generation: generation, error: error) }
    }

    private func pingLoop(conn: ActiveSession, generation: UUID) async {
        let policy = RelayPingPolicy.default
        var wait: Duration = .seconds(policy.intervalSeconds)
        while !Task.isCancelled && !conn.fenced {
            do { try await Task.sleep(for: wait) } catch { return }
            guard !conn.fenced else { return }
            if policy.action(lastInboundAt: conn.lastInboundAt) == .skipDueToRecentTraffic {
                conn.consecutivePingMisses = 0; wait = .seconds(policy.intervalSeconds); continue
            }
            let started = ContinuousClock.now
            let ok = await sendPingWithTimeout(socket: conn.socket, seconds: policy.pingTimeoutSeconds)
            guard !conn.fenced else { return }
            if ok {
                conn.consecutivePingMisses = 0; conn.lastInboundAt = .now; wait = .seconds(policy.intervalSeconds)
            } else {
                switch policy.evaluateMiss(consecutiveMisses: &conn.consecutivePingMisses, lastInboundAt: conn.lastInboundAt, pingStartedAt: started) {
                case .retryQuickly(let delay): wait = delay
                case .fenceSession: fenceIfCurrent(generation: generation, error: RelayError.unavailable); return
                }
            }
        }
    }

    private func armBodyIdleTimeout(item: PendingRequest, id: String, generation: UUID) {
        item.idleDeadline?.cancel()
        item.idleDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(75)) } catch { return }
            await self?.timeoutRequest(id: id, generation: generation)
        }
    }

    private func timeoutRequest(id: String, generation: UUID) {
        if let conn = active, conn.generation == generation { removeRequest(id: id, on: conn, error: URLError(.timedOut), sendCancel: true) }
    }

    private func cancelRequest(id: String, generation: UUID) {
        if let conn = active, conn.generation == generation { removeRequest(id: id, on: conn, error: CancellationError(), sendCancel: true) }
    }

    private func removeRequest(id: String, on conn: ActiveSession, error: Error, sendCancel: Bool) {
        guard let item = conn.pending.removeValue(forKey: id) else { return }
        item.senderTask?.cancel(); item.senderTask = nil
        item.headerDeadline?.cancel(); item.idleDeadline?.cancel()
        if let h = item.header { item.header = nil; h.resume(throwing: error) } else { item.continuation.finish(throwing: error) }
        if sendCancel && item.sentAnyFrame && !conn.fenced {
            let gen = conn.generation
            Task { [weak self] in
                do { _ = try await self?.sendSealed(RelayFrame(t: "hcancel", id: id), on: conn) }
                catch { await self?.fenceIfCurrent(generation: gen, error: error) }
            }
        }
        wakeNextSlotWaiter(on: conn)
        scheduleIdleCloseIfEmpty(conn)
    }

    private func scheduleIdleCloseIfEmpty(_ conn: ActiveSession) {
        guard conn.pending.isEmpty, !conn.fenced else { return }
        conn.idleTimer?.cancel()
        let gen = conn.generation
        conn.idleTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.idleCloseSeconds)) } catch { return }
            await self?.closeIfStillIdle(generation: gen)
        }
    }

    private func closeIfStillIdle(generation: UUID) {
        if let conn = active, conn.generation == generation, conn.pending.isEmpty { fence(conn, error: CancellationError()) }
    }

    private func fenceIfCurrent(generation: UUID, error: Error) {
        if let conn = active, conn.generation == generation { fence(conn, error: error) }
    }

    private func fence(_ conn: ActiveSession, error: Error) {
        guard !conn.fenced else { return }
        conn.fenced = true
        if active?.generation == conn.generation { active = nil }
        conn.readerTask?.cancel(); conn.readerTask = nil
        conn.pingTask?.cancel(); conn.pingTask = nil
        conn.idleTimer?.cancel(); conn.idleTimer = nil
        let waiters = conn.sendWaiters; conn.sendWaiters.removeAll()
        for w in waiters { w.resume() }
        let slots = conn.slotWaiters; conn.slotWaiters.removeAll()
        for s in slots { s.cont.resume(throwing: error) }
        let items = conn.pending; conn.pending.removeAll()
        for item in items.values {
            item.senderTask?.cancel(); item.senderTask = nil
            item.headerDeadline?.cancel(); item.idleDeadline?.cancel()
            if let h = item.header { item.header = nil; h.resume(throwing: error) } else { item.continuation.finish(throwing: error) }
        }
        conn.socket.cancel(with: .goingAway, reason: nil); conn.session.invalidateAndCancel()
    }

    private func sendPingWithTimeout(socket: URLSessionWebSocketTask, seconds: Double) async -> Bool {
        final class PingRaceState: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false, value = false, cont: CheckedContinuation<Bool, Never>?, timer: Task<Void, Never>?
            func attach(_ c: CheckedContinuation<Bool, Never>, timer t: Task<Void, Never>) -> Bool {
                lock.lock()
                if done { let v = value; lock.unlock(); t.cancel(); c.resume(returning: v); return false }
                cont = c; timer = t; lock.unlock(); return true
            }
            func finish(_ v: Bool) {
                lock.lock(); guard !done else { lock.unlock(); return }
                done = true; value = v; let c = cont, t = timer; cont = nil; timer = nil; lock.unlock()
                t?.cancel(); c?.resume(returning: v)
            }
        }
        let state = PingRaceState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let timer = Task { do { try await Task.sleep(for: .seconds(seconds)) } catch { return }; state.finish(false) }
                if state.attach(cont, timer: timer) { socket.sendPing { state.finish($0 == nil) } }
            }
        } onCancel: { state.finish(false) }
    }
}

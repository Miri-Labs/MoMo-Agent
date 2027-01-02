import Foundation

/// Exclusive encrypted transport backed by a persistent multiplexed E2E WebSocket session.
public struct RelayTransport: AgentTransport, Sendable {
    public static let maxRequestBodyBytes = 8 * 1024 * 1024
    public static let maxAttachmentRequestBodyBytes = 50 * 1024 * 1024
    static let singleFrameBodyLimit = 256 * 1024, requestChunkSize = 48 * 1024
    static let bulkSingleFrameBodyLimit = 64 * 1024, bulkRequestChunkSize = 32 * 1024

    static func maxRequestBodyBytes(for request: URLRequest) -> Int {
        ((request.httpMethod ?? "GET").uppercased() == "POST" && request.url?.path == "/momo/v1/conversation/attachments")
            ? maxAttachmentRequestBodyBytes : maxRequestBodyBytes
    }

    public var requiresExclusiveRouting: Bool { true }
    private let endpoint: URL, pool: RelaySessionPool, bulkPool: RelaySessionPool, priorityGate: TransportPriorityGate?

    public init(endpoint: URL, code: String, priorityGate: TransportPriorityGate? = nil) throws {
        try self.init(endpoint: endpoint, code: code, allowInsecureLoopback: false, priorityGate: priorityGate)
    }

    init(endpoint: URL, code: String, allowInsecureLoopback: Bool, priorityGate: TransportPriorityGate? = nil) throws {
        try relayValidateEndpoint(endpoint, code: code, allowInsecureLoopback: allowInsecureLoopback)
        self.endpoint = endpoint; self.priorityGate = priorityGate
        self.pool = RelaySessionPool(endpoint: endpoint, code: code, maxConcurrentStreams: 24,
                                     chunkThreshold: Self.singleFrameBodyLimit, chunkSize: Self.requestChunkSize, priorityGate: nil)
        self.bulkPool = RelaySessionPool(endpoint: endpoint, code: code, maxConcurrentStreams: 2,
                                         chunkThreshold: Self.bulkSingleFrameBodyLimit, chunkSize: Self.bulkRequestChunkSize, priorityGate: priorityGate)
    }

    public func open(_ request: URLRequest) async throws -> AgentByteStream? {
        guard let url = request.url, url.scheme == endpoint.scheme, url.host == endpoint.host,
              url.port == endpoint.port, url.user == nil, url.password == nil, url.fragment == nil,
              request.httpBodyStream == nil else { throw RelayError.invalidConfiguration }
        guard (request.httpBody?.count ?? 0) <= Self.maxRequestBodyBytes(for: request) else { throw RelayError.requestTooLarge }
        if TransportPriorityGate.isDeferrableBackgroundRequest(request) {
            return try await bulkPool.open(request)
        }
        if let gate = priorityGate, TransportPriorityGate.isCriticalChatRequest(request) {
            await gate.beginCriticalRequest()
            do { let s = try await pool.open(request); await gate.endCriticalRequest(); return s }
            catch { await gate.endCriticalRequest(); throw error }
        }
        return try await pool.open(request)
    }

    public func suspend() async { await pool.suspend(); await bulkPool.suspend() }
    public func resetConnection() async { await suspend() }
    public func markNeedsReset() { pool.markNeedsReset(); bulkPool.markNeedsReset() }
    public func handleNetworkPathChange(shouldReset: Bool) async { if shouldReset { await suspend() } }
    var hasWarmSession: Bool { get async { if await pool.hasWarmSession { return true }; return await bulkPool.hasWarmSession } }

    struct LazyRequestFrames: Sequence, IteratorProtocol, Sendable {
        private let id: String, method: String, path: String, headers: [String: String], body: Data?
        private let singleFrameLimit: Int, chunkSize: Int
        private var stage = 0, offset: Data.Index

        init(request: URLRequest, id: String, singleFrameLimit: Int = RelayTransport.singleFrameBodyLimit, chunkSize: Int = RelayTransport.requestChunkSize) {
            let u = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            self.id = id; self.method = request.httpMethod ?? "GET"
            self.path = u.percentEncodedPath + (u.percentEncodedQuery.map { "?" + $0 } ?? "")
            self.headers = request.allHTTPHeaderFields ?? [:]; self.body = request.httpBody; self.offset = body?.startIndex ?? 0
            self.singleFrameLimit = singleFrameLimit; self.chunkSize = chunkSize
        }

        mutating func next() -> RelayFrame? {
            if let body, body.count > singleFrameLimit {
                switch stage {
                case 0: stage = 1; return RelayFrame(t: "hreq_start", id: id, method: method, path: path, headers: headers)
                case 1:
                    if offset < body.endIndex {
                        let end = body.index(offset, offsetBy: chunkSize, limitedBy: body.endIndex) ?? body.endIndex
                        defer { offset = end }
                        return RelayFrame(t: "hreq_chunk", id: id, b: body[offset..<end].base64EncodedString())
                    }
                    stage = 2; return RelayFrame(t: "hreq_end", id: id)
                default: return nil
                }
            }
            guard stage == 0 else { return nil }; stage = 2
            return RelayFrame(t: "hreq", id: id, method: method, path: path, headers: headers, b: body?.base64EncodedString())
        }
    }

    static func lazyRequestFrames(for request: URLRequest, id: String, singleFrameLimit: Int = RelayTransport.singleFrameBodyLimit, chunkSize: Int = RelayTransport.requestChunkSize) -> LazyRequestFrames {
        LazyRequestFrames(request: request, id: id, singleFrameLimit: singleFrameLimit, chunkSize: chunkSize)
    }
    static func buildRequestFrames(for request: URLRequest, id: String) -> [RelayFrame] { Array(LazyRequestFrames(request: request, id: id)) }
}

/// Traffic-aware 2-strike WebSocket liveness policy.
struct RelayPingPolicy: Sendable, Equatable {
    let intervalSeconds: Double, quickRetrySeconds: Double, pingTimeoutSeconds: Double, maxConsecutiveMisses: Int, trafficSuppressRatio: Double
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
    private static let handshakeTimeoutSeconds: Double = 15, idleCloseSeconds: Double = 90

    private final class PendingRequest {
        var header: CheckedContinuation<AgentByteStream, Error>?
        let stream: AsyncThrowingStream<Data, Error>, continuation: AsyncThrowingStream<Data, Error>.Continuation
        var receivedHead = false, sentAnyFrame = false
        var senderTask: Task<Void, Never>?, headerDeadline: Task<Void, Never>?, idleDeadline: Task<Void, Never>?
        init() { (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(1792)) }
    }

    private final class ActiveSession: @unchecked Sendable {
        let generation = UUID(), session: URLSession, socket: URLSessionWebSocketTask, lock = RelayAsyncLock()
        var cipher: RelayCipher, pending: [String: PendingRequest] = [:]
        var readerTask: Task<Void, Never>?, pingTask: Task<Void, Never>?, idleTimer: Task<Void, Never>?
        var lastInboundAt = ContinuousClock.now, consecutivePingMisses = 0, fenced = false
        var slotWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []
        init(session: URLSession, socket: URLSessionWebSocketTask, cipher: RelayCipher) { self.session = session; self.socket = socket; self.cipher = cipher }
    }

    private final class ResetSignal: @unchecked Sendable {
        private let lock = NSLock(); private var version: UInt64 = 0
        func mark() { lock.withLock { version &+= 1 } }
        func current() -> UInt64 { lock.withLock { version } }
    }

    private let endpoint: URL, code: String, maxConcurrentStreams: Int, chunkThreshold: Int, chunkSize: Int
    private let priorityGate: TransportPriorityGate?, resetSignal = ResetSignal()
    private var appliedResetVersion: UInt64 = 0, active: ActiveSession?, connecting: Task<Void, Never>?, connectingID: UUID?
    private var connectWaiters: [UUID: CheckedContinuation<ActiveSession, Error>] = [:], poolGeneration: UInt64 = 0

    init(endpoint: URL, code: String, maxConcurrentStreams: Int, chunkThreshold: Int, chunkSize: Int, priorityGate: TransportPriorityGate?) {
        self.endpoint = endpoint; self.code = code; self.maxConcurrentStreams = maxConcurrentStreams
        self.chunkThreshold = chunkThreshold; self.chunkSize = chunkSize; self.priorityGate = priorityGate
    }
    var hasWarmSession: Bool { active.map { !$0.fenced } ?? false }
    nonisolated func markNeedsReset() { resetSignal.mark() }

    func suspend() {
        appliedResetVersion = resetSignal.current(); poolGeneration &+= 1
        connecting?.cancel(); connecting = nil; connectingID = nil
        resumeConnectWaiters(.failure(CancellationError()))
        if let current = active { fence(current, error: CancellationError()) }
    }

    private func resumeConnectWaiters(_ result: Result<ActiveSession, Error>) {
        let w = Array(connectWaiters.values); connectWaiters.removeAll()
        for c in w { c.resume(with: result) }
    }

    func open(_ request: URLRequest) async throws -> AgentByteStream {
        try Task.checkCancellation()
        let desiredReset = resetSignal.current()
        if desiredReset != appliedResetVersion { suspend(); appliedResetVersion = desiredReset }
        let method = (request.httpMethod ?? "GET").uppercased()
        let canRetry = ["GET", "HEAD"].contains(method) || request.value(forHTTPHeaderField: "Idempotency-Key") != nil
        let hsTimeout = request.timeoutInterval > 0 ? min(max(request.timeoutInterval, 2), Self.handshakeTimeoutSeconds) : Self.handshakeTimeoutSeconds
        let hadExisting = active != nil; var attempted: ActiveSession?
        do {
            if let gate = priorityGate { try await gate.waitForBackgroundSlot() }
            let conn = try await ensureSession(handshakeTimeout: hsTimeout); attempted = conn
            return try await dispatch(request, on: conn)
        } catch {
            guard hadExisting, canRetry, !Task.isCancelled,
                  (error as? RelayError) != .authentication, (error as? RelayError) != .invalidConfiguration else { throw error }
            if let failed = attempted, !failed.fenced,
               (error as? URLError)?.code == .timedOut || AgentTransportFailure.isSocketOrLinkFailure(error) || (error as? RelayError) == .unavailable {
                fence(failed, error: error)
            }
            if let gate = priorityGate { try await gate.waitForBackgroundSlot() }
            return try await dispatch(request, on: try await ensureSession(handshakeTimeout: hsTimeout))
        }
    }

    private func ensureSession(handshakeTimeout: Double) async throws -> ActiveSession {
        try Task.checkCancellation()
        if let c = active, !c.fenced { c.idleTimer?.cancel(); c.idleTimer = nil; return c }
        let gen = poolGeneration
        if connecting == nil {
            let cid = UUID(); connectingID = cid
            connecting = Task {
                do { self.completeConnecting(gen: gen, cid: cid, result: .success(try await self.establishSession(timeout: handshakeTimeout))) }
                catch { self.completeConnecting(gen: gen, cid: cid, result: .failure(error)) }
            }
        }
        let wid = UUID()
        let s = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<ActiveSession, Error>) in
                if Task.isCancelled || self.poolGeneration != gen { c.resume(throwing: CancellationError()); return }
                if let cur = self.active, !cur.fenced { cur.idleTimer?.cancel(); cur.idleTimer = nil; c.resume(returning: cur); return }
                guard self.connecting != nil else { c.resume(throwing: CancellationError()); return }
                self.connectWaiters[wid] = c
            }
        } onCancel: { Task { await self.cancelConnectWaiter(wid) } }
        try Task.checkCancellation()
        guard poolGeneration == gen, !s.fenced else { throw CancellationError() }
        return s
    }

    private func cancelConnectWaiter(_ id: UUID) { connectWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }

    private func completeConnecting(gen: UInt64, cid: UUID, result: Result<ActiveSession, Error>) {
        guard poolGeneration == gen, connectingID == cid else { if case .success(let s) = result { fence(s, error: CancellationError()) }; return }
        connecting = nil; connectingID = nil
        switch result {
        case .success(let s):
            if let existing = active, existing !== s { fence(existing, error: CancellationError()) }
            active = s; let sid = s.generation
            s.readerTask = Task { [weak self] in await self?.readLoop(conn: s, gen: sid) }
            s.pingTask = Task { [weak self] in await self?.pingLoop(conn: s, gen: sid) }
            resumeConnectWaiters(.success(s))
        case .failure(let err): resumeConnectWaiters(.failure(err))
        }
    }

    private func establishSession(timeout: Double) async throws -> ActiveSession {
        try Task.checkCancellation()
        var comps = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        comps.scheme = endpoint.scheme == "https" ? "wss" : "ws"
        comps.path = "/c/\(RelayCipher.routingToken(code: code))/__alma_e2e__"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = Self.handshakeTimeoutSeconds; cfg.httpCookieStorage = nil; cfg.urlCache = nil
        let session = URLSession(configuration: cfg, delegate: NoRedirects.shared, delegateQueue: nil)
        let socket = session.webSocketTask(with: comps.url!); socket.maximumMessageSize = 1024 * 1024
        var cipher = RelayCipher(code: code)
        let deadline = Task { try await Task.sleep(for: .seconds(timeout)); socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
        defer { deadline.cancel() }
        do {
            return try await withTaskCancellationHandler {
                socket.resume()
                try await socket.send(.string(String(decoding: JSONEncoder().encode(cipher.hello()), as: UTF8.self)))
                guard case .string(let hello) = try await socket.receive(), hello.utf8.count <= 2048 else { throw RelayError.authentication }
                let ok = try cipher.accept(JSONDecoder().decode(RelayFrame.self, from: Data(hello.utf8)))
                try await socket.send(.string(String(decoding: JSONEncoder().encode(ok), as: UTF8.self)))
                return ActiveSession(session: session, socket: socket, cipher: cipher)
            } onCancel: { deadline.cancel(); socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
        } catch { socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel(); throw error }
    }

    @discardableResult
    private func sendSealed(_ frame: RelayFrame, on conn: ActiveSession, requirePendingID: String? = nil) async throws -> Bool {
        await conn.lock.acquire(); defer { conn.lock.release() }
        guard !conn.fenced else { throw RelayError.unavailable }
        if let id = requirePendingID { guard let item = conn.pending[id] else { return false }; item.sentAnyFrame = true }
        try await conn.socket.send(.data(try conn.cipher.seal(frame)))
        return true
    }

    private func acquireSlot(on conn: ActiveSession) async throws {
        while true {
            guard !conn.fenced else { throw RelayError.unavailable }
            try Task.checkCancellation()
            if conn.pending.count < maxConcurrentStreams {
                if let gate = priorityGate {
                    try await gate.waitForBackgroundSlot()
                    guard !conn.fenced else { throw RelayError.unavailable }
                    if conn.pending.count < maxConcurrentStreams { return }
                    continue
                }
                return
            }
            let wid = UUID()
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                        if Task.isCancelled { c.resume(throwing: CancellationError()) }
                        else if conn.fenced { c.resume(throwing: RelayError.unavailable) }
                        else if conn.pending.count < maxConcurrentStreams { c.resume() }
                        else { conn.slotWaiters.append((wid, c)) }
                    }
                } onCancel: { Task { await self.cancelSlotWaiter(wid, on: conn) } }
                if Task.isCancelled { wakeNextSlot(on: conn); throw CancellationError() }
            } catch { wakeNextSlot(on: conn); throw error }
        }
    }

    private func setHeaderDeadline(id: String, gen: UUID, timeout: Double?) {
        guard let conn = active, conn.generation == gen, let item = conn.pending[id], !item.receivedHead else { return }
        item.headerDeadline?.cancel(); item.headerDeadline = nil
        if let timeout {
            item.headerDeadline = Task { [weak self] in do { try await Task.sleep(for: .seconds(timeout)) } catch { return }; await self?.failRequest(id: id, gen: gen, error: URLError(.timedOut)) }
        }
    }

    private func cancelSlotWaiter(_ id: UUID, on conn: ActiveSession) {
        if let i = conn.slotWaiters.firstIndex(where: { $0.id == id }) { conn.slotWaiters.remove(at: i).cont.resume(throwing: CancellationError()) }
    }

    private func wakeNextSlot(on conn: ActiveSession) {
        guard !conn.fenced, conn.pending.count < maxConcurrentStreams, !conn.slotWaiters.isEmpty else { return }
        conn.slotWaiters.removeFirst().cont.resume()
    }

    private func dispatch(_ request: URLRequest, on conn: ActiveSession) async throws -> AgentByteStream {
        try Task.checkCancellation(); try await acquireSlot(on: conn)
        guard !conn.fenced else { throw RelayError.unavailable }
        conn.idleTimer?.cancel(); conn.idleTimer = nil
        let id = UUID().uuidString, timeout = min(max(request.timeoutInterval, 5), 300), gen = conn.generation
        let frames = RelayTransport.lazyRequestFrames(for: request, id: id, singleFrameLimit: chunkThreshold, chunkSize: chunkSize)
        let gate = priorityGate
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { cont in
                let item = PendingRequest(); item.header = cont
                conn.pending[id] = item
                setHeaderDeadline(id: id, gen: gen, timeout: timeout)
                item.senderTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        for f in frames {
                            if Task.isCancelled { return }
                            if let gate, f.t == "hreq_chunk" {
                                await self.setHeaderDeadline(id: id, gen: gen, timeout: nil)
                                try await gate.waitForBackgroundSlot()
                                await self.setHeaderDeadline(id: id, gen: gen, timeout: timeout)
                            }
                            if !(try await self.sendSealed(f, on: conn, requirePendingID: id)) { return }
                        }
                    } catch is CancellationError { return }
                    catch { if !Task.isCancelled { await self.fenceIfCurrent(gen: gen, error: error) } }
                }
            }
        } onCancel: { Task { [weak self] in await self?.failRequest(id: id, gen: gen, error: CancellationError()) } }
    }

    private func readLoop(conn: ActiveSession, gen: UUID) async {
        do {
            while !Task.isCancelled && !conn.fenced {
                let msg = try await conn.socket.receive()
                guard !conn.fenced else { return }
                conn.lastInboundAt = .now; conn.consecutivePingMisses = 0
                guard case .data(let data) = msg else { throw RelayError.protocolFailure }
                let f = try conn.cipher.open(data)
                guard let id = f.id else { throw RelayError.protocolFailure }
                guard let item = conn.pending[id] else { continue }
                switch f.t {
                case "hres":
                    guard !item.receivedHead, let st = f.status, (100...599).contains(st) else { throw RelayError.protocolFailure }
                    item.receivedHead = true; item.headerDeadline?.cancel(); item.headerDeadline = nil; armIdle(item, id: id, gen: gen)
                    let hdrs = (f.headers ?? [:]).reduce(into: [String: String]()) { $0[$1.key.lowercased()] = $1.value }
                    let cancel: @Sendable () -> Void = { [weak self] in Task { await self?.failRequest(id: id, gen: gen, error: CancellationError()) } }
                    item.continuation.onTermination = { _ in cancel() }
                    let w = item.header; item.header = nil
                    w?.resume(returning: AgentByteStream(
                        status: st,
                        contentType: hdrs["content-type"]?.components(separatedBy: ";").first,
                        retryAfter: hdrs["retry-after"],
                        etag: hdrs["etag"],
                        contentLength: hdrs["content-length"].flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) },
                        contentRange: hdrs["content-range"],
                        acceptRanges: hdrs["accept-ranges"],
                        chunks: item.stream,
                        cancel: cancel
                    ))
                case "hchunk":
                    guard item.receivedHead, let b = f.b, let chunk = Data(base64Encoded: b), chunk.count <= 32768 else { throw RelayError.protocolFailure }
                    armIdle(item, id: id, gen: gen)
                    if case .dropped = item.continuation.yield(chunk) { remove(id: id, on: conn, error: AgentClientError.responseTooLarge, sendCancel: true) }
                case "hend":
                    guard item.receivedHead else { throw RelayError.protocolFailure }
                    conn.pending.removeValue(forKey: id); item.headerDeadline?.cancel(); item.idleDeadline?.cancel(); item.continuation.finish()
                    wakeNextSlot(on: conn); scheduleIdleClose(conn)
                case "herr": remove(id: id, on: conn, error: RelayError.unavailable, sendCancel: false)
                default: throw RelayError.protocolFailure
                }
            }
        } catch { fenceIfCurrent(gen: gen, error: error) }
    }

    private func pingLoop(conn: ActiveSession, gen: UUID) async {
        let policy = RelayPingPolicy.default; var wait: Duration = .seconds(policy.intervalSeconds)
        while !Task.isCancelled && !conn.fenced {
            do { try await Task.sleep(for: wait) } catch { return }
            guard !conn.fenced else { return }
            if policy.action(lastInboundAt: conn.lastInboundAt) == .skipDueToRecentTraffic {
                conn.consecutivePingMisses = 0; wait = .seconds(policy.intervalSeconds); continue
            }
            let started = ContinuousClock.now
            let ok = await relaySendWebSocketPing(socket: conn.socket, seconds: policy.pingTimeoutSeconds)
            guard !conn.fenced else { return }
            if ok { conn.consecutivePingMisses = 0; conn.lastInboundAt = .now; wait = .seconds(policy.intervalSeconds) }
            else {
                switch policy.evaluateMiss(consecutiveMisses: &conn.consecutivePingMisses, lastInboundAt: conn.lastInboundAt, pingStartedAt: started) {
                case .retryQuickly(let d): wait = d
                case .fenceSession: fenceIfCurrent(gen: gen, error: RelayError.unavailable); return
                }
            }
        }
    }

    private func armIdle(_ item: PendingRequest, id: String, gen: UUID) {
        item.idleDeadline?.cancel()
        item.idleDeadline = Task { [weak self] in do { try await Task.sleep(for: .seconds(75)) } catch { return }; await self?.failRequest(id: id, gen: gen, error: URLError(.timedOut)) }
    }

    private func failRequest(id: String, gen: UUID, error: Error) {
        if let conn = active, conn.generation == gen { remove(id: id, on: conn, error: error, sendCancel: true) }
    }

    private func remove(id: String, on conn: ActiveSession, error: Error, sendCancel: Bool) {
        guard let item = conn.pending.removeValue(forKey: id) else { return }
        item.senderTask?.cancel(); item.headerDeadline?.cancel(); item.idleDeadline?.cancel()
        if let h = item.header { item.header = nil; h.resume(throwing: error) } else { item.continuation.finish(throwing: error) }
        if sendCancel && item.sentAnyFrame && !conn.fenced {
            let gen = conn.generation
            Task { [weak self] in do { _ = try await self?.sendSealed(RelayFrame(t: "hcancel", id: id), on: conn) } catch { await self?.fenceIfCurrent(gen: gen, error: error) } }
        }
        wakeNextSlot(on: conn); scheduleIdleClose(conn)
    }

    private func scheduleIdleClose(_ conn: ActiveSession) {
        guard conn.pending.isEmpty, !conn.fenced else { return }
        conn.idleTimer?.cancel(); let gen = conn.generation
        conn.idleTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.idleCloseSeconds)) } catch { return }
            await self?.closeIfStillIdle(gen: gen)
        }
    }

    private func closeIfStillIdle(gen: UUID) { if let c = active, c.generation == gen, c.pending.isEmpty { fence(c, error: CancellationError()) } }
    private func fenceIfCurrent(gen: UUID, error: Error) { if let c = active, c.generation == gen { fence(c, error: error) } }

    private func fence(_ conn: ActiveSession, error: Error) {
        guard !conn.fenced else { return }
        conn.fenced = true; if active?.generation == conn.generation { active = nil }
        conn.readerTask?.cancel(); conn.pingTask?.cancel(); conn.idleTimer?.cancel(); conn.lock.drain()
        let slots = conn.slotWaiters; conn.slotWaiters.removeAll(); for s in slots { s.cont.resume(throwing: error) }
        let items = conn.pending; conn.pending.removeAll()
        for item in items.values {
            item.senderTask?.cancel(); item.headerDeadline?.cancel(); item.idleDeadline?.cancel()
            if let h = item.header { item.header = nil; h.resume(throwing: error) } else { item.continuation.finish(throwing: error) }
        }
        conn.socket.cancel(with: .goingAway, reason: nil); conn.session.invalidateAndCancel()
    }
}

#if canImport(Network) && (os(iOS) || os(macOS))
import Darwin
import Foundation
import Network
import Security
import MoMoContracts

public struct LocalSyncHandlers: Sendable {
    public let receiverDeviceID: UUID
    public let libraryInstanceID: UUID
    public let receiveChunk: @Sendable (ManifestEnvelope, Data) async throws -> Receipt
    public let applyReceipts: @Sendable ([ReceiptApplied]) async throws -> Int
    public let reconcile: (@Sendable (ReconcileRequest) async throws -> ReconcileResponse)?

    public init(
        receiverDeviceID: UUID,
        libraryInstanceID: UUID,
        receiveChunk: @escaping @Sendable (ManifestEnvelope, Data) async throws -> Receipt,
        applyReceipts: @escaping @Sendable ([ReceiptApplied]) async throws -> Int,
        reconcile: (@Sendable (ReconcileRequest) async throws -> ReconcileResponse)? = nil
    ) {
        self.receiverDeviceID = receiverDeviceID
        self.libraryInstanceID = libraryInstanceID
        self.receiveChunk = receiveChunk
        self.applyReceipts = applyReceipts
        self.reconcile = reconcile
    }
}

struct LocalSyncPingResponse: Codable, Sendable {
    let receiverDeviceID: UUID
    let libraryInstanceID: UUID
}

struct LocalSyncReceiptsAckResponse: Codable, Sendable {
    let applied: Int
}

public final class LocalSyncServer: @unchecked Sendable {
    private let handlers: LocalSyncHandlers
    private let includeLoopback: Bool
    private let bearerToken: String
    private let queue = DispatchQueue(label: "com.momoagent.link.local-sync-server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var listenerGeneration: UInt64 = 0
    private var listenerActive = false
    private var listenerWaiting = false
    private var pathMonitor: NWPathMonitor?
    private var listeningPort: UInt16?
    private var activeConnections = 0
    private var stopped = true
    private var wifiAvailable = true
    private var lastPublishedURLs: [String] = []
    private var onEndpointChanged: (@Sendable () -> Void)?
    private var restartWorkItem: DispatchWorkItem?
    private var restartAttempts = 0
    var restartBaseDelay: TimeInterval = 1.0

    public init(handlers: LocalSyncHandlers, includeLoopback: Bool = false) throws {
        var tokenBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, tokenBytes.count, &tokenBytes) == errSecSuccess else {
            throw LinkError.unsupported
        }
        self.handlers = handlers
        self.includeLoopback = includeLoopback
        self.bearerToken = tokenBytes.map { String(format: "%02x", $0) }.joined()
    }

    deinit {
        stop()
    }

    public func start(onEndpointChanged: (@Sendable () -> Void)? = nil) throws {
        stop()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            #if os(iOS) && !targetEnvironment(simulator)
            let hasWiFi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            #else
            let hasWiFi = path.status == .satisfied
            #endif
            self.lock.lock()
            self.wifiAvailable = hasWiFi
            let shouldRebind = !self.stopped && !self.listenerActive && (hasWiFi || self.includeLoopback)
            let callback = self.onEndpointChanged
            self.lock.unlock()
            if shouldRebind {
                self.restartListenerOrScheduleRetry(resetBackoff: true)
            }
            self.notifyEndpointChangedIfNeeded(callback)
        }
        lock.lock()
        self.onEndpointChanged = onEndpointChanged
        self.pathMonitor = monitor
        self.stopped = false
        self.restartAttempts = 0
        lock.unlock()
        monitor.start(queue: queue)
        do {
            try launchListener(resetBackoff: true)
        } catch {
            stop()
            throw error
        }
    }

    /// Rebinds `NWListener` if iOS reclaimed or stalled the listening socket while the app was suspended in background.
    public func ensureListening() {
        var stalledListener: NWListener?
        var cancelledWork: DispatchWorkItem?
        var shouldStart = false
        lock.lock()
        if !stopped && (wifiAvailable || includeLoopback) {
            if !listenerActive {
                shouldStart = true
            } else if listenerWaiting {
                listenerGeneration &+= 1
                listenerActive = false
                listenerWaiting = false
                listeningPort = nil
                stalledListener = listener
                listener = nil
                cancelledWork = restartWorkItem
                restartWorkItem = nil
                shouldStart = true
            }
        }
        lock.unlock()
        cancelledWork?.cancel()
        if let stalledListener {
            stalledListener.stateUpdateHandler = nil
            stalledListener.newConnectionHandler = nil
            stalledListener.cancel()
        }
        guard shouldStart else { return }
        restartListenerOrScheduleRetry(resetBackoff: true)
    }

    /// Ensures the listener is running and waits briefly for `NWListener` to reach `.ready`
    /// so `status_request` replies after background suspension carry a live endpoint immediately.
    public func awaitCurrentEndpoint(timeout: TimeInterval = 0.5) async -> LocalSyncEndpoint? {
        ensureListening()
        if let endpoint = currentEndpoint() {
            return endpoint
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(max(0, timeout * 1000))))
        while ContinuousClock.now < deadline {
            guard lock.withLock({ !stopped && (wifiAvailable || includeLoopback) }) else { return nil }
            try? await Task.sleep(for: .milliseconds(15))
            if let endpoint = currentEndpoint() {
                return endpoint
            }
        }
        return currentEndpoint()
    }

    public func stop() {
        lock.lock()
        stopped = true
        listenerGeneration &+= 1
        listenerActive = false
        listenerWaiting = false
        listeningPort = nil
        lastPublishedURLs = []
        let currentListener = listener
        let currentMonitor = pathMonitor
        let currentWork = restartWorkItem
        listener = nil
        pathMonitor = nil
        restartWorkItem = nil
        onEndpointChanged = nil
        restartAttempts = 0
        lock.unlock()
        currentWork?.cancel()
        currentMonitor?.cancel()
        currentListener?.stateUpdateHandler = nil
        currentListener?.newConnectionHandler = nil
        currentListener?.cancel()
    }

    private func makeListener() throws -> NWListener {
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        return try NWListener(using: params, on: .any)
    }

    private func launchListener(resetBackoff: Bool) throws {
        lock.lock()
        guard !stopped, !listenerActive else {
            lock.unlock()
            return
        }
        let previousWork = restartWorkItem
        restartWorkItem = nil
        if resetBackoff {
            restartAttempts = 0
        }
        listenerGeneration &+= 1
        let generation = listenerGeneration
        listenerActive = true
        lock.unlock()
        previousWork?.cancel()

        let nwListener: NWListener
        do {
            nwListener = try makeListener()
        } catch {
            lock.lock()
            if listenerGeneration == generation {
                listenerActive = false
            }
            lock.unlock()
            throw error
        }
        nwListener.stateUpdateHandler = { [weak self] state in
            self?.handleListenerState(state, listener: nwListener, generation: generation)
        }
        nwListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        var oldListener: NWListener?
        var shouldStart = false
        lock.lock()
        if !stopped && listenerGeneration == generation {
            oldListener = listener
            listener = nwListener
            shouldStart = true
        }
        lock.unlock()

        if let oldListener {
            oldListener.stateUpdateHandler = nil
            oldListener.newConnectionHandler = nil
            oldListener.cancel()
        }
        if shouldStart {
            nwListener.start(queue: queue)
        } else {
            nwListener.stateUpdateHandler = nil
            nwListener.newConnectionHandler = nil
            nwListener.cancel()
        }
    }

    private func handleListenerState(_ state: NWListener.State, listener nwListener: NWListener, generation: UInt64) {
        switch state {
        case .ready:
            lock.lock()
            guard !stopped, listenerGeneration == generation else {
                lock.unlock()
                return
            }
            listenerWaiting = false
            listeningPort = nwListener.port?.rawValue
            restartAttempts = 0
            let pendingWork = restartWorkItem
            restartWorkItem = nil
            let callback = onEndpointChanged
            lock.unlock()
            pendingWork?.cancel()
            notifyEndpointChangedIfNeeded(callback)

        case .waiting:
            lock.lock()
            guard !stopped, listenerGeneration == generation else {
                lock.unlock()
                return
            }
            listenerWaiting = true
            listeningPort = nil
            let callback = onEndpointChanged
            lock.unlock()
            notifyEndpointChangedIfNeeded(callback)

        case .failed:
            lock.lock()
            guard !stopped, listenerGeneration == generation else {
                lock.unlock()
                return
            }
            // Bump generation so any queued stale callback from this dead listener cannot write back
            // listeningPort or cancel the newly scheduled restart work item.
            listenerGeneration &+= 1
            let nextGeneration = listenerGeneration
            listenerActive = false
            listenerWaiting = false
            listeningPort = nil
            if listener === nwListener {
                listener = nil
            }
            let callback = onEndpointChanged
            let canAutoRestart = wifiAvailable || includeLoopback
            var scheduledWork: DispatchWorkItem?
            var delay: TimeInterval = 0
            let previousWork = restartWorkItem
            restartWorkItem = nil
            if canAutoRestart {
                delay = nextRestartDelayLocked()
                let item = DispatchWorkItem { [weak self] in
                    self?.attemptScheduledRestart(expectedGeneration: nextGeneration)
                }
                restartWorkItem = item
                scheduledWork = item
            }
            lock.unlock()
            previousWork?.cancel()
            nwListener.stateUpdateHandler = nil
            nwListener.newConnectionHandler = nil
            nwListener.cancel()
            if let scheduledWork {
                queue.asyncAfter(deadline: .now() + delay, execute: scheduledWork)
            }
            notifyEndpointChangedIfNeeded(callback)

        case .cancelled:
            lock.lock()
            guard !stopped, listenerGeneration == generation else {
                lock.unlock()
                return
            }
            listenerGeneration &+= 1
            listenerActive = false
            listenerWaiting = false
            listeningPort = nil
            if listener === nwListener {
                listener = nil
            }
            let callback = onEndpointChanged
            lock.unlock()
            notifyEndpointChangedIfNeeded(callback)

        default:
            break
        }
    }

    private func nextRestartDelayLocked() -> TimeInterval {
        let exponent = min(restartAttempts, 5)
        restartAttempts += 1
        return min(30.0, restartBaseDelay * pow(2.0, Double(exponent)))
    }

    private func restartListenerOrScheduleRetry(resetBackoff: Bool) {
        if (try? launchListener(resetBackoff: resetBackoff)) == nil {
            lock.lock()
            guard !stopped, !listenerActive, wifiAvailable || includeLoopback else {
                lock.unlock()
                return
            }
            let previousWork = restartWorkItem
            let retryGeneration = listenerGeneration
            let delay = nextRestartDelayLocked()
            let item = DispatchWorkItem { [weak self] in
                self?.attemptScheduledRestart(expectedGeneration: retryGeneration)
            }
            restartWorkItem = item
            lock.unlock()
            previousWork?.cancel()
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func attemptScheduledRestart(expectedGeneration: UInt64) {
        lock.lock()
        guard !stopped, !listenerActive, listenerGeneration == expectedGeneration,
              wifiAvailable || includeLoopback else {
            lock.unlock()
            return
        }
        restartWorkItem = nil
        lock.unlock()
        restartListenerOrScheduleRetry(resetBackoff: false)
    }

    private func notifyEndpointChangedIfNeeded(_ callback: (@Sendable () -> Void)?) {
        let urls = currentEndpoint()?.baseURLs ?? []
        var changed = false
        lock.lock()
        if !stopped, urls != lastPublishedURLs {
            lastPublishedURLs = urls
            changed = true
        }
        lock.unlock()
        if changed {
            callback?()
        }
    }

    func simulateListenerFailureForTesting(autoRestart: Bool = true) {
        queue.sync {
            lock.lock()
            guard !stopped, let current = listener else {
                lock.unlock()
                return
            }
            let generation = listenerGeneration
            if !autoRestart {
                listenerGeneration &+= 1
                listenerActive = false
                listeningPort = nil
                listener = nil
                let previousWork = restartWorkItem
                restartWorkItem = nil
                let callback = onEndpointChanged
                lock.unlock()
                previousWork?.cancel()
                current.stateUpdateHandler = nil
                current.newConnectionHandler = nil
                current.cancel()
                notifyEndpointChangedIfNeeded(callback)
                return
            }
            lock.unlock()
            handleListenerState(.failed(.posix(.ECANCELED)), listener: current, generation: generation)
        }
    }

    func simulateListenerWaitingForTesting() {
        queue.sync {
            lock.lock()
            guard !stopped, let current = listener else {
                lock.unlock()
                return
            }
            let generation = listenerGeneration
            lock.unlock()
            handleListenerState(.waiting(.posix(.ECONNABORTED)), listener: current, generation: generation)
        }
    }

    public func currentEndpoint() -> LocalSyncEndpoint? {
        lock.lock()
        let port = listeningPort
        let isStopped = stopped
        let allowLAN = wifiAvailable
        lock.unlock()
        guard !isStopped, let port, port > 0 else { return nil }
        var urls = allowLAN ? Self.activeLANAddresses().prefix(4).map { "http://\($0):\(port)" } : []
        if includeLoopback {
            urls.insert("http://127.0.0.1:\(port)", at: 0)
        }
        guard !urls.isEmpty else { return nil }
        return try? LocalSyncEndpoint(baseURLs: Array(urls.prefix(8)), bearerToken: bearerToken)
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        if stopped || activeConnections >= 12 {
            lock.unlock()
            connection.cancel()
            return
        }
        activeConnections += 1
        lock.unlock()
        connection.start(queue: queue)
        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                connection.cancel()
                self?.releaseActiveConnection()
            }
            guard let self else { return }
            await self.serveHTTPConnection(connection)
        }
    }

    private func releaseActiveConnection() {
        lock.withLock {
            activeConnections = max(0, activeConnections - 1)
        }
    }

    private func serveHTTPConnection(_ connection: NWConnection) async {
        var buffer = Data()
        while !Task.isCancelled {
            do {
                guard let request = try await readHTTPRequest(from: connection, buffer: &buffer) else { return }
                let (status, body, keepAlive) = await handleRequest(request)
                try await writeHTTPResponse(to: connection, status: status, body: body, keepAlive: keepAlive)
                if !keepAlive { return }
            } catch {
                return
            }
        }
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private func readHTTPRequest(from connection: NWConnection, buffer: inout Data) async throws -> HTTPRequest? {
        let delimiter = Data([0x0d, 0x0a, 0x0d, 0x0a])
        while buffer.range(of: delimiter) == nil {
            if buffer.count > 32_768 { throw LinkError.invalidMetadata }
            guard let chunk = try await receiveChunkData(from: connection, maxBytes: 32_768) else {
                return nil
            }
            buffer.append(chunk)
        }
        guard let headerEnd = buffer.range(of: delimiter) else { return nil }
        let headerData = buffer.subdata(in: 0..<headerEnd.lowerBound)
        buffer.removeSubrange(0..<headerEnd.upperBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { throw LinkError.invalidMetadata }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw LinkError.invalidMetadata }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { throw LinkError.invalidMetadata }
        let method = String(parts[0])
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }
        let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
        guard contentLength >= 0, Int64(contentLength) <= AudioBlock.maximumFileBytes else {
            throw LinkError.invalidMetadata
        }
        while buffer.count < contentLength {
            let needed = min(262_144, contentLength - buffer.count)
            guard let chunk = try await receiveChunkData(from: connection, maxBytes: max(4_096, needed)) else {
                throw LinkError.invalidMetadata
            }
            buffer.append(chunk)
        }
        let body: Data
        if contentLength > 0 {
            body = buffer.subdata(in: 0..<contentLength)
            buffer.removeSubrange(0..<contentLength)
        } else {
            body = Data()
        }
        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    private func handleRequest(_ request: HTTPRequest) async -> (status: String, body: Data, keepAlive: Bool) {
        let expectedAuth = "Bearer \(bearerToken)"
        guard let auth = request.headers["authorization"], Self.constantTimeEquals(auth, expectedAuth) else {
            return ("401 Unauthorized", Data("{\"error\":\"unauthorized\"}".utf8), false)
        }
        let wantsClose = request.headers["connection"]?.lowercased() == "close"
        do {
            switch (request.method, request.path) {
            case ("GET", "/v1/ping"):
                let payload = try WireJSON.encode(LocalSyncPingResponse(
                    receiverDeviceID: handlers.receiverDeviceID,
                    libraryInstanceID: handlers.libraryInstanceID))
                return ("200 OK", payload, !wantsClose)
            case ("POST", "/v1/chunks"):
                guard let encodedEnvelope = request.headers["x-momo-envelope"],
                      let envelopeData = Data(base64Encoded: encodedEnvelope) else {
                    return ("400 Bad Request", Data("{\"error\":\"missing_envelope\"}".utf8), false)
                }
                let envelope = try WireJSON.decode(ManifestEnvelope.self, from: envelopeData)
                let receipt = try await handlers.receiveChunk(envelope, request.body)
                return ("200 OK", try WireJSON.encode(receipt), !wantsClose)
            case ("POST", "/v1/receipts-applied"):
                let items = try WireJSON.decode([ReceiptApplied].self, from: request.body)
                guard items.count <= 128 else {
                    return ("400 Bad Request", Data("{\"error\":\"batch_too_large\"}".utf8), false)
                }
                let applied = try await handlers.applyReceipts(items)
                return ("200 OK", try WireJSON.encode(LocalSyncReceiptsAckResponse(applied: applied)), !wantsClose)
            case ("POST", "/v1/reconcile"):
                guard let reconcile = handlers.reconcile else {
                    return ("404 Not Found", Data("{\"error\":\"not_found\"}".utf8), false)
                }
                let reconcileRequest = try WireJSON.decode(ReconcileRequest.self, from: request.body)
                let response = try await reconcile(reconcileRequest)
                return ("200 OK", try WireJSON.encode(response), !wantsClose)
            default:
                return ("404 Not Found", Data("{\"error\":\"not_found\"}".utf8), false)
            }
        } catch {
            return ("422 Unprocessable Entity", Data("{\"error\":\"rejected\"}".utf8), !wantsClose)
        }
    }

    private func receiveChunkData(from connection: NWConnection, maxBytes: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxBytes) { content, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let content, !content.isEmpty {
                    continuation.resume(returning: content)
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private func writeHTTPResponse(to connection: NWConnection, status: String, body: Data, keepAlive: Bool) async throws {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        var packet = Data(header.utf8)
        packet.append(body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: packet, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for index in a.indices {
            diff |= a[index] ^ b[index]
        }
        return diff == 0
    }

    private static func activeLANAddresses() -> [String] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }
        var preferred: [String] = []
        var secondary: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            #if os(iOS) && !targetEnvironment(simulator)
            // Only en0 is iPhone Wi-Fi; en1/en2/bridge* expose cellular/USB private IPs unreachable from Watch Wi-Fi.
            guard name == "en0" else { continue }
            #else
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            #endif
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuffer, socklen_t(hostBuffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: hostBuffer)
            guard !ip.hasPrefix("169.254."), !ip.hasPrefix("127.") else { continue }
            if name == "en0" {
                if !preferred.contains(ip) { preferred.append(ip) }
            } else if !secondary.contains(ip) && !preferred.contains(ip) {
                secondary.append(ip)
            }
        }
        return preferred + secondary
    }
}
#endif

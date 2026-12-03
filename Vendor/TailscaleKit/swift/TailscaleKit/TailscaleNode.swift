// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

public let kDefaultControlURL = "https://controlplane.tailscale.com"


/// Configuration for a tailscale application node
public struct Configuration: Sendable {
    public let hostName: String    ///< The hostname of the node/application instance
    public let path: String
    public let authKey: String?    ///< An auth key.  Leave empty to use web auth
    public let controlURL: String  ///< URL for Tailscale control
    public let ephemeral: Bool

    public init(hostName: String,
                path: String,
                authKey: String?,
                controlURL: String,
                ephemeral: Bool = false)
    {
        self.hostName = hostName
        self.path = path
        self.authKey = authKey
        self.controlURL = controlURL
        self.ephemeral = ephemeral
    }

}

/// The layer 3 protocol to use
public enum NetProtocol: String {
    case tcp = "tcp"
    case udp = "udp"
}

public typealias IPAddresses = (ip4: String?, ip6: String?)

/// TSInterface creates and manages a single userspace Tailscale application
/// node.  You may instantiate several "nodes" in a single application.  Each
/// will get a unique IP address on the Tailnet.
///
/// The provided wrapper abstract away the C code and allow the writing of proper,
/// compiler checked thread-safe Swift 6.
public actor TailscaleNode {

    /// Process-wide outbound control/DERP proxy. Tailnet application traffic
    /// continues to use the node's authenticated private SOCKS transport.
    public nonisolated static func configureProxy(mode: String, address: String = "") throws {
        guard TsnetMoMoSetProxy(mode, address) == 0 else { throw TailscaleError.invalidProxyAddress }
    }

    /// Handle to the underlying Tailscale server.  Use this when instantiating
    /// new IncomingConnections or OutgoingConnections
    public private(set) var tailscale: TailscaleHandle?

    private let logger: LogSink?

    /// Instantiate a new TailscaleNode with the given configuration and
    /// and optional LogSink.  If no LogSink is provided, logs will be
    /// discarded.
    ///
    /// @See tailscale_set_* in Tailscale.h
    /// @See tailscale_start in Tailscale.h
    ///
    /// @throws TailscaleError on failure
    public init(config: Configuration, logger: LogSink?) throws {
        self.logger = logger ?? BlackholeLogger()

        tailscale = tailscale_new()

        guard let tailscale else {
            throw TailscaleError.badInterfaceHandle
        }
        
        logger?.log("Tailscale starting: \(tailscale)")

        if let fd = logger?.logFileHandle {
            tailscale_set_logfd(tailscale, fd)
        }

        if let authKey = config.authKey {
            tailscale_set_authkey(tailscale, authKey)
        }

        tailscale_set_hostname(tailscale, config.hostName)
        tailscale_set_dir(tailscale, config.path)
        tailscale_set_control_url(tailscale, config.controlURL)
        tailscale_set_ephemeral(tailscale, config.ephemeral ? 1 : 0)

        let res = tailscale_start(tailscale)

        guard res == 0 else {
            throw TailscaleError.fromPosixErrCode(res, tailscale.getErrorMessage())
        }

        logger?.log("Tailscale started... \(tailscale)")
    }

    deinit {
        if let tailscale {
            tailscale_close(tailscale)
        }
    }

    /// Closes/stops the Tailscale server
    ///
    /// @See tailscale_close in Tailscale.h
    ///
    /// @Throws TailscaleError on failure
    public func close() async throws {
        guard let handle = tailscale else {
            throw TailscaleError.badInterfaceHandle
        }
        // Clear handle BEFORE awaiting CGo teardown so deinit never double-closes
        // and concurrent calls fail fast with badInterfaceHandle.
        self.tailscale = nil
        loopbackConfig = nil
        logger?.log("Closing Tailscale: \(handle)")
        let (res, errMsg): (Int32, String) = await Task.detached {
            let code = tailscale_close(handle)
            return (code, code == 0 ? "" : "tailscale_close failed (\(code))")
        }.value
        guard res == 0 else {
            throw TailscaleError.fromPosixErrCode(res, errMsg)
        }
        logger?.log("Closed Tailscale:\(handle)")
    }

    public func serveLoopbackHTTP(port: Int32) throws {
        guard let tailscale else { throw TailscaleError.badInterfaceHandle }
        let result = TsnetMoMoServe(tailscale, port)
        guard result == 0 else { throw TailscaleError.fromPosixErrCode(result, tailscale.getErrorMessage()) }
    }

    public func stopServing() {
        if let tailscale { _ = TsnetMoMoStopServe(tailscale) }
    }

    /// Dedicated UDP route for one native WebRTC peer. No system-network fallback.
    public struct MediaRoute: Decodable, Sendable {
        public let id: Int32
        public let local: String
        public let tailnet: String
    }

    public func openMediaRoute() throws -> MediaRoute {
        guard let tailscale else { throw TailscaleError.badInterfaceHandle }
        var output: UnsafeMutablePointer<CChar>?
        let result = TsnetMoMoMediaOpen(tailscale, &output)
        guard result == 0, let output else { throw TailscaleError.fromPosixErrCode(result, tailscale.getErrorMessage()) }
        defer { free(output) }
        return try JSONDecoder().decode(MediaRoute.self, from: Data(bytes: output, count: strlen(output)))
    }

    public func configureMediaRoute(_ route: MediaRoute, source: String, remote: String) throws {
        guard let tailscale else { throw TailscaleError.badInterfaceHandle }
        let result = TsnetMoMoMediaConfigure(tailscale, route.id, source, remote)
        guard result == 0 else { throw TailscaleError.fromPosixErrCode(result, tailscale.getErrorMessage()) }
    }

    public func closeMediaRoute(_ route: MediaRoute) {
        if let tailscale { _ = TsnetMoMoMediaClose(tailscale, route.id) }
    }

    public func logout() async throws {
        guard let handle = tailscale else { throw TailscaleError.badInterfaceHandle }
        let (result, errMsg): (Int32, String) = await Task.detached {
            let code = TsnetMoMoLogout(handle)
            return (code, code == 0 ? "" : handle.getErrorMessage())
        }.value
        guard result == 0 else { throw TailscaleError.fromPosixErrCode(result, errMsg) }
    }

    public struct ClientProxyConfig: Sendable, Equatable {
        public let address: String
        public let token: String
        public init(address: String, token: String) {
            self.address = address
            self.token = token
        }
    }

    /// Ensures a rebindable 127.0.0.1 HTTP-to-h2c multiplexing bridge for this node.
    /// Rebinds only the loopback listener in <1ms if iOS reclaimed it in background,
    /// without restarting the underlying tsnet.Server.
    public func ensureClientProxy(forceRebind: Bool = false) async throws -> ClientProxyConfig {
        guard let handle = tailscale else { throw TailscaleError.badInterfaceHandle }
        return try await Task.detached {
            let addrBuf = UnsafeMutablePointer<Int8>.allocate(capacity: 64)
            let tokBuf = UnsafeMutablePointer<Int8>.allocate(capacity: 33)
            defer {
                addrBuf.deallocate()
                tokBuf.deallocate()
            }
            let res = TsnetMoMoEnsureClientProxy(handle, forceRebind ? 1 : 0, addrBuf, 64, tokBuf)
            guard res == 0 else {
                throw TailscaleError.fromPosixErrCode(res, handle.getErrorMessage())
            }
            return ClientProxyConfig(address: String(cString: addrBuf), token: String(cString: tokBuf))
        }.value
    }

    /// Triggers Tailscale's in-memory foreground wake sequence (rebind + restun + optional DERP break)
    /// and flushes idle upstream connections without tearing down the node.
    public func wake(breakDERP: Bool = false) async {
        guard let handle = tailscale else { return }
        _ = await Task.detached { TsnetMoMoWake(handle, breakDERP ? 1 : 0) }.value
    }

    /// Runs a LocalAPI ping (`disco` or `TSMP`) through tsnet's in-memory LocalClient.
    public func ping(peer: String, kind: String, timeoutMs: Int32 = 3000) async throws -> Data {
        guard let handle = tailscale else { throw TailscaleError.badInterfaceHandle }
        return try await Task.detached {
            var out: UnsafeMutablePointer<CChar>?
            let res = TsnetMoMoPing(handle, peer, kind, timeoutMs, &out)
            guard res == 0, let out else {
                throw TailscaleError.fromPosixErrCode(res, handle.getErrorMessage())
            }
            defer { free(out) }
            return Data(bytes: out, count: strlen(out))
        }.value
    }

    /// Starts interactive login through tsnet's in-memory LocalClient (no loopback TCP socket).
    public func startLoginInteractiveInMemory() async throws {
        guard let handle = tailscale else { throw TailscaleError.badInterfaceHandle }
        let res = await Task.detached { TsnetMoMoLoginInteractive(handle) }.value
        guard res == 0 else {
            throw TailscaleError.fromPosixErrCode(res, handle.getErrorMessage())
        }
    }

    public struct DirectHTTPMetadata: Decodable, Sendable {
        public let status: Int
        public let contentType: String?
        public let retryAfter: String?
        public let proto: String?

        enum CodingKeys: String, CodingKey {
            case status
            case contentType = "content_type"
            case retryAfter = "retry_after"
            case proto
        }

        public init(status: Int, contentType: String?, retryAfter: String?, proto: String? = nil) {
            self.status = status
            self.contentType = contentType
            self.retryAfter = retryAfter
            self.proto = proto
        }
    }

    /// Native in-memory FFI stream directly over `tsnet.Server.Dial` + Go h2c/h1 lane pools,
    /// bypassing `URLSession`, `CFNetwork`, and `127.0.0.1` loopback TCP listeners completely.
    public final class DirectHTTPStream: @unchecked Sendable {
        public let metadata: DirectHTTPMetadata
        private let lock = NSLock()
        private var streamID: Int32?

        public init(streamID: Int32, metadata: DirectHTTPMetadata) {
            self.streamID = streamID
            self.metadata = metadata
        }

        deinit {
            close()
        }

        public func close() {
            let id: Int32? = lock.withLock {
                defer { streamID = nil }
                return streamID
            }
            if let id {
                _ = TsnetMoMoStreamClose(id)
            }
        }

        public func readChunk(maxBytes: Int = 65536) async throws -> Data? {
            let id: Int32? = lock.withLock { streamID }
            guard let id else { return nil }
            let cap = max(1024, min(maxBytes, 256 * 1024))
            return try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    var buffer = Data(count: cap)
                    let result: Int32 = buffer.withUnsafeMutableBytes { raw in
                        guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return -5 }
                        return TsnetMoMoStreamRead(id, ptr, cap)
                    }
                    if result > 0 {
                        buffer.count = Int(result)
                        return buffer
                    }
                    if result == 0 {
                        return nil
                    }
                    if result == -6, (Task.isCancelled || self.lock.withLock { self.streamID == nil }) {
                        throw CancellationError()
                    }
                    throw TailscaleNode.mapDirectError(result)
                }.value
            } onCancel: {
                self.close()
            }
        }
    }

    nonisolated internal static func mapDirectError(_ code: Int32) -> Error {
        switch code {
        case -2: return URLError(.timedOut)
        case -3: return CancellationError()
        case -4: return URLError(.networkConnectionLost)
        case -5: return URLError(.badURL)
        case -6: return URLError(.cannotConnectToHost)
        default: return URLError(.cannotConnectToHost)
        }
    }

    /// Opens an in-memory FFI HTTP stream directly over Go's h2c/h1 lane pools (zero loopback TCP).
    public func openDirectStream(
        peer: String,
        method: String,
        path: String,
        headers: [String: String],
        body: Data?,
        lane: String,
        resetLane: Bool = false,
        timeoutMs: Int32 = 95_000,
        bodyIdleTimeoutMs: Int32 = 0
    ) async throws -> DirectHTTPStream {
        guard let handle = tailscale else { throw TailscaleError.badInterfaceHandle }
        struct DirectRequestSpec: Encodable {
            let peer: String
            let method: String
            let path: String
            let headers: [String: String]
            let lane: String
            let reset_lane: Bool
            let timeout_ms: Int32
            let body_idle_timeout_ms: Int32
        }
        let spec = DirectRequestSpec(
            peer: peer, method: method, path: path, headers: headers,
            lane: lane, reset_lane: resetLane, timeout_ms: timeoutMs,
            body_idle_timeout_ms: bodyIdleTimeoutMs
        )
        let encoded = try JSONEncoder().encode(spec)
        guard let jsonString = String(data: encoded, encoding: .utf8) else {
            throw URLError(.badURL)
        }
        let bodyCopy = body
        let preallocID = TsnetMoMoStreamAlloc(handle)
        guard preallocID > 0 else {
            throw TailscaleNode.mapDirectError(preallocID)
        }
        let stream = try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                var metaPtr: UnsafeMutablePointer<CChar>?
                let streamID: Int32
                if let bodyCopy, !bodyCopy.isEmpty {
                    streamID = bodyCopy.withUnsafeBytes { raw in
                        let ptr = raw.bindMemory(to: UInt8.self).baseAddress
                        return TsnetMoMoStreamOpenWithID(handle, preallocID, jsonString, ptr, bodyCopy.count, &metaPtr)
                    }
                } else {
                    streamID = TsnetMoMoStreamOpenWithID(handle, preallocID, jsonString, nil, 0, &metaPtr)
                }
                guard streamID > 0, let metaPtr else {
                    if let metaPtr { free(metaPtr) }
                    throw TailscaleNode.mapDirectError(streamID)
                }
                defer { free(metaPtr) }
                do {
                    let metaData = Data(bytes: metaPtr, count: strlen(metaPtr))
                    let metadata = try JSONDecoder().decode(DirectHTTPMetadata.self, from: metaData)
                    return DirectHTTPStream(streamID: streamID, metadata: metadata)
                } catch {
                    _ = TsnetMoMoStreamClose(streamID)
                    throw error
                }
            }.value
        } onCancel: {
            _ = TsnetMoMoStreamClose(preallocID)
        }
        if Task.isCancelled {
            stream.close()
            throw CancellationError()
        }
        return stream
    }

    /// Immediately resets a single lane's (or all lanes' if nil/"*") Go upstream h2c/h1 transport.
    public func resetLane(_ lane: String? = nil) async {
        guard let handle = tailscale else { return }
        let target = lane ?? "*"
        _ = await Task.detached { TsnetMoMoResetLane(handle, target) }.value
    }

    /// Brings up the Tailscale server
    ///
    /// @See tailscale_up in Tailscale.h
    ///
    /// @throws TailscaleError on failure
    public func up() async throws {
        guard let tailscale else {
            throw TailscaleError.badInterfaceHandle
        }

        logger?.log("Bringing Tailscale up :\(tailscale)")
        // up() is locking pending successful login.  Run in a detached task so we
        // don't block the actor.
        let res = await Task.detached { tailscale_up(tailscale) }.value

        guard res == 0 else {
            throw TailscaleError.fromPosixErrCode(res, tailscale.getErrorMessage())
        }
        logger?.log("Brought Tailscale up:\(tailscale)")
    }

    /// Returns the backend status as the JSON encoding of ipnstate.Status —
    /// the same document LocalAPI's /localapi/v0/status serves.
    ///
    /// Unlike reading /status via loopback()'s HTTP server, this goes through
    /// tsnet's in-memory LocalAPI listener: it keeps working when the OS
    /// reclaims the loopback TCP listener from a suspended process (observed
    /// on iOS), where the cached loopback address goes permanently stale.
    ///
    /// @See tailscale_status_json in Tailscale.h
    ///
    /// @throws TailscaleError on failure
    public func statusJSON() async throws -> Data {
        guard let handle = tailscale else {
            throw TailscaleError.badInterfaceHandle
        }
        return try await Task.detached(priority: .utility) {
            var out: UnsafeMutablePointer<CChar>?
            let res = tailscale_status_json(handle, &out)
            guard res == 0, let out else {
                throw TailscaleError.fromPosixErrCode(res, handle.getErrorMessage())
            }
            defer { free(out) }
            return Data(bytes: out, count: strlen(out))
        }.value
    }

    /// Tears down the Tailscale server.
    ///
    /// @See tailscale_down in Tailscale.h
    ///
    /// @throws TailscaleError on failure
    public func down() throws {
        guard let tailscale else {
            throw TailscaleError.badInterfaceHandle
        }
        logger?.log("Taking Tailscale down :\(tailscale)")

        let res = tailscale_up(tailscale)

        guard res == 0 else {
            throw TailscaleError.fromPosixErrCode(res, tailscale.getErrorMessage())
        }
        logger?.log("Took Tailscale down:\(tailscale)")
    }

    /// Returns the addresses on the Tailscale server
    ///
    /// @See tailscale_getips in Tailscale.h
    ///
    /// @returns An ipV4 and ipV5 address tuple
    /// @throws TailscaleError on failure
    public func addrs() async throws -> IPAddresses {
        guard let tailscale else {
            throw TailscaleError.badInterfaceHandle
        }

        let buf = UnsafeMutablePointer<Int8>.allocate(capacity: 128)
        defer {
            buf.deallocate()
        }
        let res = tailscale_getips(tailscale, buf, 128)

        guard res == 0 else {
            throw TailscaleError.fromPosixErrCode(res, tailscale.getErrorMessage())
        }

        let ipList = String(cString: buf)
        return ipList.toIPPair()
    }

    public struct LoopbackConfig: Sendable {
        public let address: String
        public let proxyCredential: String
        public let localAPIKey: String

        public var ip: String? {
            let parts = address.split(separator: ":")
            let addr = parts.first
            guard parts.count == 2, let addr else {
                return nil
            }
            return String(addr)
        }

        public var port: Int? {
            let parts = address.split(separator: ":")
            let port = parts.last
            guard parts.count == 2, let port else {
                return nil
            }
            return Int(port)
        }
    }

    private var loopbackConfig: LoopbackConfig?

    /// Starts and returns the address and credentials of a SOCKS5 proxy which can also
    /// be used to query the localAPI
    public func loopback() throws -> LoopbackConfig {
        guard let tailscale else {
            throw TailscaleError.badInterfaceHandle
        }

        if let loopbackConfig = loopbackConfig {
            return loopbackConfig
        }

        let addrBuf = UnsafeMutablePointer<Int8>.allocate(capacity: 64)
        let proxyCredBuf = UnsafeMutablePointer<Int8>.allocate(capacity: 33)
        let apiCredBuf = UnsafeMutablePointer<Int8>.allocate(capacity: 33)
        defer {
            addrBuf.deallocate()
            proxyCredBuf.deallocate()
            apiCredBuf.deallocate()
        }

        let res = tailscale_loopback(tailscale, addrBuf, 64, proxyCredBuf, apiCredBuf)
        guard res == 0 else {
            throw TailscaleError.fromPosixErrCode(res, tailscale.getErrorMessage())
        }

        loopbackConfig = LoopbackConfig(address: String(cString: addrBuf),
                                        proxyCredential: String(cString: proxyCredBuf),
                                        localAPIKey: String(cString: apiCredBuf))
        return loopbackConfig!

    }
}

// MARK: - IP String list to IPAddresses tuple

enum IPAddrType {
    case v4
    case v6
    case none
}

extension String {
    // tailscale.go sends us the tailnetIPs as a comma separated list.  This will
    // turn them into an IPAddresses tuple
    func toIPPair() -> IPAddresses {
        let ips = self.split(separator: ",").map { String($0) }
        var result: IPAddresses = (nil, nil)
        for ip in ips {
            let type = ip.tsNetIPAddrType()
            switch type {
            case .v4:
                result.ip4 = ip
            case .v6:
                result.ip6 = ip
            case .none:
                break
            }
        }
        return result
    }


    // This can be naive since the backend is only vending well
    // formed IPs to us.
    func tsNetIPAddrType() -> IPAddrType {
        if self.contains(".") {
            return .v4
        } else if self.contains(":") {
            return .v6
        }
        return .none
    }
}



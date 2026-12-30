// Copyright (c) Tailscale Inc & AUTHORS. SPDX-License-Identifier: BSD-3-Clause
import Foundation

public let kDefaultControlURL = "https://controlplane.tailscale.com"

public struct Configuration: Sendable {
    public let hostName: String, path: String, authKey: String?, controlURL: String, ephemeral: Bool
    public init(hostName: String, path: String, authKey: String?, controlURL: String, ephemeral: Bool = false) {
        self.hostName = hostName; self.path = path; self.authKey = authKey; self.controlURL = controlURL; self.ephemeral = ephemeral
    }
}

public enum NetProtocol: String { case tcp = "tcp", udp = "udp" }
public typealias IPAddresses = (ip4: String?, ip6: String?)

public actor TailscaleNode {
    private static let blockingFFIQueue = DispatchQueue(label: "com.tailscale.kit.blocking-ffi", qos: .utility, attributes: .concurrent)

    private nonisolated static func runBlockingFFI<T: Sendable>(qos: DispatchQoS = .utility, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in
            blockingFFIQueue.async(qos: qos) { do { c.resume(returning: try work()) } catch { c.resume(throwing: error) } }
        }
    }

    private nonisolated static func runBlockingFFI<T: Sendable>(qos: DispatchQoS = .utility, _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in blockingFFIQueue.async(qos: qos) { c.resume(returning: work()) } }
    }

    public nonisolated static func create(config: Configuration, logger: LogSink?) async throws -> TailscaleNode {
        try await runBlockingFFI(qos: .userInitiated) { try TailscaleNode(config: config, logger: logger) }
    }

    public nonisolated static func configureProxy(mode: String, address: String = "") throws {
        guard TsnetMoMoSetProxy(mode, address) == 0 else { throw TailscaleError.invalidProxyAddress }
    }

    @discardableResult
    public nonisolated static func configureCrashLog(path: String) -> Bool { TsnetMoMoSetCrashLogPath(path) == 0 }

    public private(set) var tailscale: TailscaleHandle?
    private let logger: LogSink?
    private var loopbackConfig: LoopbackConfig?

    public init(config: Configuration, logger: LogSink?) throws {
        self.logger = logger ?? BlackholeLogger()
        let handle = tailscale_new()
        guard handle >= 0 else { throw TailscaleError.badInterfaceHandle }
        self.tailscale = handle
        if let fd = logger?.logFileHandle { tailscale_set_logfd(handle, fd) }
        if let authKey = config.authKey { tailscale_set_authkey(handle, authKey) }
        tailscale_set_hostname(handle, config.hostName)
        tailscale_set_dir(handle, config.path)
        tailscale_set_control_url(handle, config.controlURL)
        tailscale_set_ephemeral(handle, config.ephemeral ? 1 : 0)
        let res = tailscale_start(handle)
        guard res == 0 else { throw TailscaleError.fromPosixErrCode(res, handle.getErrorMessage()) }
    }

    deinit { if let tailscale { tailscale_close(tailscale) } }

    public func close() async throws {
        guard let handle = tailscale else { throw TailscaleError.badInterfaceHandle }
        self.tailscale = nil; loopbackConfig = nil
        let code = await Self.runBlockingFFI { tailscale_close(handle) }
        guard code == 0 else { throw TailscaleError.fromPosixErrCode(code, "tailscale_close failed (\(code))") }
    }

    public func serveLoopbackHTTP(port: Int32) throws {
        guard let tailscale else { throw TailscaleError.badInterfaceHandle }
        let r = TsnetMoMoServe(tailscale, port)
        guard r == 0 else { throw TailscaleError.fromPosixErrCode(r, tailscale.getErrorMessage()) }
    }

    public func stopServing() { if let tailscale { _ = TsnetMoMoStopServe(tailscale) } }

    public struct MediaRoute: Decodable, Sendable { public let id: Int32, local: String, tailnet: String }

    public func openMediaRoute() throws -> MediaRoute {
        guard let tailscale else { throw TailscaleError.badInterfaceHandle }
        var out: UnsafeMutablePointer<CChar>?
        let r = TsnetMoMoMediaOpen(tailscale, &out)
        guard r == 0, let out else { throw TailscaleError.fromPosixErrCode(r, tailscale.getErrorMessage()) }
        defer { free(out) }
        return try JSONDecoder().decode(MediaRoute.self, from: Data(bytes: out, count: strlen(out)))
    }

    public func configureMediaRoute(_ route: MediaRoute, source: String, remote: String) throws {
        guard let tailscale else { throw TailscaleError.badInterfaceHandle }
        let r = TsnetMoMoMediaConfigure(tailscale, route.id, source, remote)
        guard r == 0 else { throw TailscaleError.fromPosixErrCode(r, tailscale.getErrorMessage()) }
    }

    public func closeMediaRoute(_ route: MediaRoute) { if let tailscale { _ = TsnetMoMoMediaClose(tailscale, route.id) } }

    public func logout() async throws {
        guard let h = tailscale else { throw TailscaleError.badInterfaceHandle }
        let (r, msg): (Int32, String) = await Self.runBlockingFFI { let c = TsnetMoMoLogout(h); return (c, c == 0 ? "" : h.getErrorMessage()) }
        guard r == 0 else { throw TailscaleError.fromPosixErrCode(r, msg) }
    }

    public func wake(breakDERP: Bool = false) async {
        guard let h = tailscale else { return }
        _ = await Self.runBlockingFFI { TsnetMoMoWake(h, breakDERP ? 1 : 0) }
    }

    /// Opens a TCP connection to `address` ("ip:port") and returns its descriptor, which the caller
    /// closes. There is no time limit.
    public func dial(_ address: String) async throws -> Int32 {
        guard let handle = tailscale else { throw TailscaleError.badInterfaceHandle }
        return try await Self.runBlockingFFI(qos: .userInitiated) {
            var connection: TailscaleConnection = 0
            let res = tailscale_dial(handle, NetProtocol.tcp.rawValue, address, &connection)
            guard res == 0 else { throw TailscaleError.fromPosixErrCode(res, handle.getErrorMessage()) }
            return connection
        }
    }

    public func startLoginInteractiveInMemory() async throws {
        guard let h = tailscale else { throw TailscaleError.badInterfaceHandle }
        let r = await Self.runBlockingFFI(qos: .userInitiated) { TsnetMoMoLoginInteractive(h) }
        guard r == 0 else { throw TailscaleError.fromPosixErrCode(r, h.getErrorMessage()) }
    }

    public struct DirectHTTPMetadata: Decodable, Sendable {
        public let status: Int, contentType: String?, retryAfter: String?, proto: String?
        enum CodingKeys: String, CodingKey { case status, contentType = "content_type", retryAfter = "retry_after", proto }
        public init(status: Int, contentType: String?, retryAfter: String?, proto: String? = nil) {
            self.status = status; self.contentType = contentType; self.retryAfter = retryAfter; self.proto = proto
        }
    }

    public final class DirectHTTPStream: @unchecked Sendable {
        public let metadata: DirectHTTPMetadata
        private let lock = NSLock()
        private var streamID: Int32?

        public init(streamID: Int32, metadata: DirectHTTPMetadata) { self.streamID = streamID; self.metadata = metadata }
        deinit { close() }

        public func close() {
            if let id: Int32 = lock.withLock({ defer { streamID = nil }; return streamID }) { _ = TsnetMoMoStreamClose(id) }
        }

        private final class ReadBox: @unchecked Sendable {
            let cont: CheckedContinuation<Data?, Error>, stream: DirectHTTPStream
            init(_ c: CheckedContinuation<Data?, Error>, _ s: DirectHTTPStream) { cont = c; stream = s }
        }

        public func readChunk(maxBytes: Int = 65536) async throws -> Data? {
            guard let id: Int32 = lock.withLock({ streamID }) else { return nil }
            let cap = max(1024, min(maxBytes, 256 * 1024))
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data?, Error>) in
                    let ctx = Unmanaged.passRetained(ReadBox(c, self)).toOpaque()
                    TsnetMoMoStreamReadAsync(id, cap, ctx) { rawCtx, result, ptr in
                        guard let rawCtx else { if let ptr { free(ptr) }; return }
                        let box = Unmanaged<ReadBox>.fromOpaque(rawCtx).takeRetainedValue()
                        if result > 0, let ptr { box.cont.resume(returning: Data(bytesNoCopy: ptr, count: Int(result), deallocator: .free)); return }
                        if let ptr { free(ptr) }
                        if result == 0 { box.cont.resume(returning: nil) }
                        else if result == -6, box.stream.lock.withLock({ box.stream.streamID == nil }) { box.cont.resume(throwing: CancellationError()) }
                        else { box.cont.resume(throwing: TailscaleNode.mapDirectError(result)) }
                    }
                }
            } onCancel: { self.close() }
        }
    }

    private final class OpenBox: @unchecked Sendable {
        let cont: CheckedContinuation<DirectHTTPStream, Error>
        init(_ c: CheckedContinuation<DirectHTTPStream, Error>) { cont = c }
    }

    nonisolated internal static func mapDirectError(_ code: Int32) -> Error {
        switch code {
        case -2: URLError(.timedOut)
        case -3: CancellationError()
        case -4: URLError(.networkConnectionLost)
        case -5: URLError(.badURL)
        default: URLError(.cannotConnectToHost)
        }
    }

    public func openDirectStream(peer: String, method: String, path: String, headers: [String: String], body: Data?,
                                 lane: String, resetLane: Bool = false, timeoutMs: Int32 = 95_000, bodyIdleTimeoutMs: Int32 = 0) async throws -> DirectHTTPStream {
        guard let handle = tailscale else { throw TailscaleError.badInterfaceHandle }
        struct Spec: Encodable {
            let peer, method, path: String; let headers: [String: String]; let lane: String
            let reset_lane: Bool; let timeout_ms, body_idle_timeout_ms: Int32
        }
        guard let json = String(data: try JSONEncoder().encode(Spec(peer: peer, method: method, path: path, headers: headers, lane: lane,
                                                                    reset_lane: resetLane, timeout_ms: timeoutMs, body_idle_timeout_ms: bodyIdleTimeoutMs)), encoding: .utf8) else {
            throw URLError(.badURL)
        }
        let preID = TsnetMoMoStreamAlloc(handle)
        guard preID > 0 else { throw Self.mapDirectError(preID) }
        let stream = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<DirectHTTPStream, Error>) in
                let ctx = Unmanaged.passRetained(OpenBox(c)).toOpaque()
                let cb: TsnetMoMoStreamOpenCallback = { rawCtx, sid, metaPtr in
                    defer { if let metaPtr { free(metaPtr) } }
                    guard let rawCtx else { if sid > 0 { _ = TsnetMoMoStreamClose(sid) }; return }
                    let box = Unmanaged<OpenBox>.fromOpaque(rawCtx).takeRetainedValue()
                    guard sid > 0, let metaPtr else { box.cont.resume(throwing: TailscaleNode.mapDirectError(sid)); return }
                    do {
                        let meta = try JSONDecoder().decode(DirectHTTPMetadata.self, from: Data(bytes: metaPtr, count: strlen(metaPtr)))
                        box.cont.resume(returning: DirectHTTPStream(streamID: sid, metadata: meta))
                    } catch { _ = TsnetMoMoStreamClose(sid); box.cont.resume(throwing: error) }
                }
                if let body, !body.isEmpty {
                    body.withUnsafeBytes { TsnetMoMoStreamOpenAsync(handle, preID, json, $0.bindMemory(to: UInt8.self).baseAddress, body.count, ctx, cb) }
                } else {
                    TsnetMoMoStreamOpenAsync(handle, preID, json, nil, 0, ctx, cb)
                }
            }
        } onCancel: { _ = TsnetMoMoStreamClose(preID) }
        if Task.isCancelled { stream.close(); throw CancellationError() }
        return stream
    }

    public func up() async throws {
        guard let h = tailscale else { throw TailscaleError.badInterfaceHandle }
        let r = await Self.runBlockingFFI { tailscale_up(h) }
        guard r == 0 else { throw TailscaleError.fromPosixErrCode(r, h.getErrorMessage()) }
    }

    public func statusJSON() async throws -> Data {
        guard let h = tailscale else { throw TailscaleError.badInterfaceHandle }
        return try await Self.runBlockingFFI {
            var out: UnsafeMutablePointer<CChar>?
            let r = tailscale_status_json(h, &out)
            guard r == 0, let out else { throw TailscaleError.fromPosixErrCode(r, h.getErrorMessage()) }
            defer { free(out) }
            return Data(bytes: out, count: strlen(out))
        }
    }

    public func addrs() async throws -> IPAddresses {
        guard let h = tailscale else { throw TailscaleError.badInterfaceHandle }
        let raw: String = try await Self.runBlockingFFI {
            let buf = UnsafeMutablePointer<Int8>.allocate(capacity: 128); defer { buf.deallocate() }
            let r = tailscale_getips(h, buf, 128)
            guard r == 0 else { throw TailscaleError.fromPosixErrCode(r, h.getErrorMessage()) }
            return String(cString: buf)
        }
        var ip4: String?, ip6: String?
        for ip in raw.split(separator: ",").map(String.init) {
            if ip.contains(".") { ip4 = ip } else if ip.contains(":") { ip6 = ip }
        }
        return (ip4, ip6)
    }

    public struct LoopbackConfig: Sendable {
        public let address: String, proxyCredential: String, localAPIKey: String
        public var ip: String? { let p = address.split(separator: ":"); return p.count == 2 ? String(p[0]) : nil }
        public var port: Int? { let p = address.split(separator: ":"); return p.count == 2 ? Int(p[1]) : nil }
    }

    public func loopback() throws -> LoopbackConfig {
        guard let h = tailscale else { throw TailscaleError.badInterfaceHandle }
        if let cfg = loopbackConfig { return cfg }
        let a = UnsafeMutablePointer<Int8>.allocate(capacity: 64), p = UnsafeMutablePointer<Int8>.allocate(capacity: 33), k = UnsafeMutablePointer<Int8>.allocate(capacity: 33)
        defer { a.deallocate(); p.deallocate(); k.deallocate() }
        let r = tailscale_loopback(h, a, 64, p, k)
        guard r == 0 else { throw TailscaleError.fromPosixErrCode(r, h.getErrorMessage()) }
        let cfg = LoopbackConfig(address: String(cString: a), proxyCredential: String(cString: p), localAPIKey: String(cString: k))
        loopbackConfig = cfg; return cfg
    }
}

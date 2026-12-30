import CryptoKit
import Foundation

/// Shared relay-e2e/v1 AEAD + WebSocket primitives shared by client (`RelayTransport`) and Mac host (`NativeRelayHost`).
struct RelayAEAD: Sendable {
    static let protocolName = "relay-e2e/v1"
    var sendKey: SymmetricKey?
    var receiveKey: SymmetricKey?
    private var sent: UInt64 = 0
    private var received: UInt64?

    static func derive(secret: SharedSecret, code: String, transcript: Data, label: String) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(code.utf8),
            sharedInfo: Data((label + "|").utf8) + transcript,
            outputByteCount: 32
        )
    }

    static func equalConstantTime(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    mutating func seal(_ frame: RelayFrame) throws -> Data {
        guard let sendKey, sent < UInt64.max else { throw RelayError.protocolFailure }
        var be = sent.bigEndian
        let iv = Data(repeating: 0, count: 4) + withUnsafeBytes(of: &be) { Data($0) }
        sent += 1
        let box = try AES.GCM.seal(JSONEncoder().encode(frame), using: sendKey, nonce: AES.GCM.Nonce(data: iv))
        return iv + box.ciphertext + box.tag
    }

    mutating func open(_ data: Data) throws -> RelayFrame {
        guard let receiveKey, data.count >= 28, data.prefix(4) == Data(repeating: 0, count: 4) else {
            throw RelayError.protocolFailure
        }
        let counter = data.dropFirst(4).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard received == nil || counter > received! else { throw RelayError.protocolFailure }
        let plain = try AES.GCM.open(try AES.GCM.SealedBox(combined: data), using: receiveKey)
        received = counter
        return try JSONDecoder().decode(RelayFrame.self, from: plain)
    }
}

/// Native relay-e2e/v1 initiator (phone client).
struct RelayCipher {
    static let protocolName = RelayAEAD.protocolName
    private let privateKey = P256.KeyAgreement.PrivateKey()
    private let nonce = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    private let code: String
    private var aead = RelayAEAD()

    init(code: String) { self.code = code }

    static func routingToken(code: String) -> String {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
            salt: Data((protocolName + "/routing").utf8), info: Data(), outputByteCount: 16
        ).withUnsafeBytes { Data($0).relayBase64URL }
    }

    func hello() -> RelayFrame {
        RelayFrame(t: "hi", epk: privateKey.publicKey.x963Representation.relayBase64URL, n: nonce.relayBase64URL)
    }

    mutating func accept(_ frame: RelayFrame) throws -> RelayFrame {
        guard aead.sendKey == nil, frame.t == "hi",
              let epk = frame.epk, let n = frame.n, let cr = frame.cr,
              let peerPub = Data(relayBase64URL: epk), peerPub.count == 65,
              let peerNonce = Data(relayBase64URL: n), peerNonce.count == 16,
              let confirm = Data(relayBase64URL: cr), confirm.count == 32 else { throw RelayError.authentication }
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: try P256.KeyAgreement.PublicKey(x963Representation: peerPub))
        let transcript = Data(SHA256.hash(data: Data(Self.protocolName.utf8) + privateKey.publicKey.x963Representation + peerPub + nonce + peerNonce))
        let expected = RelayAEAD.derive(secret: secret, code: code, transcript: transcript, label: "confirm-r").withUnsafeBytes { Data($0) }
        guard RelayAEAD.equalConstantTime(expected, confirm) else { throw RelayError.authentication }
        aead.sendKey = RelayAEAD.derive(secret: secret, code: code, transcript: transcript, label: "c2s")
        aead.receiveKey = RelayAEAD.derive(secret: secret, code: code, transcript: transcript, label: "s2c")
        let ci = RelayAEAD.derive(secret: secret, code: code, transcript: transcript, label: "confirm-i").withUnsafeBytes { Data($0) }
        return RelayFrame(t: "ok", ci: ci.relayBase64URL)
    }

    mutating func seal(_ frame: RelayFrame) throws -> Data { try aead.seal(frame) }
    mutating func open(_ data: Data) throws -> RelayFrame { try aead.open(data) }
}

/// Native relay-e2e/v1 responder (Mac host).
public struct RelayResponderCipher: Sendable {
    private let code: String
    private var aead = RelayAEAD()
    private var expectedCI: Data?
    public private(set) var isReady = false

    public init(code: String) { self.code = code }
    public static func routingToken(code: String) -> String { RelayCipher.routingToken(code: code) }
    public static func tokenHash(code: String) -> String {
        SHA256.hash(data: Data(routingToken(code: code).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public mutating func handshake(_ frame: RelayFrame) throws -> RelayFrame? {
        guard !isReady else { throw RelayError.protocolFailure }
        if aead.receiveKey == nil && frame.t == "hi" {
            guard let epk = frame.epk, let n = frame.n,
                  let peerPub = Data(relayBase64URL: epk), peerPub.count == 65,
                  let peerNonce = Data(relayBase64URL: n), peerNonce.count == 16 else { throw RelayError.authentication }
            let priv = P256.KeyAgreement.PrivateKey()
            let ownPub = priv.publicKey.x963Representation
            let ownNonce = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
            let secret = try priv.sharedSecretFromKeyAgreement(with: try P256.KeyAgreement.PublicKey(x963Representation: peerPub))
            let transcript = Data(SHA256.hash(data: Data(RelayAEAD.protocolName.utf8) + peerPub + ownPub + peerNonce + ownNonce))
            aead.receiveKey = RelayAEAD.derive(secret: secret, code: code, transcript: transcript, label: "c2s")
            aead.sendKey = RelayAEAD.derive(secret: secret, code: code, transcript: transcript, label: "s2c")
            expectedCI = RelayAEAD.derive(secret: secret, code: code, transcript: transcript, label: "confirm-i").withUnsafeBytes { Data($0) }
            let cr = RelayAEAD.derive(secret: secret, code: code, transcript: transcript, label: "confirm-r").withUnsafeBytes { Data($0) }
            return RelayFrame(t: "hi", epk: ownPub.relayBase64URL, n: ownNonce.relayBase64URL, cr: cr.relayBase64URL)
        }
        if aead.receiveKey != nil && frame.t == "ok" {
            guard let ci = frame.ci, let raw = Data(relayBase64URL: ci), let expectedCI,
                  RelayAEAD.equalConstantTime(raw, expectedCI) else { throw RelayError.authentication }
            isReady = true; self.expectedCI = nil
            return nil
        }
        throw RelayError.protocolFailure
    }

    public mutating func seal(_ frame: RelayFrame) throws -> Data {
        guard isReady else { throw RelayError.protocolFailure }
        return try aead.seal(frame)
    }

    public mutating func open(_ data: Data) throws -> RelayFrame {
        guard isReady else { throw RelayError.protocolFailure }
        return try aead.open(data)
    }
}

public struct RelayFrame: Codable, Sendable {
    public var t: String
    public var id: String? = nil, epk: String? = nil, n: String? = nil, cr: String? = nil, ci: String? = nil
    public var method: String? = nil, path: String? = nil, headers: [String: String]? = nil
    public var b: String? = nil, status: Int? = nil, message: String? = nil

    public init(t: String, id: String? = nil, epk: String? = nil, n: String? = nil, cr: String? = nil, ci: String? = nil,
                method: String? = nil, path: String? = nil, headers: [String: String]? = nil, b: String? = nil, status: Int? = nil, message: String? = nil) {
        self.t = t; self.id = id; self.epk = epk; self.n = n; self.cr = cr; self.ci = ci
        self.method = method; self.path = path; self.headers = headers; self.b = b; self.status = status; self.message = message
    }
}

extension Data {
    var relayBase64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    init?(relayBase64URL value: String) {
        self.init(base64Encoded: value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4 - value.count % 4) % 4))
    }
}

public enum RelayError: Error, LocalizedError, TransientTransportError {
    case invalidConfiguration, authentication, protocolFailure, requestTooLarge, unavailable
    public var isTransientTransportFailure: Bool { self == .unavailable || self == .protocolFailure }
    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: String(localized: "中继配置无效，请重新扫描 Mac 配对码。")
        case .authentication: String(localized: "中继加密验证失败，请重新配对。")
        case .protocolFailure: String(localized: "中继加密连接异常，正在自动重连。")
        case .requestTooLarge: String(localized: "此请求超过中继的 8 MB 限制。")
        case .unavailable: String(localized: "暂时无法通过中继连接 Mac，请稍后重试。")
        }
    }
}

// MARK: - Shared Relay Wire Helpers

func relayValidateEndpoint(_ endpoint: URL, code: String, allowInsecureLoopback: Bool) throws {
    let loopback = allowInsecureLoopback && endpoint.scheme == "http" && endpoint.host == "127.0.0.1"
    guard endpoint.scheme == "https" || loopback, endpoint.host != nil,
          endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
          endpoint.path.isEmpty || endpoint.path == "/",
          code.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
          Data(relayBase64URL: code)?.count == 32 else { throw RelayError.invalidConfiguration }
}

/// Thread-safe bounded-fairness 2-class priority FIFO async serializer with permanent `drain()` shutdown, shared by `NativeRelayHost` and `RelayTransport`.
final class RelayAsyncLock: @unchecked Sendable {
    private let mu = NSLock()
    private let maxConsecutiveHigh: Int
    private var held = false
    private var closed = false
    private var consecutiveHigh = 0
    private var highWaiters: [CheckedContinuation<Void, Never>] = []
    private var lowWaiters: [CheckedContinuation<Void, Never>] = []

    init(maxConsecutiveHigh: Int = 8) { self.maxConsecutiveHigh = max(1, maxConsecutiveHigh) }

    func acquire(highPriority: Bool = true) async {
        let immediate: Bool = mu.withLock {
            if closed { return true }
            if !held { held = true; return true }
            return false
        }
        if immediate { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = mu.withLock {
                if closed { return true }
                if !held { held = true; return true }
                if highPriority { highWaiters.append(c) } else { lowWaiters.append(c) }
                return false
            }
            if resumeNow { c.resume() }
        }
    }

    func release() {
        let toResume: [CheckedContinuation<Void, Never>] = mu.withLock {
            if closed {
                held = false; consecutiveHigh = 0
                let pending = highWaiters + lowWaiters
                highWaiters.removeAll(); lowWaiters.removeAll()
                return pending
            }
            if !highWaiters.isEmpty && (lowWaiters.isEmpty || consecutiveHigh < maxConsecutiveHigh) {
                consecutiveHigh = lowWaiters.isEmpty ? 0 : consecutiveHigh + 1
                return [highWaiters.removeFirst()]
            }
            if !lowWaiters.isEmpty {
                consecutiveHigh = 0
                return [lowWaiters.removeFirst()]
            }
            consecutiveHigh = 0
            held = false
            return []
        }
        for c in toResume { c.resume() }
    }

    func drain() {
        let toResume: [CheckedContinuation<Void, Never>] = mu.withLock {
            closed = true; held = false; consecutiveHigh = 0
            let pending = highWaiters + lowWaiters
            highWaiters.removeAll(); lowWaiters.removeAll()
            return pending
        }
        for c in toResume { c.resume() }
    }
}

/// Single shared bounded WebSocket ping helper used by both `NativeRelayHost` and `RelayTransport`.
func relaySendWebSocketPing(socket: URLSessionWebSocketTask, seconds: Double) async -> Bool {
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
    let race = PingRaceState()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { cont in
            let timer = Task { do { try await Task.sleep(for: .seconds(seconds)) } catch { return }; race.finish(false) }
            if race.attach(cont, timer: timer) { socket.sendPing { race.finish($0 == nil) } }
        }
    } onCancel: { race.finish(false) }
}

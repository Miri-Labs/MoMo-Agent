#if os(iOS) || os(macOS)
import Foundation

/// Where the conversation runs. The file is copied into the data container by hand; no build carries one.
public struct VoiceLinkConfiguration: Codable, Sendable {
    public let host: String
    public let port: UInt16
    public let token: String

    public init(host: String, port: UInt16, token: String) {
        self.host = host
        self.port = port
        self.token = token
    }

    /// Nil when the file is missing, which leaves the feature off.
    public static func load(from url: URL) throws -> Self? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

/// One type byte, a 4-byte big-endian length, and the payload. `Tools/VoiceDesk/phone.py` is the
/// other end and lists every message.
struct VoiceLinkMessage: Equatable, Sendable {
    static let headerLength = 5
    static let maximumPayload = 1 << 20

    let kind: Character
    var payload = Data()

    var encoded: Data {
        var data = Data([kind.asciiValue!])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { data.append(contentsOf: $0) }
        return data + payload
    }
}

/// Owns a connected socket. Reads on its own thread and writes on its own queue, because both block.
final class VoiceLinkConnection: @unchecked Sendable {
    /// Finishes when either side closes or the stream is malformed.
    let messages: AsyncStream<VoiceLinkMessage>
    private let descriptor: Int32
    private let state = State()
    private let writes = DispatchQueue(label: "com.momoagent.voice-link.write", qos: .userInitiated)

    init(descriptor: Int32) {
        self.descriptor = descriptor
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let pair = AsyncStream<VoiceLinkMessage>.makeStream()
        messages = pair.stream
        let writes = writes, state = state
        let thread = Thread {
            while let message = Self.readMessage(descriptor) { pair.continuation.yield(message) }
            pair.continuation.finish()
            state.end(descriptor)
            // After the last write, so that a reused descriptor number is never written to.
            writes.async { Darwin.close(descriptor) }
        }
        thread.name = "voice-link-read"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Returns at once. A failed write ends the connection, which `messages` reports.
    func send(_ message: VoiceLinkMessage) {
        writes.async { [descriptor, state] in
            guard !state.ended else { return }
            if !Self.write(message.encoded, to: descriptor) { state.end(descriptor) }
        }
    }

    /// The reader notices, and releases the descriptor.
    func close() { state.end(descriptor) }

    /// Shuts the socket down once, and never after its descriptor may have been released.
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var isEnded = false
        var ended: Bool { lock.withLock { isEnded } }
        func end(_ descriptor: Int32) {
            lock.withLock {
                if !isEnded { shutdown(descriptor, SHUT_RDWR) }
                isEnded = true
            }
        }
    }

    private static func readMessage(_ descriptor: Int32) -> VoiceLinkMessage? {
        guard let header = read(VoiceLinkMessage.headerLength, from: descriptor) else { return nil }
        let length = header.dropFirst().reduce(0) { $0 << 8 | Int($1) }
        guard length <= VoiceLinkMessage.maximumPayload, let payload = read(length, from: descriptor) else { return nil }
        return VoiceLinkMessage(kind: Character(UnicodeScalar(header[0])), payload: payload)
    }

    private static func read(_ count: Int, from descriptor: Int32) -> Data? {
        var data = Data(count: count)
        var done = 0
        while done < count {
            let result = data.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress! + done, count - done) }
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { return nil }
            done += result
        }
        return data
    }

    private static func write(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let result = Darwin.write(descriptor, bytes.baseAddress! + done, bytes.count - done)
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { return false }
                done += result
            }
            return true
        }
    }
}
#endif

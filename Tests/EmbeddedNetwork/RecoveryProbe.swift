import Foundation
import Darwin
import TailscaleKit

/// Uses two real SDK nodes and a synthetic control server; no user account or phone data.
@main struct RecoveryProbe {
    enum Check: Error { case failed(String) }

    @MainActor static func main() async throws {
        signal(SIGPIPE, SIG_IGN)
        let control = CommandLine.arguments[1]
        let root = URL(fileURLWithPath: CommandLine.arguments[2])
        let port = Int32(CommandLine.arguments[3])!
        let server = try TailscaleNode(config: Configuration(hostName: "recovery-server",
            path: root.appendingPathComponent("server").path, authKey: nil, controlURL: control), logger: nil)
        let client = EmbeddedTailnet(directory: root.appendingPathComponent("client"), device: "test", controlURL: control)
        do {
            try await server.up()
            try await server.serveLoopbackHTTP(port: port)
            let address = try await server.addrs().ip4!
            let url = URL(string: "http://\(address):8767/")!
            @Sendable func check(_ passed: Bool, _ message: String) throws {
                guard passed else { throw Check.failed(message) }
            }
            @Sendable func read(lane: TailnetLane = .bulk) async throws {
                var req = URLRequest(url: url)
                req.timeoutInterval = 4
                let stream = try await client.openDirectByteStream(req, lane: lane)
                defer { stream.cancel() }
                try check(stream.status == 200, "Private HTTP failed with \(stream.status)")
            }
            try await client.start()
            let enrollmentDeadline = ContinuousClock.now.advanced(by: .seconds(15))
            while client.state != "Running" {
                try check(ContinuousClock.now < enrollmentDeadline, "Fixture client did not finish enrollment")
                try await Task.sleep(for: .milliseconds(100))
                await client.refreshStatus()
            }
            try await read(lane: .bulk)
            let missingPeer = Task {
                _ = try await client.openDirectByteStream(URLRequest(url: URL(string: "http://100.127.255.254:8767/")!), lane: .bulk)
            }
            try await Task.sleep(for: .milliseconds(300))
            missingPeer.cancel()
            do {
                _ = try await missingPeer.value
                throw Check.failed("Cold request dialed before peer was mapped")
            } catch is CancellationError {}

            let generation = client.generation
            let addressBefore = client.address
            for _ in 0..<5 {
                client.resumeForForeground(peer: address)
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for _ in 0..<8 {
                        group.addTask { try await read(lane: .interactive) }
                    }
                    try await group.waitForAll()
                }
                try check(client.generation == generation, "Foreground restarted a healthy node")
            }
            client.peerMapTimeout = .milliseconds(250)
            for _ in 0..<3 {
                do {
                    _ = try await client.openDirectByteStream(URLRequest(url: URL(string: "http://100.127.255.254:8767/")!), lane: .bulk)
                    throw Check.failed("An unmapped peer was dialed")
                } catch let error as URLError where error.code == .notConnectedToInternet {}
            }
            try await read(lane: .interactive)

            // Drop the remote HTTP listener while both tailnet nodes remain healthy.
            await server.stopServing()
            for _ in 0..<4 {
                do {
                    try await read(lane: .bulk)
                    throw Check.failed("Offline Mac accepted a request")
                } catch is URLError {}
                try check(client.generation == generation, "Peer outage restarted a healthy local node")
            }
            try await server.serveLoopbackHTTP(port: port)
            try await read(lane: .interactive)
            try check(client.address == addressBefore, "Recovery changed the paired node address")

            try await client.logout()
            do {
                try await read(lane: .interactive)
                throw Check.failed("Logout was undone by a network request")
            } catch TailnetError.loginRequired {}
            print("PASS: direct FFI recovery probe verified")
        } catch {
            await client.close(); try? await server.close()
            throw error
        }
        await client.close(); try await server.close()
    }
}

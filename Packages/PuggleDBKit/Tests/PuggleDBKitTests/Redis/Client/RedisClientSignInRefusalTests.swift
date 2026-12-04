import Foundation
import Testing
@testable import PuggleDBKit

/// A server with no room for another connection writes its error as soon as it takes one, then closes it, before it
/// reads the handshake: however the client meets that, the sentence says so. On a stream the test scripts, so no network
/// timing is involved.
@Suite("Redis client sign-in refusals", .timeLimit(.minutes(1)))
struct RedisClientSignInRefusalTests {
    @Test("A full server’s error, written before the handshake, says the server has no room whether it’s read before the handshake starts, after the network says the connection ended (also when the reader gets to it seconds later, as on a busy Mac), or after the network refuses the handshake’s write: catches a full server reported as an unasked reply or as a lost connection",
          arguments: FullRedisServerStream.Order.allCases)
    func fullServer(order: FullRedisServerStream.Order) async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let full = FullRedisServerStream(order: order)
        var connector = RedisClientConnector.scripted()
        connector.streamWrapper = { real in
            real.close()
            return full
        }
        let refused = await #expect(throws: DatabaseError.self) {
            _ = try await connector.test(server.request()) { step in
                // The handshake starts only once the client has read the error and the end.
                if order == .readFirst, step.kind == .authenticating, step.outcome == .running { full.waitUntilRead() }
            }
        }
        #expect(refused?.errorDescription?.contains("has no room for another connection (max number of clients reached)") == true,
                "\(refused?.errorDescription ?? "")")
        #expect(full.receives > 0)
    }
}

/// A full server’s side of one connection: “-ERR max number of clients reached”, then the end, met as `order` says.
final class FullRedisServerStream: RedisClientStream, @unchecked Sendable {
    /// When the client meets the server’s error.
    enum Order: String, CaseIterable, Sendable {
        /// Its reader takes the error and the end before the handshake starts.
        case readFirst
        /// The network says the connection has ended before the reader has taken anything.
        case endedFirst
        /// As `endedFirst`, but the reader gets the error two seconds after the network said so, as on a busy Mac.
        case endedFirstReaderLate
        /// The network refuses the handshake’s write before the reader has taken anything.
        case refusedWrite
    }

    // Unchecked: mutable state is only touched under `lock`.
    private let lock = NSLock()
    private let order: Order
    /// Whether the reader may take the error: at once, or once the client has met the end.
    private var readable: Bool
    private var errorTaken = false
    private var endTaken = false
    private var closed = false
    private var receiving: CheckedContinuation<[UInt8], any Error>?
    private var receiveCount = 0
    private var opensLater = false
    private static let error = Array("-ERR max number of clients reached\r\n".utf8)
    private static let end = DatabaseError.connection(message: "127.0.0.1:6379 closed the connection.")

    init(order: Order) {
        self.order = order
        readable = order == .readFirst
    }

    var tlsVersion: String? { nil }

    /// How many times the reader asked for bytes.
    var receives: Int { lock.withLock { receiveCount } }

    var hasEnded: Bool {
        switch order {
        case .endedFirst:
            // Asking is what the client does when it meets the end; the error is there to read after it.
            open()
            return true
        case .endedFirstReaderLate:
            openLater()
            return true
        case .readFirst, .refusedWrite:
            return lock.withLock { closed || endTaken }
        }
    }

    func send(_ bytes: [UInt8]) async throws {
        guard order == .refusedWrite else { return }
        open()
        throw DatabaseError.connection(message: "The connection to 127.0.0.1:6379 failed: the network refused the write.")
    }

    func receive() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            let ready = lock.withLock { () -> Result<[UInt8], any Error>? in
                receiveCount += 1
                if !errorTaken, readable {
                    errorTaken = true
                    return .success(Self.error)
                }
                if errorTaken || closed {
                    endTaken = true
                    return .failure(Self.end)
                }
                receiving = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    func close() {
        let waiting = lock.withLock { () -> CheckedContinuation<[UInt8], any Error>? in
            closed = true
            defer { receiving = nil }
            return receiving
        }
        waiting?.resume(throwing: Self.end)
    }

    /// Lets the reader take the error, handing it over when the reader already waits.
    private func open() {
        let waiting = lock.withLock { () -> CheckedContinuation<[UInt8], any Error>? in
            guard !readable else { return nil }
            readable = true
            guard let receiving, !closed else { return nil }
            self.receiving = nil
            errorTaken = true
            return receiving
        }
        waiting?.resume(returning: Self.error)
    }

    /// Lets the reader take the error two seconds from the first time it’s asked, as a reader a busy Mac runs late.
    private func openLater() {
        let first = lock.withLock { () -> Bool in
            defer { opensLater = true }
            return !opensLater
        }
        guard first else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { self.open() }
    }

    /// Blocks until the reader has taken the error and asked again (so it has read the error), for at most 5 seconds.
    func waitUntilRead() {
        let deadline = Date().addingTimeInterval(5)
        while receives < 2, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
    }
}

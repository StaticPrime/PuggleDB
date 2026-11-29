import Foundation
import Testing
@testable import PuggleDBKit

/// How a connection tells work that never reached the server (which may be sent again, write or not) from work lost
/// after it was written (which only a read may be), on a stream the test scripts, so no network timing is involved.
@Suite("Redis client connection failures", .timeLimit(.minutes(1)))
struct RedisClientConnectionFailureTests {
    private func connection(_ stream: ScriptedRedisStream) -> RedisClientConnection {
        RedisClientConnection(stream: stream, node: RedisNode(host: "127.0.0.1", port: 6379), id: 1, commandTimeout: .seconds(30),
                              deliversMessages: false, guardian: nil)
    }

    /// The kind of failure `exchange` throws, or nil when it doesn't fail that way.
    private func failureKind(_ work: () async throws -> [RedisValue]) async -> RedisClientFailure.Kind? {
        do {
            _ = try await work()
            return nil
        } catch let failure as RedisClientFailure {
            return failure.kind
        } catch {
            return nil
        }
    }

    @Test("A connection the network says has ended fails without writing, as not sent, before its reader has noticed: catches a write sent into a connection known to be dead")
    func endedBeforeWriting() async throws {
        let stream = ScriptedRedisStream(ended: true)
        let connection = connection(stream)
        #expect(!connection.isUsable)
        #expect(!connection.isReusable(in: 0))
        #expect(await failureKind { try await connection.exchange([RedisCommand("SET", "k", "v")], timeout: nil) } == .notSent)
        #expect(stream.writes.isEmpty)
        #expect(connection.failureKind == .lost)
    }

    @Test("A write the network refuses fails as not sent, unless it's too big to have been refused whole: catches a refused write taken for one the server may have run",
          arguments: [false, true])
    func refusedWrite(large: Bool) async throws {
        let stream = ScriptedRedisStream(refusesWrites: true)
        let connection = connection(stream)
        let value = RedisArgument(Data(repeating: 0x61, count: large ? RedisClientConnection.refusedWriteLimit + 1 : 10))
        #expect(await failureKind { try await connection.exchange([RedisCommand("SET", "k", value)], timeout: nil) } == (large ? .lost : .notSent))
        #expect(!connection.isUsable)
        #expect(connection.failureKind == .lost)
    }

    @Test("A connection lost after its command was written fails as lost: catches a command that may have run counted as never sent")
    func lostAfterWriting() async throws {
        let stream = ScriptedRedisStream()
        let connection = connection(stream)
        async let kind = failureKind { try await connection.exchange([RedisCommand("INCR", "counter")], timeout: nil) }
        // The server reads the command, then goes away without answering.
        #expect(try await Live.eventually(within: .seconds(10)) { !stream.writes.isEmpty })
        stream.end(DatabaseError.connection(message: "127.0.0.1:6379 closed the connection."))
        #expect(await kind == .lost)
    }

    @Test("Replies on a scripted stream arrive as on a real one, and a used connection stays reusable: catches the scripted stream proving nothing")
    func replies() async throws {
        let stream = ScriptedRedisStream()
        let connection = connection(stream)
        async let values = connection.exchange([RedisCommand("PING"), RedisCommand("GET", "k")], timeout: nil)
        #expect(try await Live.eventually(within: .seconds(10)) { !stream.writes.isEmpty })
        stream.deliver(Array("+PONG\r\n$1\r\nv\r\n".utf8))
        #expect(try await values == [.simple("PONG"), .bulk("v")])
        #expect(connection.isReusable(in: 0))
        await connection.close()
        #expect(!connection.isReusable(in: 0))
    }
}

/// A stream the test scripts: it may have ended already (as the network reports a reset before anyone reads), refuse
/// writes, deliver replies, or end.
final class ScriptedRedisStream: RedisClientStream, @unchecked Sendable {
    // Unchecked: mutable state is only touched under `lock`.
    private let lock = NSLock()
    private var ended: Bool
    private let refusesWrites: Bool
    private var written: [[UInt8]] = []
    private var queued: [[UInt8]] = []
    private var failure: (any Error)?
    private var receiver: CheckedContinuation<[UInt8], any Error>?

    init(ended: Bool = false, refusesWrites: Bool = false) {
        self.ended = ended
        self.refusesWrites = refusesWrites
    }

    var tlsVersion: String? { nil }
    var hasEnded: Bool { lock.withLock { ended } }
    /// Everything written, write by write.
    var writes: [[UInt8]] { lock.withLock { written } }

    func send(_ bytes: [UInt8]) async throws {
        let refused = lock.withLock { () -> Bool in
            if refusesWrites {
                ended = true
                return true
            }
            written.append(bytes)
            return false
        }
        if refused { throw DatabaseError.connection(message: "The connection to 127.0.0.1:6379 failed: socket is not connected.") }
    }

    func receive() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            let ready = lock.withLock { () -> Result<[UInt8], any Error>? in
                if !queued.isEmpty { return .success(queued.removeFirst()) }
                if let failure { return .failure(failure) }
                receiver = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    /// Sends bytes to the connection, as the server would.
    func deliver(_ bytes: [UInt8]) {
        let waiting = lock.withLock { () -> CheckedContinuation<[UInt8], any Error>? in
            guard let receiver else {
                queued.append(bytes)
                return nil
            }
            self.receiver = nil
            return receiver
        }
        waiting?.resume(returning: bytes)
    }

    /// Ends the connection with `error`, as the server closing it would.
    func end(_ error: any Error) {
        let waiting = lock.withLock { () -> CheckedContinuation<[UInt8], any Error>? in
            ended = true
            failure = failure ?? error
            defer { receiver = nil }
            return receiver
        }
        waiting?.resume(throwing: error)
    }

    func close() {
        end(DatabaseError.connection(message: "The connection to 127.0.0.1:6379 was closed."))
    }
}

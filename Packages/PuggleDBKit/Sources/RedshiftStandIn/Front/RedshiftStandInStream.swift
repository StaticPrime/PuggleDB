import Foundation
import Network
import os
import PuggleDBKit

/// Reads and writes protocol messages on a Network connection that's ready. One task reads at a time; any task may write,
/// each call's messages going out in one piece.
final class RedshiftStandInStream: Sendable {
    let connection: NWConnection
    private let buffer = OSAllocatedUnfairLock(initialState: Buffer())

    /// Bytes received and not read yet.
    private struct Buffer: Sendable {
        var bytes: [UInt8] = []
        var start = 0

        var count: Int { bytes.count - start }

        mutating func append(_ more: [UInt8]) {
            if start > 0, start == bytes.count {
                bytes.removeAll(keepingCapacity: true)
                start = 0
            } else if start > 1 << 16 {
                bytes.removeFirst(start)
                start = 0
            }
            bytes.append(contentsOf: more)
        }

        mutating func take(_ length: Int) -> [UInt8] {
            defer { start += length }
            return Array(bytes[start..<start + length])
        }
    }

    /// The longest message the stand-in takes: Redshift's statements stop at 16 MB, and a bit more covers a Bind.
    static let maximumMessageLength = 64 << 20

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// The next typed message. Throws `RedshiftStandInClosed` when the other side ends the connection first, and
    /// `RedshiftStandInTimeout` (cancelling the connection) when nothing whole arrives within `timeout` seconds.
    func readMessage(timeout: Double? = nil) async throws -> RedshiftStandInWireMessage {
        try await withTimeout(timeout) {
            let header = try await self.take(5)
            let length = Int(UInt32(header[1]) << 24 | UInt32(header[2]) << 16 | UInt32(header[3]) << 8 | UInt32(header[4]))
            guard length >= 4, length <= Self.maximumMessageLength else {
                throw RedshiftStandInWireError("a message claims a length of \(length) bytes")
            }
            return RedshiftStandInWireMessage(header[0], try await self.take(length - 4))
        }
    }

    /// The next untyped message (a startup message or a request), type 0.
    func readUntyped(timeout: Double? = nil) async throws -> RedshiftStandInWireMessage {
        try await withTimeout(timeout) {
            let header = try await self.take(4)
            let length = Int(UInt32(header[0]) << 24 | UInt32(header[1]) << 16 | UInt32(header[2]) << 8 | UInt32(header[3]))
            guard length >= 8, length <= 10_000 else { throw RedshiftStandInWireError("a startup message claims a length of \(length) bytes") }
            return RedshiftStandInWireMessage(0, try await self.take(length - 4))
        }
    }

    /// The next byte on its own: a server's answer to an SSLRequest ("S" or "N").
    func readByte(timeout: Double? = nil) async throws -> UInt8 {
        try await withTimeout(timeout) { try await self.take(1)[0] }
    }

    /// Whether bytes are waiting that haven't been read.
    var hasBufferedBytes: Bool { buffer.withLock { $0.count > 0 } }

    private func withTimeout<Value: Sendable>(_ seconds: Double?, _ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        guard let seconds else { return try await body() }
        return try await RedshiftStandInNetwork.withTimeout(seconds, cancelling: connection, body)
    }

    private func take(_ length: Int) async throws -> [UInt8] {
        while true {
            if let bytes = buffer.withLock({ $0.count >= length ? $0.take(length) : nil }) { return bytes }
            let more = try await receive()
            buffer.withLock { $0.append(more) }
        }
    }

    private func receive() async throws -> [UInt8] {
        let connection = connection
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: [UInt8](data))
                } else if let error {
                    continuation.resume(throwing: error)
                } else if isComplete {
                    continuation.resume(throwing: RedshiftStandInClosed())
                } else {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// Sends the messages in one piece, waiting until the network has taken them.
    func send(_ messages: [RedshiftStandInWireMessage]) async throws {
        guard !messages.isEmpty else { return }
        try await send(bytes: messages.flatMap(\.bytes))
    }

    func send(_ message: RedshiftStandInWireMessage) async throws {
        try await send(bytes: message.bytes)
    }

    /// Sends raw bytes, waiting until the network has taken them.
    func send(bytes: [UInt8]) async throws {
        let connection = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// Ends the connection at once; reads and writes waiting on it fail.
    func close() {
        connection.forceCancel()
    }

    /// Ends the connection once what was sent has gone out.
    func finish() {
        connection.cancel()
    }
}

/// The other side ended the connection.
struct RedshiftStandInClosed: Error, CustomStringConvertible, Sendable {
    var description: String { "the connection was closed" }
}

/// Nothing came in time.
struct RedshiftStandInTimeout: Error, CustomStringConvertible, Sendable {
    var description: String { "the other side didn’t answer in time" }
}

/// A continuation resumed at most once, from whichever callback comes first.
final class RedshiftStandInOnce<Value: Sendable>: Sendable {
    private let continuation = OSAllocatedUnfairLock<CheckedContinuation<Value, any Error>?>(initialState: nil)

    init() {}

    func set(_ continuation: CheckedContinuation<Value, any Error>) {
        self.continuation.withLock { $0 = continuation }
    }

    /// Resumes the continuation if it's still waiting; later calls do nothing.
    func resume(with result: Result<Value, any Error>) {
        let waiting = continuation.withLock { value -> CheckedContinuation<Value, any Error>? in
            defer { value = nil }
            return value
        }
        waiting?.resume(with: result)
    }

    var isWaiting: Bool { continuation.withLock { $0 != nil } }
}

/// Starting connections and listeners, and waiting with a time limit.
enum RedshiftStandInNetwork {
    /// Starts `connection` on `queue` and waits until it's ready. Throws when it fails, is cancelled, is left waiting (a
    /// refused or unreachable address), or isn't ready within `timeout` seconds; the connection is cancelled then.
    static func start(_ connection: NWConnection, queue: DispatchQueue, timeout: Double) async throws {
        let once = RedshiftStandInOnce<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                once.set(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.resume(with: .success(()))
                    case .failed(let error):
                        once.resume(with: .failure(error))
                    case .waiting(let error):
                        once.resume(with: .failure(error))
                        connection.cancel()
                    case .cancelled:
                        once.resume(with: .failure(RedshiftStandInClosed()))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    guard once.isWaiting else { return }
                    once.resume(with: .failure(RedshiftStandInTimeout()))
                    connection.cancel()
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Runs `body`, giving up after `seconds`: then `connection` is cancelled (so whatever `body` waits on fails) and
    /// `RedshiftStandInTimeout` is thrown.
    static func withTimeout<Value: Sendable>(_ seconds: Double, cancelling connection: NWConnection?,
                                             _ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw RedshiftStandInTimeout() }
            guard let value = first else {
                connection?.cancel()
                throw RedshiftStandInTimeout()
            }
            return value
        }
    }

    /// A plain TCP connection to `host:port`, started and ready; to 127.0.0.1, from a free local port of its own
    /// (`LoopbackConnection`).
    static func connect(host: String, port: Int, timeout: Double, label: String) async throws -> NWConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw RedshiftStandInWireError("port \(port) isn’t a port") }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = LoopbackConnection.ownLocalPort(NWParameters(tls: nil, tcp: tcp), to: NWEndpoint.Host(host))
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        try await start(connection, queue: DispatchQueue(label: label), timeout: timeout)
        return connection
    }

    /// A key for an endpoint that's the same for equal endpoints: "127.0.0.1|54321".
    static func key(of endpoint: NWEndpoint?) -> String {
        guard let endpoint else { return "none" }
        if case .hostPort(let host, let port) = endpoint { return "\(host)|\(port.rawValue)" }
        return "\(endpoint)"
    }
}

/// A TCP listener on a free port of 127.0.0.1 that hands each new connection to `accept`, unstarted.
final class RedshiftStandInListener: Sendable {
    private let listener: NWListener
    /// The port it listens on.
    let port: UInt16

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    /// Starts listening with `parameters` (which ask for 127.0.0.1) and returns once the port is open. Throws when it
    /// can't be opened.
    static func start(parameters: NWParameters, label: String, accept: @escaping @Sendable (NWConnection) -> Void) async throws -> RedshiftStandInListener {
        let listener = try NWListener(using: parameters)
        let once = RedshiftStandInOnce<UInt16>()
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            once.set(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(with: .success(listener.port?.rawValue ?? 0))
                case .failed(let error): once.resume(with: .failure(error))
                case .cancelled: once.resume(with: .failure(RedshiftStandInClosed()))
                default: break
                }
            }
            listener.newConnectionHandler = accept
            listener.start(queue: DispatchQueue(label: label))
        }
        return RedshiftStandInListener(listener: listener, port: port)
    }

    /// Stops listening; connections already accepted carry on.
    func stop() {
        listener.cancel()
    }
}

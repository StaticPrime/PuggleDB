import Foundation
import Network
import os

/// Reads and writes whole MySQL packets on a Network connection that’s ready. One task reads at a time; any task may
/// write, each call’s packets going out in one piece.
final class StandInPacketChannel: Sendable {
    let connection: NWConnection
    private let buffer = OSAllocatedUnfairLock(initialState: ReadBuffer())

    /// Bytes received and not read yet.
    private struct ReadBuffer: Sendable {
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

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// The next packet. Throws `StandInConnectionClosed` when the other side ends the connection first, and
    /// `StandInTimeout` (cancelling the connection) when nothing whole arrives within `timeout` seconds.
    func read(timeout: Double? = nil) async throws -> StandInPacket {
        guard let timeout else { return try await readPacket() }
        return try await StandInNetwork.withTimeout(timeout, cancelling: connection) { try await self.readPacket() }
    }

    /// The packets that make up one payload (one, or more when it’s 16 MiB − 1 bytes or longer), as they came.
    func readPayloadPackets(timeout: Double? = nil) async throws -> [StandInPacket] {
        var packets = [try await read(timeout: timeout)]
        while let last = packets.last, last.continues {
            packets.append(try await read(timeout: timeout))
        }
        return packets
    }

    private func readPacket() async throws -> StandInPacket {
        let header = try await take(4)
        let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16
        return StandInPacket(sequence: header[3], payload: try await take(length))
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
                    continuation.resume(throwing: StandInConnectionClosed())
                } else {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// Sends the packets in one piece, waiting until the network has taken them.
    func write(_ packets: [StandInPacket]) async throws {
        try await send(packets.flatMap(\.bytes))
    }

    func write(_ packet: StandInPacket) async throws {
        try await send(packet.bytes)
    }

    /// Sends raw bytes, waiting until the network has taken them.
    func send(_ bytes: [UInt8]) async throws {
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
}

/// A continuation resumed at most once, from whichever callback comes first.
final class StandInOnce<Value: Sendable>: Sendable {
    private let continuation = OSAllocatedUnfairLock<CheckedContinuation<Value, any Error>?>(initialState: nil)

    init() {}

    func set(_ continuation: CheckedContinuation<Value, any Error>) {
        self.continuation.withLock { $0 = continuation }
    }

    /// Resumes the continuation if it’s still waiting; later calls do nothing.
    func resume(with result: Result<Value, any Error>) {
        let waiting = continuation.withLock { value -> CheckedContinuation<Value, any Error>? in
            defer { value = nil }
            return value
        }
        waiting?.resume(with: result)
    }

    var isWaiting: Bool { continuation.withLock { $0 != nil } }
}

/// A value that arrives once, from a callback, for any number of waiters, whether they come before or after it.
final class StandInLatch<Value: Sendable>: Sendable {
    private let state = OSAllocatedUnfairLock<(result: Result<Value, any Error>?, waiters: [CheckedContinuation<Value, any Error>])>(
        initialState: (nil, []))

    init() {}

    /// Settles the latch; only the first call counts.
    func resolve(_ result: Result<Value, any Error>) {
        let waiters = state.withLock { state -> [CheckedContinuation<Value, any Error>] in
            guard state.result == nil else { return [] }
            state.result = result
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(with: result) }
    }

    /// The value, once it has come.
    func value() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let settled = state.withLock { state -> Result<Value, any Error>? in
                if let result = state.result { return result }
                state.waiters.append(continuation)
                return nil
            }
            if let settled { continuation.resume(with: settled) }
        }
    }
}

/// Starting connections and waiting with a time limit.
enum StandInNetwork {
    /// Starts `connection` on `queue` and waits until it’s ready. Throws when it fails, is cancelled, is left waiting (a
    /// refused or unreachable address), or isn’t ready within `timeout` seconds; the connection is cancelled then.
    static func start(_ connection: NWConnection, queue: DispatchQueue, timeout: Double) async throws {
        let once = StandInOnce<Void>()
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
                        once.resume(with: .failure(StandInConnectionClosed()))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    guard once.isWaiting else { return }
                    once.resume(with: .failure(StandInTimeout()))
                    connection.cancel()
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Runs `body`, giving up after `seconds`: then `connection` is cancelled (so whatever `body` waits on fails) and
    /// `StandInTimeout` is thrown.
    static func withTimeout<Value: Sendable>(_ seconds: Double, cancelling connection: NWConnection?,
                                             _ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw StandInTimeout() }
            guard let value = first else {
                connection?.cancel()
                throw StandInTimeout()
            }
            return value
        }
    }

    /// "127.0.0.1": the host of an endpoint, without its port.
    static func host(of endpoint: NWEndpoint?) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "localhost" }
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address): return "\(address)"
        case .name(let name, _): return name
        @unknown default: return "\(host)"
        }
    }

    /// A key for an endpoint that’s the same for equal endpoints: "127.0.0.1|54321".
    static func key(of endpoint: NWEndpoint?) -> String {
        guard let endpoint else { return "none" }
        if case .hostPort(_, let port) = endpoint { return host(of: endpoint) + "|" + String(port.rawValue) }
        return "\(endpoint)"
    }
}

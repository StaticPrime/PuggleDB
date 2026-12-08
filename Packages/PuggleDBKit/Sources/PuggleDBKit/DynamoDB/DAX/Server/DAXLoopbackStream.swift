import Foundation

/// A stream to a `DAXServer` in this process: what's sent goes straight to the server's connection, and its replies
/// wait here to be received. A connection whose DynamoDB requests are answered by an exchange (the made-up account,
/// tests) reaches its DAX cluster through these.
final class DAXLoopbackStream: DAXByteStream {
    /// "10.0.1.11:8111", for errors.
    let place: String
    private let state = LockedValue(Buffer())
    private let connection = LockedValue<DAXServerConnection?>(nil)

    private struct Buffer: Sendable {
        var pending: [UInt8] = []
        var waiting: CheckedContinuation<[UInt8], any Error>?
        var isClosed = false
    }

    init(server: DAXServer, node: DAXEndpoint) {
        place = node.place
        let made = server.connection(to: node, output: { [weak self] bytes in self?.deliver(bytes) }, close: { [weak self] in self?.close() })
        connection.set(made)
    }

    var hasEnded: Bool { state.value.isClosed }

    func send(_ bytes: [UInt8]) async throws {
        guard !hasEnded, let connection = connection.value else { throw DatabaseError.connection(message: "\(place) closed the connection.") }
        await connection.receive(bytes)
    }

    func receive() async throws -> [UInt8] {
        let place = place
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UInt8], any Error>) in
                let ready: Result<[UInt8], any Error>? = state.withLock { buffer in
                    if !buffer.pending.isEmpty {
                        defer { buffer.pending = [] }
                        return .success(buffer.pending)
                    }
                    if buffer.isClosed { return .failure(DatabaseError.connection(message: "\(place) closed the connection.")) }
                    buffer.waiting = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiting = state.withLock { buffer in
                defer { buffer.waiting = nil }
                return buffer.waiting
            }
            waiting?.resume(throwing: CancellationError())
        }
    }

    func close() {
        let waiting = state.withLock { buffer in
            buffer.isClosed = true
            defer { buffer.waiting = nil }
            return buffer.waiting
        }
        waiting?.resume(throwing: DatabaseError.connection(message: "\(place) closed the connection."))
    }

    private func deliver(_ bytes: [UInt8]) {
        let waiting = state.withLock { buffer -> CheckedContinuation<[UInt8], any Error>? in
            guard !buffer.isClosed else { return nil }
            if let waiting = buffer.waiting {
                buffer.waiting = nil
                return waiting
            }
            buffer.pending += bytes
            return nil
        }
        waiting?.resume(returning: bytes)
    }
}

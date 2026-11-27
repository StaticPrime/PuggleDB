import Foundation
import os

/// Connects the client to a server in the app's own process (`MongoCommandHandler`): the sample
/// server, or a scripted one in tests. Every address reaches the same handler. Messages still go
/// through the wire protocol: each request is decoded, its document sequences folded into the body,
/// and the handler's reply encoded as the server would send it. TLS options are ignored.
public struct InMemoryTransportFactory: MongoTransportFactory {
    public let handler: any MongoCommandHandler

    public init(handler: any MongoCommandHandler) {
        self.handler = handler
    }

    public func connect(to address: HostAddress, options: TransportOptions) async throws -> any MongoTransport {
        try Task.checkCancellation()
        return InMemoryTransport(handler: handler, address: address)
    }

    /// A `hello` reply for a standalone server of the given wire version, for handlers that
    /// don't care about the handshake's details.
    public static func standaloneHelloReply(maxWireVersion: Int = 21) -> BSONDocument {
        [
            "helloOk": .bool(true),
            "isWritablePrimary": .bool(true),
            "ismaster": .bool(true),
            "maxBsonObjectSize": .int32(16 * 1024 * 1024),
            "maxMessageSizeBytes": .int32(48_000_000),
            "maxWriteBatchSize": .int32(100_000),
            "localTime": .date(BSONDate(Date())),
            "logicalSessionTimeoutMinutes": .int32(30),
            "connectionId": .int32(1),
            "minWireVersion": .int32(0),
            "maxWireVersion": .integer(maxWireVersion),
            "readOnly": .bool(false),
            "ok": .double(1),
        ]
    }
}

/// One connection to an in-process server. A request's reply is computed on its own task, so a
/// slow handler behaves like a slow server: closing the connection fails the waiting receive and
/// cancels the handler's task.
final class InMemoryTransport: MongoTransport {
    let tlsVersion: String? = nil
    private let handler: any MongoCommandHandler
    private let address: HostAddress

    private struct State {
        var replies: [[UInt8]] = []
        var waiter: CheckedContinuation<[UInt8], any Error>?
        var isClosed = false
        var tasks: [Int32: Task<Void, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(handler: any MongoCommandHandler, address: HostAddress) {
        self.handler = handler
        self.address = address
    }

    func send(_ message: [UInt8]) async throws {
        guard !state.withLock(\.isClosed) else { throw closedError }
        let request: OpMsg
        let command: BSONDocument
        do {
            request = try OpMsg(decoding: message)
            command = try request.foldedBody()
        } catch {
            throw DatabaseError.connection(message: "The in-app server couldn’t read a request: \(error).")
        }
        let expectsReply = !request.flags.contains(.moreToCome)
        let handler = handler
        let requestID = request.requestID
        let task = Task { [weak self] in
            let reply = await handler.handle(command)
            guard expectsReply, !Task.isCancelled else { return }
            self?.deliver(Self.encodeReply(reply, to: requestID), for: requestID)
        }
        let isClosed = state.withLock { state in
            if !state.isClosed { state.tasks[requestID] = task }
            return state.isClosed
        }
        if isClosed { task.cancel() }
    }

    private enum Waiting: Sendable {
        case reply([UInt8])
        case closed
        case waiting
    }

    func receive(maxSize: Int) async throws -> [UInt8] {
        let message = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UInt8], any Error>) in
            let outcome: Waiting = state.withLock { state in
                if !state.replies.isEmpty { return .reply(state.replies.removeFirst()) }
                if state.isClosed { return .closed }
                state.waiter = continuation
                return .waiting
            }
            switch outcome {
            case .reply(let message): continuation.resume(returning: message)
            case .closed: continuation.resume(throwing: closedError)
            case .waiting: break
            }
        }
        guard message.count <= maxSize else {
            close()
            throw DatabaseError.connection(message: "The in-app server sent a reply of \(message.count) bytes, over the limit of \(maxSize).")
        }
        return message
    }

    func close() {
        let (waiter, tasks) = state.withLock { state in
            state.isClosed = true
            let waiter = state.waiter
            state.waiter = nil
            let tasks = Array(state.tasks.values)
            state.tasks = [:]
            return (waiter, tasks)
        }
        waiter?.resume(throwing: closedError)
        for task in tasks { task.cancel() }
    }

    private var closedError: DatabaseError {
        .connection(message: "The connection to \(address.displayString) was closed.")
    }

    private func deliver(_ reply: [UInt8], for requestID: Int32) {
        let waiter: CheckedContinuation<[UInt8], any Error>? = state.withLock { state in
            state.tasks[requestID] = nil
            guard !state.isClosed else { return nil }
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.replies.append(reply)
            return nil
        }
        waiter?.resume(returning: reply)
    }

    /// The handler's reply as an OP_MSG answering `requestID`. A reply that can't be encoded
    /// becomes an error reply, as a server's would.
    static func encodeReply(_ reply: BSONDocument, to requestID: Int32) -> [UInt8] {
        let body: [UInt8]
        do {
            body = try reply.bsonBytes(maxLevels: BSONNesting.maxReplyLevels)
        } catch {
            let failure: BSONDocument = [
                "ok": .double(0),
                "errmsg": .string("The in-app server’s reply couldn’t be encoded: \(error)."),
                "code": .int32(1),
                "codeName": .string("InternalError"),
            ]
            body = (try? failure.bsonBytes()) ?? []
        }
        return OpMsg(requestID: RequestIDs.next(), responseTo: requestID, body: body).encoded()
    }
}

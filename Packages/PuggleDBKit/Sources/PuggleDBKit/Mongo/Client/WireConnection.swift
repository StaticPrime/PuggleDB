import Foundation

/// A server's reply, read for display: text that isn't valid UTF-8 shows with U+FFFD, and values
/// nested past MongoDB's limit become empty documents, so one odd document never fails a page.
struct CommandReply: Sendable {
    let read: BSONDisplayRead
    /// The server set `moreToCome`: more replies follow on this connection without a request.
    let moreToCome: Bool

    var document: BSONDocument { read.document }

    /// The reply when it's `ok: 1`; a refusal throws the server's error.
    func checked() throws(ServerError) -> BSONDocument {
        guard document.isOK else { throw ServerError(reply: document) }
        return document
    }
}

/// One request and its reply on a transport, with a deadline. Cancelling the task closes the
/// transport, so the server stops the operation. Throws `NetworkFailure` when the transport fails,
/// the deadline passes or the reply breaks the protocol, and `CancellationError` when cancelled.
enum MessageExchange {
    static func run(
        body: [UInt8],
        sequences: [OpMsg.DocumentSequence] = [],
        on transport: any MongoTransport,
        address: ServerAddress,
        maxReplySize: Int,
        timeout: Duration?
    ) async throws -> CommandReply {
        let requestID = RequestIDs.next()
        let message = OpMsg(requestID: requestID, body: body, sequences: sequences).encoded()
        let expired = LockedValue(false)
        let watchdog = timeout.map { limit in
            Task {
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                expired.set(true)
                transport.close()
            }
        }
        defer { watchdog?.cancel() }
        let replyBytes: [UInt8]
        do {
            replyBytes = try await withTaskCancellationHandler {
                try await transport.send(message)
                return try await transport.receive(maxSize: maxReplySize)
            } onCancel: {
                transport.close()
            }
        } catch {
            transport.close()
            if Task.isCancelled { throw CancellationError() }
            if expired.value, let timeout {
                throw NetworkFailure(
                    error: .connection(message: "\(address) didn’t answer within \(timeout.wholeSecondsText), so the connection was closed."),
                    isTimeout: true
                )
            }
            switch error {
            case let error as DatabaseError: throw NetworkFailure(error: error)
            case is CancellationError: throw NetworkFailure(error: .connection(message: "The connection to \(address) was closed."))
            default: throw NetworkFailure(error: .connection(message: "The connection to \(address) failed: \(error.localizedDescription)"))
            }
        }
        let reply: OpMsg
        do {
            reply = try OpMsg(decoding: replyBytes)
        } catch {
            transport.close()
            throw NetworkFailure(error: .connection(message: "\(error.description) The connection to \(address) was closed."))
        }
        guard reply.responseTo == requestID else {
            transport.close()
            throw NetworkFailure(error: .connection(
                message: "\(address) answered request \(reply.responseTo) instead of \(requestID), so the connection was closed."
            ))
        }
        do {
            let read = try BSONDocument.readingForDisplay(bsonBytes: reply.body)
            return CommandReply(read: read, moreToCome: reply.flags.contains(.moreToCome))
        } catch {
            transport.close()
            throw NetworkFailure(error: .invalidReply(InvalidReplyError(field: "a document (\(error.reason))")))
        }
    }
}

/// One open, handshaken (and, for pooled connections, authenticated) connection to a server.
/// A pool lends it to one operation at a time.
final class WireConnection: Sendable {
    /// Extra time beyond a command's `maxTimeMS` for the network and a large reply.
    static let replyGrace = Duration.seconds(30)

    let id: Int
    /// The server as this connection's own `hello` described it.
    let server: ServerDescription
    let transport: any MongoTransport
    /// The profile's `socketTimeoutMS`: the longest wait for any reply, when it's set.
    let socketTimeout: Duration?
    /// Signs the connection in again when the server refuses a command because its sign-in expired
    /// (ReauthenticationRequired); nil when the mechanism can't (only MONGODB-OIDC can).
    let reauthenticate: (@Sendable (WireConnection) async throws -> Void)?
    /// The MONGODB-OIDC access token this connection signed in with (the authentication spec's connection cache), so
    /// reauthenticating drops only that token from the session's cache.
    let oidcAccessToken = LockedValue<OIDCToken?>(nil)
    private let broken = LockedValue(false)
    private let reauthenticating = LockedValue(false)

    init(
        id: Int,
        server: ServerDescription,
        transport: any MongoTransport,
        socketTimeout: Duration?,
        reauthenticate: (@Sendable (WireConnection) async throws -> Void)? = nil
    ) {
        self.id = id
        self.server = server
        self.transport = transport
        self.socketTimeout = socketTimeout
        self.reauthenticate = reauthenticate
    }

    var address: ServerAddress { server.address }
    var limits: WireLimits { server.limits }
    var tlsVersion: String? { transport.tlsVersion }

    /// The connection failed or was closed, so it can't be lent again.
    var isBroken: Bool { broken.value }

    func close() {
        broken.set(true)
        transport.close()
    }

    /// The longest wait for a reply: the profile's socket timeout, else the command's `maxTimeMS`
    /// plus a grace, else no limit.
    func replyTimeout(maxTimeMS: Int?) -> Duration? {
        if let socketTimeout { return socketTimeout }
        guard let maxTimeMS, maxTimeMS > 0 else { return nil }
        return .milliseconds(maxTimeMS) + Self.replyGrace
    }

    /// Sends a command to `database` and reads its reply, checking nothing about `ok`.
    /// - Parameters:
    ///   - readPreference: `$readPreference`, for a read that a secondary may answer.
    ///   - keepsComment: false strips `comment` for servers before 4.4, which refuse it on most
    ///     commands; a command typed by hand keeps what was typed.
    ///   - timeout: the reply deadline; nil uses `replyTimeout(maxTimeMS:)`.
    func run(
        _ command: BSONDocument,
        database: String,
        readPreference: BSONDocument? = nil,
        keepsComment: Bool = false,
        timeout: Duration? = nil
    ) async throws -> CommandReply {
        var body = command
        if !keepsComment, !server.acceptsComment, let name = body.keys.first, name != "find", name != "aggregate" {
            body["comment"] = nil
        }
        body["$db"] = .string(database)
        if let readPreference { body["$readPreference"] = .document(readPreference) }
        let bytes: [UInt8]
        do {
            bytes = try body.bsonBytes(maxLevels: BSONNesting.maxCommandLevels)
        } catch {
            throw DatabaseError.invalidWrite(message: "The command can’t be sent: \(Self.reason(error)). Nothing was sent.")
        }
        guard bytes.count <= limits.maxCommandSize else {
            throw DatabaseError.invalidWrite(
                message: "The command is \(bytes.count) bytes, over the server’s limit of \(limits.maxCommandSize). Nothing was sent."
            )
        }
        return try await exchange(body: bytes, sequences: [], timeout: timeout ?? replyTimeout(maxTimeMS: command["maxTimeMS"]?.exactInteger))
    }

    /// Sends a statement command (insert, update or delete) with its statements: inside the body
    /// as an array when the whole command fits in a document, otherwise beside it as a document
    /// sequence. Each statement's bytes are copied as they are.
    func runStatements(
        _ command: BSONDocument,
        field: String,
        statements: ArraySlice<EncodedDocument>,
        database: String,
        timeout: Duration?
    ) async throws -> CommandReply {
        var body = command
        if !server.acceptsComment { body["comment"] = nil }
        body["$db"] = .string(database)
        let embeddedSize = try CommandBuilder.statementCommandFixedSize(body, field: field, database: "")
            + statements.reduce(0) { $0 + $1.count + CommandBuilder.statementElementOverhead }
        if embeddedSize <= limits.maxBSONObjectSize {
            let command = try CommandBuilder.statementCommand(body, field: field, statements: statements)
            return try await exchange(body: Array(command.bytes), sequences: [], timeout: timeout)
        }
        let bytes: [UInt8]
        do {
            bytes = try body.bsonBytes(maxLevels: BSONNesting.maxCommandLevels)
        } catch {
            throw DatabaseError.invalidWrite(message: "The command can’t be sent: \(Self.reason(error)). Nothing was written.")
        }
        let sequence = OpMsg.DocumentSequence(identifier: field, documents: statements.map(\.bytes))
        return try await exchange(body: bytes, sequences: [sequence], timeout: timeout)
    }

    /// One request and its reply. Any failure but a server's refusal leaves the connection broken.
    ///
    /// A refusal with ReauthenticationRequired means the server ran nothing because the connection's sign-in expired:
    /// the connection signs in again and the request is sent once more, whatever it is (authentication spec,
    /// Reauthentication). A failed sign-in closes the connection and is what the request throws.
    func exchange(body: [UInt8], sequences: [OpMsg.DocumentSequence], timeout: Duration?) async throws -> CommandReply {
        let reply = try await send(body: body, sequences: sequences, timeout: timeout)
        guard let reauthenticate, Self.requiresReauthentication(reply.document) else { return reply }
        // A sign-in's own commands never sign in again.
        let isFirst = reauthenticating.withLock { running in
            defer { running = true }
            return !running
        }
        guard isFirst else { return reply }
        defer { reauthenticating.set(false) }
        do {
            try await reauthenticate(self)
        } catch {
            close()
            throw error
        }
        return try await send(body: body, sequences: sequences, timeout: timeout)
    }

    /// The server's ReauthenticationRequired.
    static func requiresReauthentication(_ reply: BSONDocument) -> Bool {
        !reply.isOK && reply["code"]?.exactInteger == ErrorMapping.reauthenticationRequiredCode
    }

    private func send(body: [UInt8], sequences: [OpMsg.DocumentSequence], timeout: Duration?) async throws -> CommandReply {
        guard !isBroken else { throw NetworkFailure(error: .connection(message: "The connection to \(address) was closed.")) }
        do {
            let reply = try await MessageExchange.run(
                body: body, sequences: sequences, on: transport, address: address, maxReplySize: limits.maxMessageSize, timeout: timeout
            )
            // Replies that keep coming without requests would answer the next request: the
            // connection can't be lent again.
            if reply.moreToCome { close() }
            return reply
        } catch {
            close()
            throw error
        }
    }

    private static func reason(_ error: BSONEncodingError) -> String {
        switch error {
        case .nullInFieldName(let name): "the field name “\(name)” holds a NUL character"
        case .nullInRegex: "a regular expression holds a NUL character"
        case .nestedTooDeeply: "it nests deeper than MongoDB’s \(BSONNesting.maxLevels) levels"
        }
    }
}

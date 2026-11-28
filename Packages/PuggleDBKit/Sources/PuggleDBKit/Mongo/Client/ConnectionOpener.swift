import Foundation

/// Opens connections for one session: the transport, the handshake, and authentication, all
/// within the connect timeout.
struct ConnectionOpener: Sendable {
    let factory: any MongoTransportFactory
    let transportOptions: TransportOptions
    /// Bounds the whole open: TCP, TLS, the handshake and authentication. Nil means no limit.
    let connectTimeout: Duration?
    let socketTimeout: Duration?
    /// The handshake's `client` document.
    let clientMetadata: BSONDocument
    let loadBalanced: Bool
    /// Nil when the profile doesn't authenticate.
    let authenticator: Authenticator?
    private let ids = LockedValue(0)

    init(
        factory: any MongoTransportFactory,
        transportOptions: TransportOptions,
        connectTimeout: Duration?,
        socketTimeout: Duration?,
        clientMetadata: BSONDocument,
        loadBalanced: Bool,
        authenticator: Authenticator?
    ) {
        self.factory = factory
        self.transportOptions = transportOptions
        self.connectTimeout = connectTimeout
        self.socketTimeout = socketTimeout
        self.clientMetadata = clientMetadata
        self.loadBalanced = loadBalanced
        self.authenticator = authenticator
    }

    /// A connection that has said hello but not signed in, for discovery.
    func probe(_ address: ServerAddress) async throws -> WireConnection {
        let deadline = connectTimeout.map { ContinuousClock.now + $0 }
        return try await handshake(address, deadline: deadline).connection
    }

    /// A connection ready for operations: said hello, and signed in when the profile
    /// authenticates. With a cached MONGODB-OIDC token the `hello` carries the sign-in
    /// (speculative authentication), which saves a round trip when the server takes it.
    func open(_ address: ServerAddress) async throws -> WireConnection {
        let deadline = connectTimeout.map { ContinuousClock.now + $0 }
        let speculative = await authenticator?.speculativeAuthentication(for: address)
        let (connection, speculativeReply) = try await handshake(address, deadline: deadline, speculative: speculative?.command)
        do {
            if let speculative, let authenticator, authenticator.acceptSpeculativeReply(speculativeReply, for: speculative, on: connection) {
                return connection
            }
            try await authenticate(connection, deadline: deadline)
            return connection
        } catch {
            connection.close()
            throw error
        }
    }

    /// Signs in on a connection that has said hello. Arbiters and other members that hold no
    /// users are left alone.
    func authenticate(_ connection: WireConnection, deadline: ContinuousClock.Instant?) async throws {
        guard let authenticator, connection.server.type.isDataBearing || connection.server.type == .rsOther else { return }
        do {
            try await authenticator.authenticate(connection, timeout: remaining(until: deadline))
        } catch let failure as NetworkFailure where failure.isTimeout {
            throw NetworkFailure(error: timeoutError(connection.address), isTimeout: true)
        }
    }

    /// Says hello; returns the connection and the server's answer to a speculative sign-in, if it sent one.
    private func handshake(
        _ address: ServerAddress,
        deadline: ContinuousClock.Instant?,
        speculative: BSONDocument? = nil
    ) async throws -> (connection: WireConnection, speculativeReply: BSONDocument?) {
        var options = transportOptions
        options.connectTimeout = remaining(until: deadline)
        let transport: any MongoTransport
        do {
            transport = try await factory.connect(to: address.hostAddress, options: options)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DatabaseError {
            throw NetworkFailure(error: error)
        } catch {
            throw NetworkFailure(error: .connection(message: "Couldn’t reach \(address): \(error.localizedDescription)"))
        }
        do {
            let start = ContinuousClock.now
            var reply = try await exchange(hello(legacy: false, speculative: speculative), on: transport, address: address, deadline: deadline)
            if !reply.isOK, Self.isCommandNotFound(reply) {
                // MongoDB before 4.4.2 doesn't know `hello`; the legacy name works everywhere.
                reply = try await exchange(hello(legacy: true, speculative: speculative), on: transport, address: address, deadline: deadline)
            }
            guard reply.isOK else { throw DatabaseError.server(ServerError(reply: reply)) }
            let roundTrip = start.duration(to: .now)
            let server = ServerDescription(address: address, hello: reply, roundTripTime: roundTrip, loadBalanced: loadBalanced)
            if loadBalanced, reply["serviceId"] == nil {
                throw DatabaseError.configuration(
                    message: "\(address) isn’t behind a load balancer, but the connection’s DNS record says to use one (loadBalanced=true)."
                )
            }
            guard server.maxWireVersion >= ServerDescription.minimumWireVersion else {
                throw DatabaseError.configuration(message: "MongoDB 3.6 or later is required. \(address) runs an older version.")
            }
            let id = ids.withLock { value in
                value += 1
                return value
            }
            let connection = WireConnection(id: id, server: server, transport: transport, socketTimeout: socketTimeout, reauthenticate: reauthentication)
            return (connection, reply["speculativeAuthenticate"]?.documentValue)
        } catch let failure as NetworkFailure {
            transport.close()
            throw handshakeFailure(failure, address: address)
        } catch {
            transport.close()
            throw error
        }
    }

    private func hello(legacy: Bool, speculative: BSONDocument?) -> BSONDocument {
        var command = CommandBuilder.hello(
            legacy: legacy,
            client: clientMetadata,
            mechanismsOf: authenticator?.mechanismsQuery,
            loadBalanced: loadBalanced
        )
        if let speculative { command.append("speculativeAuthenticate", .document(speculative)) }
        return command
    }

    /// How a connection signs in again when its sign-in expires, for mechanisms that can (MONGODB-OIDC). It gets the
    /// whole connect timeout, as a first sign-in does.
    private var reauthentication: (@Sendable (WireConnection) async throws -> Void)? {
        guard let authenticator, authenticator.supportsReauthentication else { return nil }
        let timeout = connectTimeout
        return { connection in try await authenticator.reauthenticate(connection, timeout: timeout) }
    }

    private func exchange(_ command: BSONDocument, on transport: any MongoTransport, address: ServerAddress, deadline: ContinuousClock.Instant?) async throws -> BSONDocument {
        var body = command
        body["$db"] = .string("admin")
        let bytes = try body.bsonBytes()
        let reply = try await MessageExchange.run(
            body: bytes, on: transport, address: address, maxReplySize: WireLimits.standard.maxMessageSize, timeout: remaining(until: deadline)
        )
        return reply.document
    }

    private static func isCommandNotFound(_ reply: BSONDocument) -> Bool {
        reply["code"]?.exactInteger == ErrorMapping.commandNotFoundCode || reply["codeName"]?.stringValue == "CommandNotFound"
    }

    /// A handshake that timed out reads as the connect timeout; one the server closed says what
    /// usually causes that.
    private func handshakeFailure(_ failure: NetworkFailure, address: ServerAddress) -> NetworkFailure {
        if failure.isTimeout { return NetworkFailure(error: timeoutError(address), isTimeout: true) }
        guard case .connection(let message) = failure.error, transportOptions.tls == nil else { return failure }
        return NetworkFailure(error: .connection(
            message: message + " If the server requires TLS, turn TLS on; a server older than MongoDB 3.6 also closes the connection here."
        ))
    }

    private func timeoutError(_ address: ServerAddress) -> DatabaseError {
        let limit = connectTimeout.map { " within \($0.wholeSecondsText)" } ?? ""
        return .connection(message: "Couldn’t connect to \(address)\(limit): the server didn’t finish the handshake.")
    }

    /// What's left of the connect timeout, at least a millisecond so an expired deadline still
    /// fails as a timeout.
    private func remaining(until deadline: ContinuousClock.Instant?) -> Duration? {
        guard let deadline else { return nil }
        return max(ContinuousClock.now.duration(to: deadline), .milliseconds(1))
    }
}

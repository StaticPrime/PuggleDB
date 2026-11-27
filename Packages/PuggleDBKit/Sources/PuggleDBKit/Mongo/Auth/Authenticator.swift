import Foundation

/// Signs in on a connection with the profile's mechanism and credentials. Never logs or quotes
/// the password.
struct Authenticator: Sendable {
    let mechanism: Authentication.Mechanism
    let username: String
    let password: String
    /// The database the user is defined in (`$external` for X.509 and LDAP).
    let source: String
    let cache = SaltedPasswordCache()

    init(mechanism: Authentication.Mechanism, username: String, password: String, source: String) {
        self.mechanism = mechanism
        self.username = username
        self.password = password
        self.source = source
    }

    /// The user whose SASL mechanisms the handshake asks for, so automatic authentication can
    /// pick SCRAM-SHA-256 when the server offers it.
    var mechanismsQuery: (database: String, username: String)? {
        guard !username.isEmpty else { return nil }
        return (source, username)
    }

    /// The mechanism a connection signs in with: SCRAM-SHA-256 for automatic authentication when
    /// the server lists it for the user (wherever it is in the list), else SCRAM-SHA-1.
    func effectiveMechanism(for server: ServerDescription) -> Authentication.Mechanism {
        guard mechanism == .automatic else { return mechanism }
        let offersSHA256 = server.saslSupportedMechanisms?.contains(Authentication.Mechanism.scramSHA256.rawValue) == true
        return offersSHA256 ? .scramSHA256 : .scramSHA1
    }

    /// A sentence for Test Connection: "Signed in as alice with SCRAM-SHA-256."
    func signedInDetail(for server: ServerDescription, certificateSubject: String?) -> String {
        let effective = effectiveMechanism(for: server)
        switch effective {
        case .x509:
            if !username.isEmpty { return "Signed in as \(username) with the client certificate (MONGODB-X509)." }
            let subject = certificateSubject.map { " (\($0))" } ?? ""
            return "Signed in with the client certificate\(subject), using MONGODB-X509."
        case .plain:
            return "Signed in as \(username) through LDAP (PLAIN)."
        default:
            return "Signed in as \(username) with \(effective.rawValue)."
        }
    }

    func authenticate(_ connection: WireConnection, timeout: Duration?) async throws {
        let effective = effectiveMechanism(for: connection.server)
        do {
            switch effective {
            case .scramSHA1:
                try await scram(.sha1, on: connection, timeout: timeout)
            case .scramSHA256:
                try await scram(.sha256, on: connection, timeout: timeout)
            case .x509:
                _ = try await run(CommandBuilder.authenticateX509(username: username), on: connection, timeout: timeout)
            case .plain:
                try await plain(on: connection, timeout: timeout)
            case .none, .automatic:
                return
            }
        } catch let refusal as ServerError {
            throw ErrorMapping.authenticationError(refusal, mechanism: effective)
        } catch let failure as SCRAMConversation.Failure {
            throw Self.describe(failure, address: connection.address)
        }
    }

    // MARK: Mechanisms

    private func scram(_ variant: SCRAMConversation.Variant, on connection: WireConnection, timeout: Duration?) async throws {
        let prepared = SCRAMConversation.preparedPassword(password, username: username, variant: variant)
        var conversation = SCRAMConversation(variant: variant, username: username, preparedPassword: prepared, cache: cache)
        let first = try await run(
            CommandBuilder.saslStart(mechanism: variant.mechanismName, payload: Array(conversation.clientFirstMessage.utf8)),
            on: connection,
            timeout: timeout
        )
        let conversationID = first["conversationId"] ?? .int32(1)
        let serverFirst = try Self.payload(first)
        let clientFinal = try conversation.clientFinalMessage(serverFirst: serverFirst)
        var reply = try await run(
            CommandBuilder.saslContinue(conversationID: conversationID, payload: Array(clientFinal.utf8)),
            on: connection,
            timeout: timeout
        )
        try conversation.verifyServerFinal(try Self.payload(reply))
        // Servers before 4.4 ignore `skipEmptyExchange` and wait for one more, empty, message.
        var rounds = 0
        while reply["done"]?.flag != true {
            rounds += 1
            guard rounds <= 2 else {
                throw DatabaseError.connection(message: "\(connection.address) didn’t finish the sign-in conversation.")
            }
            reply = try await run(CommandBuilder.saslContinue(conversationID: conversationID, payload: []), on: connection, timeout: timeout)
        }
    }

    /// PLAIN sends the user name and password as they are, so it's only safe over TLS; the
    /// connection editor warns when TLS is off.
    private func plain(on connection: WireConnection, timeout: Duration?) async throws {
        let payload = [0] + Array(username.utf8) + [0] + Array(password.utf8)
        let reply = try await run(CommandBuilder.saslStart(mechanism: "PLAIN", payload: payload), on: connection, timeout: timeout)
        guard reply["done"]?.flag == true else {
            throw DatabaseError.connection(message: "\(connection.address) didn’t finish the LDAP sign-in.")
        }
    }

    /// Runs one step in the user's database; a refusal throws the server's error.
    private func run(_ command: BSONDocument, on connection: WireConnection, timeout: Duration?) async throws -> BSONDocument {
        let reply = try await connection.run(command, database: source, keepsComment: true, timeout: timeout)
        return try reply.checked()
    }

    private static func payload(_ reply: BSONDocument) throws(SCRAMConversation.Failure) -> String {
        guard case .binary(let binary)? = reply["payload"] else { throw .malformedServerMessage("it has no payload") }
        let text = String(decoding: binary.data, as: UTF8.self)
        guard text.utf8.elementsEqual(binary.data) else { throw .malformedServerMessage("its payload isn't text") }
        return text
    }

    private static func describe(_ failure: SCRAMConversation.Failure, address: ServerAddress) -> DatabaseError {
        switch failure {
        case .serverSignatureMismatch:
            .connection(message: "\(address) couldn’t prove it knows the password, so PuggleDB stopped signing in. Something may be intercepting the connection.")
        case .nonceMismatch:
            .connection(message: "\(address) answered the sign-in with the wrong nonce, so PuggleDB stopped signing in.")
        case .tooFewIterations(let count):
            .connection(message: "\(address) asked for only \(count) password iterations; at least \(SCRAMConversation.minimumIterations) are needed.")
        case .serverError(let message):
            .server(ServerError(code: DatabaseError.authenticationFailedCode, codeName: "AuthenticationFailed", message: "Authentication failed: \(message)."))
        case .malformedServerMessage(let reason):
            .connection(message: "\(address)’s sign-in message couldn’t be read: \(reason).")
        }
    }
}

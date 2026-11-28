import Foundation

/// Signs in on a connection with the profile's mechanism and credentials. Never logs or quotes
/// the password, a secret access key, a session token or an identity provider's token; printing it shows only the
/// mechanism and the user.
struct Authenticator: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let mechanism: Authentication.Mechanism
    let username: String
    let password: String
    /// The database the user is defined in (`$external` for X.509, LDAP, Kerberos, AWS and OIDC).
    let source: String
    let cache = SaltedPasswordCache()
    /// MONGODB-AWS: where the credentials come from.
    let aws: AWSSignIn?
    /// GSSAPI: the service principal's settings and the Kerberos client.
    let kerberos: KerberosSignIn?
    /// MONGODB-OIDC: the token cache, the browser sign-in and the allowed hosts.
    let oidc: OIDCSignInContext?

    init(
        mechanism: Authentication.Mechanism,
        username: String,
        password: String,
        source: String,
        aws: AWSSignIn? = nil,
        kerberos: KerberosSignIn? = nil,
        oidc: OIDCSignInContext? = nil
    ) {
        self.mechanism = mechanism
        self.username = username
        self.password = password
        self.source = source
        self.aws = aws
        self.kerberos = kerberos
        self.oidc = oidc
    }

    var description: String { "Authenticator(\(mechanism.rawValue), user: \(username.isEmpty ? "none" : username))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["description": description]) }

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

    /// A sentence for Test Connection: "Signed in as alice with SCRAM-SHA-256." For AWS it asks the server who signed in
    /// (`connectionStatus`), to show the IAM ARN.
    func signedInDetail(on connection: WireConnection, certificateSubject: String?) async -> String {
        let effective = effectiveMechanism(for: connection.server)
        switch effective {
        case .x509:
            if !username.isEmpty { return "Signed in as \(username) with the client certificate (MONGODB-X509)." }
            let subject = certificateSubject.map { " (\($0))" } ?? ""
            return "Signed in with the client certificate\(subject), using MONGODB-X509."
        case .plain:
            return "Signed in as \(username) through LDAP (PLAIN)."
        case .gssapi:
            return "Signed in as \(username) with Kerberos."
        case .aws:
            return "Signed in with AWS IAM (\(await awsIdentity(on: connection)))."
        case .oidc:
            guard let issuer = await oidc?.cache.provider?.issuer else { return "Signed in with your identity provider." }
            return "Signed in with your identity provider (\(issuer.absoluteString))."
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
            case .gssapi:
                try await authenticateGSSAPI(on: connection, timeout: timeout)
            case .aws:
                try await authenticateAWS(on: connection, timeout: timeout)
            case .oidc:
                try await authenticateOIDC(on: connection, timeout: timeout)
            case .none, .automatic:
                return
            }
        } catch let refusal as ServerError {
            throw ErrorMapping.authenticationError(refusal, mechanism: effective)
        } catch let failure as SCRAMConversation.Failure {
            throw Self.describe(failure, address: connection.address)
        } catch let failure as AWSConversation.Failure {
            throw Self.describe(failure, address: connection.address)
        } catch OIDCFlowError.declined {
            // The person said no: the attempt ends as if they had stopped it.
            throw CancellationError()
        } catch let failure as OIDCFlowError {
            throw failure.databaseError
        } catch let failure as OIDCAuthenticationError {
            throw failure.databaseError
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
    func run(_ command: BSONDocument, on connection: WireConnection, timeout: Duration?) async throws -> BSONDocument {
        let reply = try await connection.run(command, database: source, keepsComment: true, timeout: timeout)
        return try reply.checked()
    }

    /// `saslStart` as the authentication spec writes it for MONGODB-AWS, GSSAPI and MONGODB-OIDC: the mechanism and the
    /// payload, without SCRAM's options.
    static func saslStart(mechanism: String, payload: [UInt8]) -> BSONDocument {
        ["saslStart": .int32(1), "mechanism": .string(mechanism), "payload": .binary(BSONBinary(subtype: 0, data: Data(payload)))]
    }

    /// A SASL reply's payload as bytes.
    static func binaryPayload(_ reply: BSONDocument, address: ServerAddress) throws -> [UInt8] {
        guard case .binary(let binary)? = reply["payload"] else {
            throw DatabaseError.connection(message: "\(address)’s sign-in message couldn’t be read: it has no payload.")
        }
        return [UInt8](binary.data)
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

    private static func describe(_ failure: AWSConversation.Failure, address: ServerAddress) -> DatabaseError {
        switch failure {
        case .nonceMismatch:
            .connection(message: "\(address) answered the AWS sign-in with the wrong nonce, so PuggleDB stopped signing in.")
        case .invalidHost:
            .connection(message: "\(address) named an AWS STS host that isn’t valid, so PuggleDB stopped signing in.")
        case .malformedServerMessage(let reason):
            .connection(message: "\(address)’s AWS sign-in message couldn’t be read: \(reason).")
        }
    }
}

// MARK: - MONGODB-AWS

/// What MONGODB-AWS sign-in needs: where its credentials come from, and the environment to read when they come from
/// there.
struct AWSSignIn: Sendable {
    var source: AWSCredentialSource
    var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }

    /// The credentials for a sign-in now: the connection's, or the environment's as it is at this moment (the spec reads
    /// it at each sign-in, in case something refreshed them).
    func credentials() -> AWSCredentials? {
        switch source {
        case .connection(let credentials): credentials
        case .environment: AWSCredentials.environment(environment())
        }
    }
}

extension Authenticator {
    /// MONGODB-AWS: the client's nonce, the server's nonce and STS host, then the signed `GetCallerIdentity` request.
    private func authenticateAWS(on connection: WireConnection, timeout: Duration?) async throws {
        guard let credentials = aws?.credentials() else {
            throw DatabaseError.configuration(message: "Enter the AWS access key ID and secret access key.")
        }
        let conversation = AWSConversation()
        let first = try await run(
            Self.saslStart(mechanism: AWSConversation.mechanismName, payload: conversation.clientFirstMessage), on: connection, timeout: timeout
        )
        let conversationID = first["conversationId"] ?? .int32(1)
        let clientFinal = try conversation.clientFinalMessage(
            serverFirst: try Self.binaryPayload(first, address: connection.address), credentials: credentials, date: Date()
        )
        let reply = try await run(CommandBuilder.saslContinue(conversationID: conversationID, payload: clientFinal), on: connection, timeout: timeout)
        guard reply["done"]?.flag == true else {
            throw DatabaseError.connection(message: "\(connection.address) didn’t finish the AWS sign-in.")
        }
    }

    /// Who the server says signed in: the IAM ARN from `connectionStatus`, else the access key ID's first characters.
    private func awsIdentity(on connection: WireConnection) async -> String {
        let reply = try? await connection.run(["connectionStatus": .int32(1)], database: "admin", timeout: .seconds(10)).checked()
        let users = reply?["authInfo"]?.documentValue?["authenticatedUsers"]?.arrayValue ?? []
        if let arn = users.lazy.compactMap({ $0.documentValue?["user"]?.stringValue }).first(where: { $0.hasPrefix("arn:") }) {
            return arn
        }
        return aws?.credentials()?.shortAccessKeyID ?? "AWS credentials"
    }
}

// MARK: - GSSAPI

/// What GSSAPI sign-in needs: the service principal's settings, Kerberos, and the resolver for canonical host names.
struct KerberosSignIn: Sendable {
    var settings: KerberosSettings
    var client: any KerberosClient = SystemKerberos()
    var canonicalizer: any HostCanonicalizing = SystemHostCanonicalizer()
}

extension Authenticator {
    static let gssapiMechanismName = "GSSAPI"

    /// GSSAPI (RFC 4752): Kerberos tokens with mutual authentication until the context is complete, then the security
    /// layer step. The server must have proved who it is before it may say the sign-in is done.
    private func authenticateGSSAPI(on connection: WireConnection, timeout: Duration?) async throws {
        guard let kerberos else { throw DatabaseError.configuration(message: "Kerberos sign-in isn’t available here.") }
        let service = await kerberos.settings.servicePrincipal(forHost: connection.address.host, canonicalizer: kerberos.canonicalizer)
        let user = username
        let client = kerberos.client
        let conversation: KerberosConversation
        do {
            conversation = try await BlockingWork.run { () throws(KerberosConversation.Failure) -> KerberosConversation in
                do throws(KerberosError) {
                    let context = try client.context(user: user, service: service)
                    return KerberosConversation(context: context, authorizationID: user)
                } catch {
                    throw .kerberos(error)
                }
            }
            var command = Self.saslStart(mechanism: Self.gssapiMechanismName, payload: try await BlockingWork.run { () throws(KerberosConversation.Failure) in
                try conversation.start()
            })
            command.append("autoAuthorize", .int32(1))
            var reply = try await run(command, on: connection, timeout: timeout)
            let conversationID = reply["conversationId"] ?? .int32(1)
            var rounds = 0
            while reply["done"]?.flag != true {
                rounds += 1
                guard rounds <= 10 else { throw DatabaseError.connection(message: "\(connection.address) didn’t finish the Kerberos sign-in.") }
                let message = try Self.binaryPayload(reply, address: connection.address)
                let answer = try await BlockingWork.run { () throws(KerberosConversation.Failure) in try conversation.respond(to: message) }
                reply = try await run(CommandBuilder.saslContinue(conversationID: conversationID, payload: answer), on: connection, timeout: timeout)
            }
            guard conversation.isFinished else {
                throw DatabaseError.connection(
                    message: "\(connection.address) ended the Kerberos sign-in before proving it’s \(service), so PuggleDB stopped signing in."
                )
            }
        } catch let failure as KerberosConversation.Failure {
            throw Self.describe(failure, user: user, service: service, address: connection.address)
        }
    }

    private static func describe(_ failure: KerberosConversation.Failure, user: String, service: KerberosServicePrincipal, address: ServerAddress) -> DatabaseError {
        switch failure {
        case .kerberos(let error):
            let message = error.message(user: user, service: service)
            switch error.operation {
            case .userName, .serviceName, .credentials: return .configuration(message: message)
            case .context, .message: return .connection(message: message)
            }
        case .malformedSecurityLayer:
            return .connection(message: "\(address)’s Kerberos security layer message couldn’t be read, so PuggleDB stopped signing in.")
        case .securityLayerRequired:
            return .configuration(message: "\(address) requires a Kerberos security layer, which PuggleDB doesn’t use: TLS protects the connection instead.")
        case .unexpectedMessage:
            return .connection(message: "\(address) sent more Kerberos messages than the sign-in has, so PuggleDB stopped signing in.")
        }
    }
}

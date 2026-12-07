import Foundation

/// What Test Connection hears while a connection opens.
struct RedshiftOpenSteps: Sendable {
    /// The stream is open (with its TLS version, if any).
    var connected: @Sendable (_ place: String, _ tlsVersion: String?) -> Void
    /// The startup message is about to go, for this user ("" when the token names the user).
    var signingIn: @Sendable (_ user: String) -> Void
    /// The server said OK.
    var signedIn: @Sendable (_ user: String, _ method: RedshiftSignInMethod) -> Void
}

/// Opens connections to one cluster or workgroup: the stream (with the SSL mode's fallbacks), the startup message with
/// Redshift's parameters, the sign-in with the credential the provider gives, and the profile's session settings (its
/// query group and statement timeout), within the login timeout. The provider is asked for every connection, so
/// temporary credentials and tokens are fetched again only when it says they must be; a credential Redshift refuses is
/// reported to the provider and, when it gives another, tried once more.
struct RedshiftConnectionFactory: Sendable {
    let profile: RedshiftProfile
    /// The endpoint connections go to: the profile's host, or the one AWS named for it.
    let host: String
    let port: Int
    let tls: RedshiftTLSPlan
    let streams: RedshiftStreamOpener
    let credentials: any RedshiftCredentialProvider
    let applicationName: String
    /// How long connecting and signing in may take; nil means no limit.
    let connectTimeout: Duration?
    /// Why the endpoint can't be reached, as AWS tells it (a paused cluster), asked only after a connection failed.
    let explainUnreachable: @Sendable () async -> String?
    /// The client's nonce for the SHA-256 digest exchange (tests fix it).
    var clientNonce: @Sendable () -> [UInt8] = { RedshiftPasswordDigest.clientNonce() }
    private let ids = LockedValue(0)

    init(profile: RedshiftProfile, host: String, port: Int, tls: RedshiftTLSPlan, streams: RedshiftStreamOpener,
         credentials: any RedshiftCredentialProvider, applicationName: String, connectTimeout: Duration?,
         explainUnreachable: @escaping @Sendable () async -> String? = { nil }) {
        self.profile = profile
        self.host = host
        self.port = port
        self.tls = tls
        self.streams = streams
        self.credentials = credentials
        self.applicationName = applicationName
        self.connectTimeout = connectTimeout
        self.explainUnreachable = explainUnreachable
    }

    /// "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439", for messages.
    var place: String { HostAddress(host: host, port: port).displayString }

    /// The login timeout for a profile: none for 0, at least 2 seconds otherwise.
    static func connectTimeout(_ profile: RedshiftProfile) -> Duration? {
        profile.loginTimeoutSeconds <= 0 ? nil : .seconds(max(profile.loginTimeoutSeconds, 2))
    }

    /// The SQL each connection runs once it has signed in: the profile's query group and statement timeout; nil when
    /// there's none.
    var setupSQL: String? {
        var statements: [String] = []
        let group = profile.queryGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        if !group.isEmpty { statements.append("SET query_group TO " + RedshiftLiterals.string(group)) }
        if let seconds = profile.statementTimeoutSeconds, seconds > 0 {
            statements.append("SET statement_timeout TO \(seconds * 1000)")
        }
        return statements.isEmpty ? nil : statements.joined(separator: "; ")
    }

    /// The startup message's parameters: the user (left out for a token that names it), the database, the client's
    /// name, UTF-8, ISO dates, floating-point numbers with every digit they hold, and what a token is.
    func startupParameters(database: String, credential: RedshiftCredential) -> [(String, String)] {
        var parameters: [(String, String)] = []
        let user = RedshiftSignInExchange.startupUser(for: credential, profileUser: profile.user)
        if !user.isEmpty { parameters.append(("user", user)) }
        parameters += [("database", database), ("application_name", applicationName), ("client_encoding", "UTF8"), ("DateStyle", "ISO"),
                       ("extra_float_digits", "2")]
        if case .identityProviderToken(let token) = credential {
            parameters += token.startupParameters.map { ($0.name, $0.value) }
        }
        return parameters
    }

    /// A signed-in connection to `database`. Throws `DatabaseError` with a sentence: a refused sign-in in Redshift's
    /// words, an endpoint that can't be reached with AWS's reason when it has one. `refused` hears what a server that
    /// refuses the startup says.
    func open(database: String, steps: RedshiftOpenSteps? = nil, refused: (PGNotice) -> Void = { _ in }) async throws -> PGClientConnection {
        var request = tls.first
        var tlsRetried = false
        var credential = try await credentials.credential(for: database)
        var credentialRetried = false
        while true {
            let clock = ContinuousClock()
            let start = clock.now
            let stream: any PGByteStream
            do {
                stream = try await streams.open(host: host, port: port, tls: request, timeout: connectTimeout)
            } catch let failure as PGTLSHandshakeFailure {
                // prefer: Redshift agreed to TLS but the handshake failed, so try again without it.
                if tls.mode == .prefer, !tls.signInNeedsTLS, !tlsRetried {
                    tlsRetried = true
                    request = nil
                    continue
                }
                throw failure.error
            } catch let failure as PGNegotiationError {
                refused(failure.notice)
                throw describe(failure.notice, credential: credential, database: database)
            } catch let error as DatabaseError {
                guard case .connection = error, !Task.isCancelled else { throw error }
                throw await unreachable(error)
            }
            steps?.connected(place, stream.tlsVersion)
            let remaining = connectTimeout.map { $0 - start.duration(to: clock.now) }
            do {
                return try await startup(on: stream, database: database, credential: credential, timeout: remaining, steps: steps)
            } catch let failure as PGStartupFailure {
                stream.close()
                let notice = failure.notice
                if !tlsRetried {
                    // allow goes on with TLS when a plain connection is refused, and prefer without it when an encrypted one is.
                    if tls.mode == .allow, stream.tlsVersion == nil, RedshiftSignInErrors.requiresTLS(notice), let required = tls.required {
                        tlsRetried = true
                        request = required
                        continue
                    }
                    if tls.mode == .prefer, stream.tlsVersion != nil, !tls.signInNeedsTLS, RedshiftSignInErrors.refusesPlainConnection(notice) {
                        tlsRetried = true
                        request = nil
                        continue
                    }
                }
                if RedshiftSignInErrors.refusesCredential(notice), !credentialRetried {
                    // Temporary credentials may have expired, or a secret been rotated: a provider that kept them gets new ones.
                    credentialRetried = true
                    await credentials.credentialRefused()
                    let next = try await credentials.credential(for: database)
                    if next != credential {
                        credential = next
                        continue
                    }
                }
                refused(notice)
                throw describe(notice, credential: credential, database: database)
            } catch {
                stream.close()
                throw error
            }
        }
    }

    private func describe(_ notice: PGNotice, credential: RedshiftCredential, database: String) -> DatabaseError {
        let user = RedshiftSignInExchange.startupUser(for: credential, profileUser: profile.user)
        let error = RedshiftSignInErrors.describe(notice, user: user, credential: credential, database: database, place: place, deployment: profile.deployment)
        // A temporary password for a user IAM didn't create says what may be missing.
        guard let hint = profile.authentication.missingUserHint(for: notice, user: user, deployment: profile.deployment),
              case .configuration(let message) = error else { return error }
        return .configuration(message: message + " " + hint)
    }

    /// A failure to reach the endpoint, with AWS's reason when it has one (a paused cluster), else what may be wrong.
    private func unreachable(_ error: DatabaseError) async -> DatabaseError {
        guard case .connection(let message) = error else { return error }
        if let explanation = await explainUnreachable(), !Task.isCancelled {
            return .connection(message: message + " " + explanation)
        }
        let advice = profile.deployment == .serverless
            ? "If the workgroup takes connections only from its VPC, connect through an SSH tunnel or a VPN."
            : "A paused cluster takes no connections until it’s resumed, and one that takes connections only from its VPC needs an SSH tunnel or a VPN."
        return .connection(message: message + " " + advice)
    }

    /// The startup message and sign-in on an open stream, then the profile's settings, up to the server's first
    /// ReadyForQuery.
    private func startup(on stream: any PGByteStream, database: String, credential: RedshiftCredential, timeout: Duration?,
                         steps: RedshiftOpenSteps?) async throws -> PGClientConnection {
        let place = place
        let exchange = RedshiftSignInExchange(credential: credential, usesTLS: stream.tlsVersion != nil, clientNonce: clientNonce)
        let user = RedshiftSignInExchange.startupUser(for: credential, profileUser: profile.user)
        let startupMessage = PGFrontend.startup(startupParameters(database: database, credential: credential))
        // The sentence names the login timeout, though only what's left of it is waited.
        let seconds = connectTimeout.map { $0.wholeSecondsText } ?? ""
        let advice = profile.deployment == .serverless
            ? " A workgroup that hasn’t run anything for a while takes a moment to start: try again, or allow more time in the connection’s settings."
            : ""
        steps?.signingIn(user)
        let connection = try await PGDeadline.run(timeout, expire: { stream.close() }, onTimeout: {
            DatabaseError.connection(message: "\(place) didn’t finish signing in within \(seconds)." + advice)
        }) {
            try await withTaskCancellationHandler {
                try await stream.send(startupMessage)
                var decoder = PGMessageDecoder()
                var serverParameters: [String: String] = [:]
                var key: (processID: Int32, secret: [UInt8]) = (0, [])
                while true {
                    let message: PGBackendMessage
                    if let decoded = try decoder.next() {
                        message = decoded
                    } else {
                        decoder.append(try await stream.receive())
                        continue
                    }
                    switch message {
                    case .authentication(let request):
                        if let reply = try exchange.respond(to: request, place: place) {
                            try await stream.send(reply)
                        }
                        if request == .ok { steps?.signedIn(user, exchange.method ?? .noPassword) }
                    case .parameterStatus(let name, let value):
                        serverParameters[name] = value
                    case .backendKeyData(let processID, let secret):
                        key = (processID, secret)
                    case .errorResponse(let notice):
                        throw PGStartupFailure(notice: notice)
                    case .noticeResponse, .negotiateProtocolVersion:
                        continue
                    case .readyForQuery(let status):
                        let id = ids.withLock { value -> Int in
                            value += 1
                            return value
                        }
                        let startup = PGClientConnection.Startup(
                            id: id, database: database, user: user.isEmpty ? serverParameters["session_authorization"] ?? "" : user, place: place,
                            processID: key.processID, secretKey: key.secret, parameters: serverParameters, transactionStatus: status,
                            signInMethod: .none
                        )
                        let canceller = self.canceller(usedTLS: stream.tlsVersion != nil)
                        return PGClientConnection(stream: stream, decoder: decoder, startup: startup, typeNames: PGTypeNames(), cancel: canceller)
                    default:
                        throw DatabaseError.connection(message: "\(place) sent \(message.name) while signing in, which PuggleDB didn’t expect.")
                    }
                }
            } onCancel: {
                stream.close()
            }
        }
        if let setupSQL {
            do {
                try await Self.runSetup(setupSQL, on: connection)
            } catch {
                await connection.close()
                throw error
            }
        }
        return connection
    }

    /// Runs the session's settings; a refusal is thrown in Redshift's words.
    static func runSetup(_ sql: String, on connection: PGClientConnection) async throws {
        var refusal: PGNotice?
        _ = try await connection.streamRun(sql, parameters: [], batchSize: 1) { part in
            if case .error(let notice) = part { refusal = notice }
        }
        if let refusal {
            throw DatabaseError.configuration(message: "Amazon Redshift refused the connection’s session settings: \(refusal.message).")
        }
    }

    /// Sends CancelRequests to the endpoint on connections of their own, encrypted like the connection they cancel for.
    private func canceller(usedTLS: Bool) -> @Sendable (Int32, [UInt8]) async -> Void {
        let streams = streams, host = host, port = port
        let request = usedTLS ? tls.required : nil
        let timeout = connectTimeout ?? .seconds(15)
        return { processID, secretKey in
            guard let stream = try? await streams.open(host: host, port: port, tls: request, timeout: timeout) else { return }
            defer { stream.close() }
            guard (try? await stream.send(PGFrontend.cancelRequest(processID: processID, secretKey: secretKey))) != nil else { return }
            // The server closes the connection once it has passed the request on.
            _ = try? await PGDeadline.run(.seconds(5), expire: { stream.close() }, onTimeout: { CancellationError() }) {
                while true { _ = try await stream.receive() }
            }
        }
    }
}

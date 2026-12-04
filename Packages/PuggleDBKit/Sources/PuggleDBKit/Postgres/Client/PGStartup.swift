import Foundation
import os

/// The server refused the startup (ErrorResponse before ReadyForQuery).
struct PGStartupFailure: Error {
    var notice: PGNotice
}

/// What a Test Connection run wants to hear while a connection opens.
struct PGOpenSteps: Sendable {
    /// The stream is open (with its TLS version, if any).
    var connected: @Sendable (_ place: String, _ tlsVersion: String?) -> Void
    /// The startup message is about to go.
    var signingIn: @Sendable () -> Void
    /// The server said OK.
    var signedIn: @Sendable (PGSignInMethod) -> Void
}

/// Opens connections to a session's servers: the stream (with the SSL mode's fallbacks), the startup message, sign-in,
/// and the server's parameters, within the connect timeout.
struct PGConnectionFactory: Sendable {
    let profile: PostgresProfile
    let tls: PGTLSPlan
    let streams: PGStreamOpener
    /// The role to sign in as (the profile's, else the Mac's user name, as PostgreSQL's own client does).
    let user: String
    let applicationName: String
    /// The `options` startup parameter.
    let startupOptions: String
    /// For each host: what to sign in with (an AWS IAM token is made for each connect).
    let credentials: @Sendable (PostgresHost) async throws -> PGSignInExchange.Credentials
    /// Nil means no limit.
    let connectTimeout: Duration?
    let typeNames: PGTypeNames
    private let ids = LockedValue(0)

    init(profile: PostgresProfile, tls: PGTLSPlan, streams: PGStreamOpener, user: String, applicationName: String, startupOptions: String,
         credentials: @escaping @Sendable (PostgresHost) async throws -> PGSignInExchange.Credentials, connectTimeout: Duration?, typeNames: PGTypeNames) {
        self.profile = profile
        self.tls = tls
        self.streams = streams
        self.user = user
        self.applicationName = applicationName
        self.startupOptions = startupOptions
        self.credentials = credentials
        self.connectTimeout = connectTimeout
        self.typeNames = typeNames
    }

    /// A signed-in connection to `database` on `host`. Throws `DatabaseError` with a sentence (a refused sign-in by
    /// its SQLSTATE), `PGStartupFailure` never. `refused` hears what a server that refuses the startup says.
    func open(_ host: PostgresHost, database: String, steps: PGOpenSteps? = nil, refused: (PGNotice) -> Void = { _ in }) async throws -> PGClientConnection {
        var request = tls.first
        var retried = false
        while true {
            let clock = ContinuousClock()
            let start = clock.now
            let stream: any PGByteStream
            do {
                stream = try await streams.open(host, tls: request, timeout: connectTimeout)
            } catch let failure as PGTLSHandshakeFailure {
                // prefer: the server agreed to TLS but the handshake failed, so try again without it.
                if tls.mode == .prefer, !retried {
                    retried = true
                    request = nil
                    continue
                }
                throw failure.error
            } catch let failure as PGNegotiationError {
                refused(failure.notice)
                throw PGSignInErrors.describe(failure.notice, user: user, database: database, place: host.displayString)
            }
            steps?.connected(host.displayString, stream.tlsVersion)
            let remaining = connectTimeout.map { $0 - start.duration(to: clock.now) }
            do {
                steps?.signingIn()
                return try await startup(on: stream, host: host, database: database, timeout: remaining, steps: steps)
            } catch let failure as PGStartupFailure {
                stream.close()
                // PostgreSQL's second tries: allow goes on with TLS after a plain connection was refused, and prefer
                // without TLS after an encrypted one was (pg_hba.conf's hostssl and hostnossl lines).
                if failure.notice.code == "28000", !retried {
                    if tls.mode == .allow, stream.tlsVersion == nil, let options = tls.options {
                        retried = true
                        request = PGTLSRequest(isRequired: true, options: options, signInNeedsTLS: tls.signInNeedsTLS)
                        continue
                    }
                    if tls.mode == .prefer, stream.tlsVersion != nil {
                        retried = true
                        request = nil
                        continue
                    }
                }
                refused(failure.notice)
                throw PGSignInErrors.describe(failure.notice, user: user, database: database, place: host.displayString)
            } catch {
                stream.close()
                throw error
            }
        }
    }

    /// The startup message and sign-in on an open stream, up to the server's first ReadyForQuery.
    private func startup(on stream: any PGByteStream, host: PostgresHost, database: String, timeout: Duration?, steps: PGOpenSteps?) async throws -> PGClientConnection {
        let place = host.displayString
        let credentials = try await credentials(host)
        let exchange = PGSignInExchange(credentials: credentials, usesTLS: stream.tlsVersion != nil, serverCertificate: stream.serverCertificate)
        // With standard_conforming_strings off, whatever the server, the database or the role says, a backslash in a string
        // PuggleDB writes could end it, and what follows run.
        var parameters: [(String, String)] = [
            ("user", user), ("database", database), ("application_name", applicationName), ("client_encoding", "UTF8"), ("DateStyle", "ISO"),
            ("standard_conforming_strings", "on"),
        ]
        if !startupOptions.isEmpty { parameters.append(("options", startupOptions)) }
        let startupMessage = PGFrontend.startup(parameters)
        // The sentence names the connect timeout, though only what's left of it is waited.
        let seconds = connectTimeout.map { $0.wholeSecondsText } ?? ""
        return try await PGDeadline.run(timeout, expire: { stream.close() }, onTimeout: {
            DatabaseError.connection(message: "\(place) didn’t finish signing in within \(seconds).")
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
                        if let reply = try await exchange.respond(to: request, place: place) {
                            try await stream.send(reply)
                        }
                        if request == .ok { steps?.signedIn(exchange.method ?? .none) }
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
                            id: id, database: database, user: serverParameters["session_authorization"] ?? user, place: place,
                            processID: key.processID, secretKey: key.secret, parameters: serverParameters, transactionStatus: status,
                            signInMethod: exchange.method ?? .none
                        )
                        let canceller = self.canceller(for: host, usedTLS: stream.tlsVersion != nil)
                        return PGClientConnection(stream: stream, decoder: decoder, startup: startup, typeNames: typeNames, cancel: canceller)
                    default:
                        throw DatabaseError.connection(message: "\(place) sent \(message.name) while signing in, which PuggleDB didn’t expect.")
                    }
                }
            } onCancel: {
                stream.close()
            }
        }
    }

    /// Sends CancelRequests to `host` on connections of their own, encrypted like the connection they cancel for.
    private func canceller(for host: PostgresHost, usedTLS: Bool) -> @Sendable (Int32, [UInt8]) async -> Void {
        let streams = streams
        let request = usedTLS ? tls.options.map { PGTLSRequest(isRequired: true, options: $0, isDirect: tls.isDirect) } : nil
        let timeout = connectTimeout ?? .seconds(15)
        return { processID, secretKey in
            guard let stream = try? await streams.open(host, tls: request, timeout: timeout) else { return }
            defer { stream.close() }
            guard (try? await stream.send(PGFrontend.cancelRequest(processID: processID, secretKey: secretKey))) != nil else { return }
            // The server closes the connection once it has passed the request on.
            _ = try? await PGDeadline.run(.seconds(5), expire: { stream.close() }, onTimeout: { CancellationError() }) {
                while true { _ = try await stream.receive() }
            }
        }
    }
}

/// Sentences for a server's refusal to let a connection in, by SQLSTATE.
enum PGSignInErrors {
    /// Whether the server is there but has no room for the connection: too many of them (the server's, the role's, the
    /// database's), or too little of something else it needs (SQLSTATE class 53).
    static func isFull(_ notice: PGNotice) -> Bool { notice.code.hasPrefix("53") }

    static func describe(_ notice: PGNotice, user: String, database: String, place: String) -> DatabaseError {
        let message = notice.message
        switch notice.code {
        case "28P01":
            return .configuration(message: "The server refused the password for \(user): it’s wrong, or \(user) can’t sign in with a password.")
        case "28000":
            if message.contains("pg_hba.conf") {
                return .configuration(message: "The server doesn’t let \(user) connect to \(database) this way: \(message). Its pg_hba.conf needs a line that allows it.")
            }
            return .configuration(message: "The server refused to sign in \(user): \(message).")
        case "3D000":
            return .configuration(message: "There’s no database \(database) on \(place). Check the database name.")
        case "42501":
            return .configuration(message: "\(user) isn’t allowed to connect to \(database): \(message).")
        case "57P03":
            return .connection(message: "\(place) isn’t taking connections right now (\(message)). Try again in a moment.")
        case "53300":
            return .connection(message: "\(place) has no room for another connection (\(message)). Close some connections, or raise max_connections on the server.")
        case "53200", "53100":
            return .connection(message: "\(place) couldn’t start a session (\(message)).")
        default:
            return .connection(message: "\(place) refused the connection: \(message) (SQLSTATE \(notice.code)).")
        }
    }
}

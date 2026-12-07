import Foundation
import Network
import PuggleDBKit

/// One client connection to a front, from its first message to its end: the startup checks, the sign-in Redshift asks
/// for, a session on the PostgreSQL server as the user's own role, and the relay between the two.
final class RedshiftStandInSession: Sendable {
    let id: Int
    let endpoint: RedshiftStandInEndpoint
    private let fronts: RedshiftStandInFronts
    private let connection: NWConnection
    private let client: RedshiftStandInStream
    private let live = RedshiftStandInLocked<Live?>(nil)
    private let ending = RedshiftStandInLocked<String?>(nil)

    /// What a signed-in session holds.
    private struct Live: Sendable {
        var user: String
        /// The PostgreSQL server's process ID, which the client is given as Redshift's PID.
        var processID: Int32
        /// The cancel key the client is given, the front's own.
        var key: [UInt8]
        var server: RedshiftStandInBackendLink
        var outbox: RedshiftStandInOutbox
    }

    /// Who signed in, and who the session runs as on the server.
    private struct SignedIn: Sendable {
        var user: String
        var role: String
        var rolePassword: String
        var method: RedshiftStandInSignIn.Method
        /// The role's password on the server is the one the stand-in's SQL chose when it made the user: the front gives it
        /// `rolePassword` before signing in as it.
        var setsRolePassword = false
    }

    /// The startup parameters a client may send: those Redshift's drivers send. Anything else is refused, as PostgreSQL
    /// 8.0 refuses a setting it doesn't know.
    static let allowedParameters: Set<String> = [
        "user", "database", "client_encoding", "datestyle", "timezone", "extra_float_digits", "application_name", "driver_version", "os_version",
        "plugin_name", "client_protocol_version", "driver_discovery_version", "idp_type", "provider_name", "token_type", "identity_namespace",
        "idc_client_display_name", "search_path", "options", "_pq_.compression",
    ]

    /// The startup parameters passed on to the server, by the name the server takes.
    static let forwardedParameters = ["application_name", "DateStyle", "TimeZone", "extra_float_digits", "search_path", "options"]

    /// How long a client has for its startup message and each sign-in reply.
    static let startupSeconds: Double = 60

    /// What a session that sat idle too long is told, unless the configuration says otherwise: PostgreSQL's sentences,
    /// since Redshift's aren't known.
    static let idleSessionMessage = "terminating connection due to idle-session timeout"
    static let idleTransactionMessage = "terminating connection due to idle-in-transaction timeout"

    init(id: Int, endpoint: RedshiftStandInEndpoint, fronts: RedshiftStandInFronts, connection: NWConnection) {
        self.id = id
        self.endpoint = endpoint
        self.fronts = fronts
        self.connection = connection
        client = RedshiftStandInStream(connection)
    }

    private var configuration: RedshiftStandInConfiguration { fronts.configuration }
    private var state: RedshiftStandInState { fronts.state }

    // MARK: From outside

    /// Whether a CancelRequest with this process ID and key is this session's.
    func matches(processID: Int32, key: [UInt8]) -> Bool {
        guard let live = live.value else { return false }
        return live.processID == processID && RedshiftStandInSignIn.isEqual(live.key, key)
    }

    /// Asks the server to cancel what the session runs.
    func cancelRunning() async {
        guard let server = live.value?.server else { return }
        await server.cancel()
    }

    /// Ends the session, telling the client `reason` in a FATAL error with SQLSTATE `code` first.
    func end(reason: String, code: String = "57P01") async {
        let isFirst = ending.withLock { ending -> Bool in
            guard ending == nil else { return false }
            ending = reason
            return true
        }
        guard isFirst else { return }
        guard let live = live.value else {
            client.close()
            return
        }
        live.outbox.put([RedshiftStandInWire.error(RedshiftStandInWireNotice(severity: "FATAL", code: code, message: reason))])
        live.outbox.close()
        await live.server.close()
    }

    // MARK: The session

    /// Serves the connection until it ends.
    func run() async {
        do {
            try await RedshiftStandInNetwork.start(connection, queue: DispatchQueue(label: "RedshiftStandIn.session.\(id)"), timeout: Self.startupSeconds)
        } catch {
            connection.forceCancel()
            return
        }
        let isSecured = fronts.context.takeSecured(connection.endpoint) || connection.metadata(definition: NWProtocolTLS.definition) != nil
        do {
            try await serve(isSecured: isSecured)
        } catch {
            // The client left or broke the protocol in the startup: there's no one to tell.
        }
        client.finish()
    }

    private func serve(isSecured: Bool) async throws {
        let first = try await client.readUntyped(timeout: Self.startupSeconds)
        var reader = RedshiftStandInWireReader(first.body)
        let code = try reader.int32()
        switch code {
        case RedshiftStandInRequestCode.cancelRequest:
            let processID = try reader.int32()
            await fronts.cancel(processID: processID, key: reader.rest())
            return
        case RedshiftStandInRequestCode.protocol30:
            break
        case RedshiftStandInRequestCode.sslRequest, RedshiftStandInRequestCode.gssEncryptionRequest:
            // Asked again after TLS started.
            return try await fail(RedshiftStandInWireNotice(severity: "FATAL", code: "08P01", message: "SSL negotiation packet received after it was done"))
        default:
            return try await fail(RedshiftStandInWireNotice(severity: "FATAL", code: "0A000",
                                                            message: "unsupported frontend protocol \(code >> 16).\(code & 0xFFFF): server supports 3.0 to 3.0"))
        }
        var startup: [String: String] = [:]
        for (name, value) in try RedshiftStandInWire.startupParameters(first.body) {
            let key = name.lowercased()
            guard Self.allowedParameters.contains(key) else {
                return try await fail(RedshiftStandInWireNotice(severity: "FATAL", code: "42704", message: "unrecognized configuration parameter \"\(name)\""))
            }
            startup[key] = value
        }
        let user = startup["user"].flatMap { $0.isEmpty ? nil : $0 }
        let usesToken = !(startup["idp_type"] ?? "").isEmpty
        guard user != nil || usesToken else {
            return try await fail(RedshiftStandInWireNotice(severity: "FATAL", code: "28000", message: "no PostgreSQL user name specified in startup packet"))
        }
        let database = startup["database"].flatMap { $0.isEmpty ? nil : $0 } ?? user ?? RedshiftStandInBackend.defaultDatabase
        if let encoding = startup["client_encoding"], RedshiftStandInShaper.encodingName(encoding) != "UNICODE" {
            return try await fail(RedshiftStandInWireNotice(severity: "FATAL", code: "22023",
                                                            message: "invalid value for parameter \"client_encoding\": \"\(encoding)\""))
        }
        if configuration.requiresTLS, !isSecured {
            await state.record(.refused(endpoint: endpoint.host, reason: "a connection without TLS, which the \(kindName) requires"))
            return try await fail(RedshiftStandInWireNotice(
                severity: "FATAL", code: "28000",
                message: "no pg_hba.conf entry for host \"::ffff:127.0.0.1\", user \"\(user ?? "")\", database \"\(database)\", SSL off"))
        }
        if fronts.sessionCount(on: endpoint) > configuration.maxConnections {
            await state.record(.refused(endpoint: endpoint.host, reason: "too many connections"))
            return try await fail(RedshiftStandInWireNotice(severity: "FATAL", code: "53300", message: "sorry, too many clients already"))
        }
        guard let signedIn = try await signIn(user: user, database: database, startup: startup) else { return }
        try await begin(signedIn, database: database, startup: startup)
    }

    /// "cluster" or "workgroup".
    private var kindName: String { endpoint.deployment == .provisioned ? "cluster" : "workgroup" }

    /// What the client is told when the server refuses the session after the front's sign-in. A user the server no longer
    /// has (dropped) or won't sign in (NOLOGIN, VALID UNTIL past) is refused as a wrong password is; anything else (a
    /// database that doesn't exist, CONNECTION LIMIT) in the server's words, with PostgreSQL 8.0's fields.
    static func sessionRefusal(_ notice: RedshiftStandInWireNotice, user: String) -> RedshiftStandInWireNotice {
        if notice.value("C") == "28P01" || notice.value("C") == "28000" { return RedshiftStandInSignIn.failure(user: user) }
        var notice = notice
        notice.fields.removeAll { !RedshiftStandInShaper.keptNoticeFields.contains($0.code) }
        return notice
    }

    /// Sends a FATAL error; the connection ends after it.
    private func fail(_ notice: RedshiftStandInWireNotice) async throws {
        try await client.send(RedshiftStandInWire.error(notice))
    }

    // MARK: Sign-in

    /// Asks for what Redshift asks of `user` and checks it: a token when the startup names an identity provider,
    /// a temporary password for IAM's users, the SHA-256 digest exchange for a `sha256|…` password, MD5 otherwise.
    /// A user SQL made, or whose password SQL changed, is checked against the password form the stand-in's SQL keeps on
    /// the server, so every stand-in in front of the server signs it in alike; a seeded user otherwise against the
    /// stand-in's own. Returns nil once the client has been refused.
    private func signIn(user: String?, database: String, startup: [String: String]) async throws -> SignedIn? {
        if !(startup["idp_type"] ?? "").isEmpty {
            return try await signInWithToken(user: user, startup: startup)
        }
        guard let user else { return nil }
        if await state.signsInWithCredentials(user) {
            return try await signInWithCredentials(user: user, database: database)
        }
        let stored = await fronts.backend.storedPassword(of: user)
        let known = await state.user(named: user)
        // A form the front can't read refuses the user, as a disabled password does.
        let verifier = stored.map { RedshiftStandInPasswordVerifier(storedForm: $0) ?? .disabled } ?? known?.verifier
        let rolePassword = stored != nil ? state.backendPassword(for: user) : known?.backendPassword
        switch verifier {
        case .sha256(let h1, let salt)?:
            let nonce = RedshiftStandInDigest.randomBytes(32)
            try await client.send(RedshiftStandInSignIn.digestRequest(salt: salt, nonce: nonce))
            let reply = try await client.readMessage(timeout: Self.startupSeconds)
            guard reply.kind == "d" else { return nil }
            let (digest, clientNonce) = try RedshiftStandInSignIn.digestReply(reply.body)
            guard let rolePassword, RedshiftStandInSignIn.isEqual(digest, RedshiftStandInSignIn.digest(h1: h1, serverNonce: nonce, clientNonce: clientNonce)) else {
                return try await refuse(user, method: .sha256, outcome: "wrong password")
            }
            return SignedIn(user: user, role: user, rolePassword: rolePassword, method: .sha256, setsRolePassword: stored != nil)
        case .md5(let md5)?:
            let salt = RedshiftStandInDigest.randomBytes(4)
            try await client.send(RedshiftStandInWire.authentication(5, salt))
            guard let reply = try await passwordReply() else { return nil }
            guard let rolePassword, reply == RedshiftStandInSignIn.md5Reply(verifier: md5, salt: salt) else {
                return try await refuse(user, method: .md5, outcome: "wrong password")
            }
            return SignedIn(user: user, role: user, rolePassword: rolePassword, method: .md5, setsRolePassword: stored != nil)
        case .disabled?, nil:
            // Asked as for any password, so a client can't tell an unknown user from a wrong password.
            try await client.send(RedshiftStandInWire.authentication(5, RedshiftStandInDigest.randomBytes(4)))
            guard try await passwordReply() != nil else { return nil }
            return try await refuse(user, method: .md5, outcome: verifier == nil ? "no such user" : "the user's password is disabled")
        }
    }

    /// Code 14: the token is checked by the stand-in's identity providers; the session runs as the user it names, made
    /// on first use with the roles its groups give.
    private func signInWithToken(user: String?, startup: [String: String]) async throws -> SignedIn? {
        try await client.send(RedshiftStandInWire.authentication(14))
        let reply = try await client.readMessage(timeout: Self.startupSeconds)
        guard reply.kind == "i" else { return nil }
        let token = RedshiftStandInSignIn.token(reply.body)
        switch fronts.identityProviders.check(token: token, startup: startup, user: user) {
        case .refused(let sentence):
            await state.record(.signIn(endpoint: endpoint.host, user: user ?? "", method: RedshiftStandInSignIn.Method.token.rawValue, outcome: sentence))
            try await fail(RedshiftStandInWireNotice(severity: "FATAL", code: "28000", message: sentence))
            return nil
        case .accepted(let role, let roles):
            guard let password = try await prepareRole(role, groups: roles, as: .role, creates: true) else {
                return try await refuse(user ?? role, method: .token, outcome: "the user couldn't be made")
            }
            return SignedIn(user: user ?? role, role: role, rolePassword: password, method: .token)
        }
    }

    /// Code 5 (or 3): a temporary password the fake AWS endpoint issued for this user, this cluster or workgroup and
    /// this database. The session runs as the database user the credentials are for.
    private func signInWithCredentials(user: String, database: String) async throws -> SignedIn? {
        let method: RedshiftStandInSignIn.Method = configuration.temporaryPasswordRequest == .cleartext ? .cleartext : .md5
        let salt = RedshiftStandInDigest.randomBytes(4)
        try await client.send(method == .cleartext ? RedshiftStandInWire.authentication(3) : RedshiftStandInWire.authentication(5, salt))
        guard let reply = try await passwordReply() else { return nil }
        let candidates = await state.credentials(for: user, target: endpoint.target, deployment: endpoint.deployment)
        let match = candidates.first { candidate in
            method == .cleartext ? candidate.password == reply : RedshiftStandInSignIn.md5Reply(password: candidate.password, user: user, salt: salt) == reply
        }
        guard let match else { return try await refuse(user, method: method, outcome: "no good temporary password") }
        guard match.allows(database: database) else {
            return try await refuse(user, method: method, outcome: "the credentials are for the database \(match.database ?? "")")
        }
        guard let password = try await prepareRole(match.sessionUser, groups: match.groups, as: .group, creates: match.createsUser) else {
            return try await refuse(user, method: method, outcome: "the database user \(match.sessionUser) doesn't exist")
        }
        return SignedIn(user: user, role: match.sessionUser, rolePassword: password, method: method)
    }

    /// The password of `role` on the server, making the role first when `creates` (or when the server has it, but the
    /// stand-in doesn't know its password), and granting it `groups`, which stand for Redshift's `principal`s. Nil when
    /// the role doesn't exist and isn't made.
    private func prepareRole(_ role: String, groups: [String], as principal: RedshiftStandInBackend.Principal, creates: Bool) async throws -> String? {
        let password: String
        if let known = await state.user(named: role) {
            password = known.backendPassword
        } else {
            if !creates {
                guard await fronts.backend.roleExists(role) else { return nil }
            }
            password = state.backendPassword(for: role)
            try await fronts.backend.ensureRole(role, password: password)
            await state.putUser(RedshiftStandInUser(name: role, verifier: .disabled, backendPassword: password))
        }
        try await fronts.backend.grant(groups, to: role, as: principal)
        return password
    }

    /// The text of the client's PasswordMessage; nil when it sent something else (it gave up).
    private func passwordReply() async throws -> String? {
        let reply = try await client.readMessage(timeout: Self.startupSeconds)
        guard reply.kind == "p" else { return nil }
        return RedshiftStandInWire.string(body: reply.body)
    }

    /// Refuses the sign-in: records why and sends Redshift's sentence.
    private func refuse(_ user: String, method: RedshiftStandInSignIn.Method, outcome: String) async throws -> SignedIn? {
        await state.record(.signIn(endpoint: endpoint.host, user: user, method: method.rawValue, outcome: outcome))
        try await fail(RedshiftStandInSignIn.failure(user: user))
        return nil
    }

    // MARK: After the sign-in

    /// Opens the session on the server, greets the client as Redshift does and relays until either side ends.
    private func begin(_ signedIn: SignedIn, database: String, startup: [String: String]) async throws {
        var parameters: [(String, String)] = [("client_encoding", "UTF8")]
        for name in Self.forwardedParameters {
            if let value = startup[name.lowercased()] { parameters.append((name, value)) }
        }
        // During a classic resize the cluster takes connections but refuses writes.
        if case .readOnly = await state.admission(to: endpoint) {
            parameters.append(("default_transaction_read_only", "on"))
        }
        // The stand-in's SQL reports the cluster's or the workgroup's own namespace.
        if let namespace = await fronts.namespaceID(of: endpoint) {
            parameters.append((RedshiftStandInBackend.namespaceSetting, namespace))
        }
        let sessionTimeout = await fronts.backend.sessionTimeout(of: signedIn.role, in: database)
        if signedIn.setsRolePassword {
            // When this fails, so does the sign-in on the server, which refuses the client below.
            try? await fronts.backend.setRolePassword(signedIn.role, to: signedIn.rolePassword)
        }
        let server: RedshiftStandInBackendLink
        do {
            server = try await fronts.backend.open(database: database, user: signedIn.role, password: signedIn.rolePassword, parameters: parameters)
        } catch let refusal as RedshiftStandInBackendRefusal {
            await state.record(.signIn(endpoint: endpoint.host, user: signedIn.user, method: signedIn.method.rawValue, outcome: refusal.notice.message))
            return try await fail(Self.sessionRefusal(refusal.notice, user: signedIn.user))
        } catch {
            await state.record(.signIn(endpoint: endpoint.host, user: signedIn.user, method: signedIn.method.rawValue, outcome: "\(error)"))
            return try await fail(RedshiftStandInWireNotice(severity: "FATAL", code: "08001",
                                                            message: "The local Redshift stand-in couldn’t reach its PostgreSQL server: \(error)"))
        }
        await state.record(.signIn(endpoint: endpoint.host, user: signedIn.user, method: signedIn.method.rawValue, outcome: "ok"))

        let level: Int
        let reportedLevel: Int?
        if configuration.parameterStatus == .standard, let requested = startup["client_protocol_version"] {
            level = max(0, min(Int(requested.trimmingCharacters(in: .whitespaces)) ?? 0, configuration.maxProtocolLevel))
            reportedLevel = level
        } else {
            level = 0
            reportedLevel = nil
        }
        let key = RedshiftStandInDigest.randomBytes(4)
        let outbox = RedshiftStandInOutbox()
        live.value = Live(user: signedIn.user, processID: server.processID, key: key, server: server, outbox: outbox)
        if ending.value != nil {
            await server.close()
            return
        }
        outbox.put([RedshiftStandInWire.authenticationOK]
            + RedshiftStandInShaper.greeting(profile: configuration.parameterStatus, server: server.parameters, user: signedIn.role, protocolLevel: reportedLevel)
            + [RedshiftStandInWire.backendKeyData(processID: server.processID, key: key), RedshiftStandInWire.readyForQuery(server.readyStatus)])

        await state.record(.sessionStarted(endpoint: endpoint.host, user: signedIn.user, session: server.processID, database: database,
                                           method: signedIn.method.rawValue, protocolLevel: level, parameters: startup))
        let backend = fronts.backend
        let types = await backend.typeMap(for: database)
        let shaper = RedshiftStandInShaper(level: level, profile: configuration.parameterStatus, database: database, types: types) { keys in
            await backend.columnFacts(keys, in: database)
        }
        let queries = self.state
        let sessions = self.fronts
        let processID = server.processID
        let facts = RedshiftStandInLocked(RedshiftStandInSessionFacts())
        let hooks = RedshiftStandInRelay.Hooks(
            endQuery: { id, outcome in await RedshiftStandInStatements.end(id, outcome, state: queries, facts: facts) },
            cancelMessage: { sessions.takeCancelMessage(for: processID) })
        let relay = RedshiftStandInRelay(shaper: shaper, outbox: outbox, hooks: hooks)
        let toServer = RedshiftStandInToServer(relay: relay, stream: server.stream)
        let statements = RedshiftStandInStatements.Context(
            fronts: fronts, processID: processID, user: signedIn.role, password: signedIn.rolePassword, database: database, deployment: endpoint.deployment,
            target: endpoint.target, isSuperuser: server.parameters["is_superuser"] == "on", shaper: shaper, facts: facts,
            transactionStatus: { relay.transactionStatus }, exchange: { sql in try await toServer.exchange(sql) })
        let watch = Task { await self.watchIdle(relay: relay, sessionLimit: sessionTimeout ?? self.idleSessionLimit) }
        let client = client
        let reason = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                await outbox.run(writingTo: client)
                client.finish()
                return nil
            }
            group.addTask {
                let reason = await self.readClient(relay: relay, toServer: toServer, statements: statements)
                await server.close()
                return reason
            }
            group.addTask {
                let reason = await self.readServer(relay: relay, server: server)
                // An exchange the client's reader waits for gets no reply now.
                relay.serverEnded()
                outbox.close()
                return reason
            }
            var first: String?
            for await reason in group where first == nil {
                first = reason
            }
            return first
        }
        watch.cancel()
        await relay.finish()
        await state.record(.sessionEnded(endpoint: endpoint.host, user: signedIn.user, reason: ending.value ?? reason ?? "the session ended"))
    }

    /// Redshift's idle session timeout when neither the user nor the configuration sets one: 4 hours on a provisioned
    /// cluster, 1 hour on Serverless.
    private var idleSessionLimit: Double {
        configuration.idleSessionSeconds ?? (endpoint.deployment == .provisioned ? 4 * 3600 : 3600)
    }

    /// Ends the session once it has waited for its client too long: `sessionLimit` seconds outside a transaction, the
    /// configuration's idle-transaction limit inside one. Returns when the session ends otherwise (the task is cancelled).
    private func watchIdle(relay: RedshiftStandInRelay, sessionLimit: Double) async {
        let transactionLimit = configuration.idleTransactionSeconds
        let tick = max(0.02, min(1, min(sessionLimit, transactionLimit) / 10))
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(tick))
            guard !Task.isCancelled, let quiet = relay.quietSeconds else { continue }
            if relay.transactionStatus == UInt8(ascii: "I") {
                guard quiet >= sessionLimit else { continue }
                await end(reason: configuration.idleSessionMessage ?? Self.idleSessionMessage, code: "57P05")
            } else {
                guard quiet >= transactionLimit else { continue }
                await end(reason: configuration.idleTransactionMessage ?? Self.idleTransactionMessage, code: "25P03")
            }
            return
        }
    }

    /// Reads the client's messages and sends them on to the server, in batches as they come. Each statement goes through
    /// the stand-in's SQL first (`RedshiftStandInStatements`), which logs it and says what the server gets in its place
    /// and what the client gets back. Returns why it stopped.
    private func readClient(relay: RedshiftStandInRelay, toServer: RedshiftStandInToServer, statements context: RedshiftStandInStatements.Context) async -> String {
        var statements = RedshiftStandInStatements(context: context)
        do {
            while true {
                let message = try await client.readMessage()
                var isLast = false
                var step = RedshiftStandInStatements.Step.none
                switch message.kind {
                case "Q":
                    step = await statements.query(RedshiftStandInWire.string(body: message.body))
                case "P":
                    step = await statements.parse(message)
                case "B":
                    step = statements.bind(message)
                case "D":
                    step = statements.describe(message)
                case "E":
                    step = await statements.execute(message)
                case "C":
                    step = statements.close(message)
                case "S":
                    step = statements.sync(message)
                case "H":
                    if !statements.isSkippingUntilSync { step.messages = [message] }
                case "X":
                    step.messages = [message]
                    isLast = true
                case "F":
                    step.places = [.local([RedshiftStandInWire.error(RedshiftStandInWireNotice(
                        severity: "ERROR", code: "0A000", message: "function calls through the protocol aren’t supported"))], endsWithReadyForQuery: true)]
                case "d", "c", "f":
                    // COPY data outside COPY: PostgreSQL ignores it too.
                    break
                default:
                    try? await toServer.flush()
                    relay.outbox.put([RedshiftStandInWire.error(RedshiftStandInWireNotice(
                        severity: "FATAL", code: "08P01", message: "invalid frontend message type \(message.type)"))])
                    relay.outbox.close()
                    return "the client broke the protocol"
                }
                toServer.add(step.messages, places: step.places)
                if isLast || !client.hasBufferedBytes || toServer.count >= 256 {
                    try await toServer.flush()
                }
                if isLast { return "the client left" }
            }
        } catch {
            return "the client left"
        }
    }

    /// Reads the server's replies and hands them to the relay. Returns why it stopped.
    private func readServer(relay: RedshiftStandInRelay, server: RedshiftStandInBackendLink) async -> String {
        do {
            while true {
                let message = try await server.stream.readMessage()
                let toServer = await relay.handle(message)
                if !toServer.isEmpty {
                    try await server.stream.send(toServer)
                }
                await relay.outbox.waitForSpace()
            }
        } catch {
            return "the server ended the session"
        }
    }

    /// `text` with every `PASSWORD '…'` replaced by `PASSWORD '***'`, as Redshift logs it.
    static func masked(_ text: String) -> String {
        guard text.range(of: "password", options: .caseInsensitive) != nil else { return text }
        return text.replacingOccurrences(of: #"(?i)(\bPASSWORD\s+)'(?:[^']|'')*'"#, with: "$1'***'", options: .regularExpression)
    }
}

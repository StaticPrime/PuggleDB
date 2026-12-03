import Foundation
import Network

/// Opens a session’s connections, each within the connect timeout: the stream (TCP, the greeting, TLS), the sign-in
/// (with a secret read again once when a sign-in with it is refused), then the profile’s session settings and init
/// statements. It also opens the short side connections that stop a running statement.
struct MySQLConnectionFactory: Sendable {
    let profile: MySQLProfile
    /// The host as the profile names it (trimmed): what TLS checks and IAM tokens are signed for.
    let host: String
    let port: Int
    let plan: MySQLTLSPlan
    let streams: MySQLStreamOpener
    var signIn: MySQLSignIn
    /// Nil means no limit.
    let connectTimeout: Duration?
    /// How long a connection waits for the server’s greeting: longer for Aurora, whose paused serverless instances
    /// hold it while they wake.
    let greetingLimit: Duration
    let commandTimeout: Duration?
    /// A read-only profile’s check of a statement, given the session’s `sql_mode`; nil allows everything.
    let readOnlyRefusal: (@Sendable (_ sql: String, _ sqlMode: String) -> String?)?
    /// The session’s `sql_mode` as the server’s facts give it, for the read-only check; set once they’re read.
    let sqlMode = LockedValue("")
    /// Whether the server is Amazon Aurora, as its facts say; nil until they’re read, when the profile’s kind stands in.
    let isAurora = LockedValue<Bool?>(nil)
    /// The account it signs in as, as `CURRENT_USER()` names it: empty until the facts are read.
    let account = LockedValue("")
    let appVersion: String
    /// Who hears about failover signs from the session’s connections, set once the session exists.
    let watch: LockedValue<MySQLFailoverWatch>
    private let counter = LockedValue(0)

    init(profile: MySQLProfile, host: String, plan: MySQLTLSPlan, streams: MySQLStreamOpener, signIn: MySQLSignIn, connectTimeout: Duration?,
         greetingLimit: Duration, commandTimeout: Duration?, readOnlyRefusal: (@Sendable (_ sql: String, _ sqlMode: String) -> String?)?,
         appVersion: String) {
        self.profile = profile
        self.host = host
        port = profile.effectivePort
        self.plan = plan
        self.streams = streams
        self.signIn = signIn
        self.connectTimeout = connectTimeout
        self.greetingLimit = greetingLimit
        self.commandTimeout = commandTimeout
        self.readOnlyRefusal = readOnlyRefusal
        self.appVersion = appVersion
        watch = LockedValue(MySQLFailoverWatch())
    }

    /// How long a sign-in with a secret waits before its last try when the secret read again still holds the refused
    /// password: a rotation finishing.
    static let rotationPause = Duration.milliseconds(2_500)

    /// "db.example.com:3306", for steps and errors.
    var place: String { HostAddress(host: host, port: port).displayString }

    /// The host’s name is Amazon RDS’s: the server is Amazon RDS for MySQL, unless it turns out to be Aurora.
    var isAmazonRDSHost: Bool { MySQLAmazonRDS.isHost(host) }

    /// Connections report a slow greeting as a server waking up: Aurora’s, by kind or by an RDS host name.
    var reportsWaking: Bool { profile.kind == .auroraMySQL || isAmazonRDSHost }

    /// Whether a sign-in without TLS may ask the server for its RSA public key: as the profile says, else only when nobody in
    /// between could answer with a key of their own, the server being on this Mac, or the SSH server the tunnel ends on.
    var mayFetchPublicKey: Bool {
        if let allows = profile.allowsPublicKeyRetrieval { return allows }
        guard profile.usesSSH || profile.proxy == nil else { return false }
        if let address = IPv4Address(host) { return address.isLoopback }
        if let address = IPv6Address(host) { return address.isLoopback }
        return ["localhost", "localhost."].contains(host.lowercased())
    }

    /// What every new connection sets, rather than trust the server’s defaults or its `init_connect`: the character set
    /// text goes and comes in, autocommit (a pooled connection’s change would otherwise be rolled back when it closes), and
    /// the server telling the client of a new default database (a `USE`).
    static let sessionStart = "NAMES utf8mb4 COLLATE utf8mb4_0900_ai_ci, autocommit = 1, session_track_schema = ON"

    /// The statements every new connection runs, and runs again after a reset: `sessionStart` and the profile’s time zone and
    /// SQL mode as one `SET` (with `transaction_read_only = ON` on a read-only profile, so even a stored function that
    /// writes is refused by the server), then its init statements one at a time. `backslashEscapes` is how the session reads
    /// backslashes in literals: as escapes, unless its `sql_mode` has `NO_BACKSLASH_ESCAPES`.
    static func setupStatements(_ profile: MySQLProfile, backslashEscapes: Bool = true) -> [String] {
        var assignments = [sessionStart]
        if let zone = profile.sessionTimeZone?.trimmingCharacters(in: .whitespaces), !zone.isEmpty {
            assignments.append("time_zone = " + literal(zone, backslashEscapes: backslashEscapes))
        }
        if let mode = profile.sqlMode?.trimmingCharacters(in: .whitespaces) {
            assignments.append("sql_mode = " + literal(mode, backslashEscapes: backslashEscapes))
        }
        if profile.isReadOnly { assignments.append("transaction_read_only = ON") }
        return ["SET " + assignments.joined(separator: ", ")] + MySQLInitStatements.split(profile.initStatements)
    }

    /// A string literal: quotes doubled, and backslashes too when the session reads them as escapes.
    static func literal(_ text: String, backslashEscapes: Bool = true) -> String {
        MySQLQuoting.string(text, backslashEscapes: backslashEscapes)
    }

    // MARK: Opening

    /// What a connection is opened for.
    enum Purpose: Sendable {
        /// The session’s own work: the profile’s session settings run on it, and the session hears from it.
        case session
        /// Stopping a statement that runs on another connection: without the session’s settings and hooks.
        case side
        /// Changing the account’s expired password: without the session’s settings and hooks, and telling the server
        /// that PuggleDB handles expired passwords (`CLIENT_CAN_HANDLE_EXPIRED_PASSWORDS`), so the server lets the
        /// account in, to do nothing but set a new one, rather than refuse the sign-in.
        case passwordChange
    }

    /// A signed-in connection to `database` (nil or empty: none), reporting Test Connection’s `connecting` and
    /// `authenticating` steps when `steps` is given and the connect’s progress to `progress`. Throws `DatabaseError`
    /// with a sentence, or `MySQLPasswordExpired` when the account’s password has expired. With `remote` it goes to that
    /// address rather than look the host up again.
    func open(database: String?, steps: StepReporter? = nil, progress: (@Sendable (MySQLConnectProgress) -> Void)? = nil,
              for purpose: Purpose = .session, at remote: NWEndpoint? = nil) async throws -> MySQLClientConnection {
        let database = database.flatMap { $0.isEmpty ? nil : $0 }
        var credentials = try await signIn.credentials()
        var refreshed = false
        while true {
            progress?(.connecting(host: host, port: port))
            steps?.running(.connecting, "Connecting to \(place)…")
            var wanted = MySQLHandshakeResponse.wanted(localFiles: profile.allowsLocalFiles && purpose == .session)
            if database == nil { wanted.remove(.connectWithDB) }
            if purpose == .passwordChange { wanted.insert(.canHandleExpiredPasswords) }
            let options = MySQLStreamOptions(connectTimeout: connectTimeout,
                                             greetingLimit: purpose == .side ? min(greetingLimit, .seconds(15)) : greetingLimit,
                                             reportsWaking: reportsWaking && purpose != .side, tls: plan, wanted: wanted, proxy: streams.proxy,
                                             remote: remote, progress: progress)
            let stream: any MySQLByteStream
            do {
                stream = try await streams.open(host: host, port: port, options: options)
            } catch let refusal as MySQLGreetingRefusal {
                throw MySQLSignInWords.refusal(refusal.error.serverError, user: credentials.user, database: database, place: place, signIn: signIn)
            } catch let unsupported as MySQLUnsupportedServer {
                // Refused right after its greeting, before signing in: Test Connection’s Connecting step says why.
                throw DatabaseError.configuration(message: MySQLServerSupport.refusal(greetingVersion: unsupported.versionText, kind: profile.kind)
                    ?? "PuggleDB doesn’t support this server (\(unsupported.versionText)).")
            }
            steps?.succeeded(.connecting, stream.tlsVersion.map { "Connected to \(place) with \($0)." } ?? "Connected to \(place) without TLS.")
            if credentials.isIAMToken, stream.tlsVersion == nil {
                stream.close()
                throw DatabaseError.configuration(
                    message: "\(place) offers no TLS, and an IAM token goes only over TLS. Turn TLS on for the server, or sign in with a password."
                )
            }
            progress?(.signingIn(user: credentials.user))
            steps?.running(.authenticating, "Signing in as \(credentials.user)…")
            let packets = MySQLDirectPackets(stream: stream)
            let ok: MySQLOK
            do {
                // The sign-in has the connect timeout too, and a cancel closes the stream, so a server that takes the
                // handshake response and never answers can’t hold the connect.
                let attributes = attributes
                let place = place
                let mayFetchPublicKey = mayFetchPublicKey
                ok = try await MySQLDeadline.run(connectTimeout, expire: { stream.close() }, onTimeout: { limit in
                    DatabaseError.connection(message: "\(place) didn’t answer the sign-in within \(limit.wholeSecondsText).")
                }) {
                    try await MySQLAuthenticator.signIn(packets, credentials: credentials, database: database, attributes: attributes,
                                                        mayFetchPublicKey: mayFetchPublicKey)
                }
            } catch let error as MySQLServerError {
                stream.close()
                if AuroraFailover.shouldRefetchSecret(after: error), signIn.usesSecret || signIn.usesIAM, !refreshed {
                    // A secret may have been rotated since it was read; a token may have been refused for a moment.
                    // Either is tried once more with a fresh one, after a pause when a rotation is still finishing.
                    refreshed = true
                    let fresh = try await signIn.credentials(refreshing: true)
                    if signIn.usesSecret, fresh.password == credentials.password { try await Task.sleep(for: Self.rotationPause) }
                    credentials = fresh
                    continue
                }
                if MySQLPasswordExpired.codes.contains(error.code) {
                    throw passwordExpired(usedTLS: stream.tlsVersion != nil)
                }
                let refusal = MySQLSignInWords.refusal(error, user: credentials.user, database: database, place: place, signIn: signIn)
                // MySQL refuses an account that requires TLS or a client certificate as it refuses a wrong password.
                if error.code == 1045, !signIn.usesIAM, !signIn.usesSecret, case .configuration(let message) = refusal,
                   let advice = plan.refusedPasswordAdvice(usedTLS: stream.tlsVersion != nil) {
                    throw DatabaseError.configuration(message: message + " " + advice)
                }
                throw refusal
            } catch let error as MySQLAuthError {
                stream.close()
                throw DatabaseError.configuration(message: error.message)
            } catch let error as MySQLProtocolError {
                stream.close()
                throw DatabaseError.connection(message: "\(place) sent a sign-in reply PuggleDB couldn’t read (\(error.reason)).")
            } catch {
                stream.close()
                throw error
            }
            var current = database ?? ""
            for change in ok.sessionChanges {
                if case .schema(let name) = change { current = name }
            }
            let id = counter.withLock { value -> Int in
                value += 1
                return value
            }
            let setupStatements = purpose == .session ? Self.setupStatements(profile, backslashEscapes: !ok.status.contains(.noBackslashEscapes)) : []
            let sqlMode = sqlMode
            let refusal = readOnlyRefusal.map { check in { @Sendable (sql: String) in check(sql, sqlMode.value) } }
            let isAurora = isAurora
            let account = account
            let kindIsAurora = profile.kind == .auroraMySQL
            let startup = MySQLClientConnection.Startup(
                id: id, database: database ?? "", place: place, currentDatabase: current, status: ok.status, readOnlyRefusal: refusal,
                commandTimeout: commandTimeout, allowsLocalFiles: profile.allowsLocalFiles && purpose == .session, setupStatements: setupStatements,
                hooks: purpose == .session ? hooks : MySQLClientConnection.Hooks(), serverIsAurora: { isAurora.value ?? kindIsAurora },
                account: { account.value }, isAmazonRDSHost: isAmazonRDSHost
            )
            let connection = MySQLClientConnection(stream: stream, leftover: packets.takeRemaining(), startup: startup)
            for statement in setupStatements {
                do {
                    _ = try await connection.runInternal(statement, options: RelationalExecuteOptions(timeout: connectTimeout))
                } catch let error as MySQLServerError where MySQLPasswordExpired.codes.contains(error.code) {
                    await connection.close()
                    throw passwordExpired(usedTLS: stream.tlsVersion != nil)
                } catch let error as MySQLServerError where !error.isTimeout {
                    await connection.close()
                    throw DatabaseError.configuration(message: "The connection’s session settings failed on \(place): \(error.message) (\(statement))")
                } catch {
                    await connection.close()
                    throw error
                }
            }
            if purpose == .session { try await identify(connection) }
            steps?.succeeded(.authenticating, "Signed in as \(credentials.user).")
            return connection
        }
    }

    /// The hooks a session’s connections get: the side connection that stops statements, and the session’s watch.
    private var hooks: MySQLClientConnection.Hooks {
        let factory = self
        return MySQLClientConnection.Hooks(killQuery: { stop in await factory.killQuery(stop) }, watch: watch)
    }

    /// The connection attributes every connection sends.
    var attributes: [(String, String)] {
        let name = profile.applicationName.trimmingCharacters(in: .whitespaces)
        return [("_client_name", "PuggleDB"), ("_client_version", appVersion), ("program_name", name.isEmpty ? "PuggleDB" : name)]
    }

    // MARK: Stopping statements

    /// Which server a connection reached, as text to compare: its UUID, and on Aurora its instance too. A name may lead to
    /// several servers (a cluster’s reader endpoint, a load balancer, a proxy), each with connection IDs of its own. Nil
    /// when the server won’t say.
    func identity(of connection: MySQLClientConnection) async throws -> String? {
        let sql = isAurora.value == true ? "SELECT @@server_uuid, @@aurora_server_id" : "SELECT @@server_uuid"
        do {
            let row = try await connection.runInternal(sql, options: RelationalExecuteOptions(timeout: connectTimeout)).last?.rows.first
            return row?.map { $0 ?? "" }.joined(separator: " ")
        } catch let error as MySQLServerError where !error.isTimeout {
            return nil
        }
    }

    /// Has a session’s connection say which server it reached, for the stops that may come; the first one says it once the
    /// facts are read.
    func identify(_ connection: MySQLClientConnection) async throws {
        guard isAurora.value != nil else { return }
        do {
            connection.server.set(try await identity(of: connection))
        } catch {
            await connection.close()
            throw error
        }
    }

    /// How long the server may take to answer a `KILL QUERY`.
    static let killLimit = Duration.seconds(15)
    /// How many side connections a stop opens when they reach other servers than the statement’s.
    static let killAttempts = 4

    /// Stops the statement `stop` is for: `KILL QUERY` on a short side connection to the address its connection reached,
    /// unless the stop has been withdrawn by the time that’s up; a side connection that reached another server than the
    /// statement’s, where its number is another connection’s, is tried again a few times. When Aurora refuses `KILL QUERY`,
    /// its `CALL mysql.rds_kill_query` (only on Aurora, by the server’s facts or else the profile’s kind: elsewhere the
    /// procedure doesn’t exist). Failures are ignored: the statement then runs to its end.
    func killQuery(_ stop: MySQLStatementStop) async {
        for _ in 0..<Self.killAttempts {
            guard !stop.isWithdrawn, let side = try? await open(database: nil, for: .side, at: stop.remote) else { return }
            var reachedIt = true
            try? await MySQLDeadline.run(Self.killLimit, expire: { side.closeNow() }, onTimeout: { _ in CancellationError() }) {
                if let server = stop.server { reachedIt = try await identity(of: side) == server }
                guard reachedIt, stop.send() else { return }
                try await Self.kill(stop.connectionID, on: side, isAurora: isAurora.value ?? (profile.kind == .auroraMySQL))
            }
            await side.close()
            if reachedIt { return }
        }
    }

    private static func kill(_ id: UInt32, on side: MySQLClientConnection, isAurora: Bool) async throws {
        do {
            _ = try await side.runInternal("KILL QUERY \(id)")
        } catch is MySQLServerError where isAurora {
            _ = try await side.runInternal("CALL mysql.rds_kill_query(\(id))")
        }
    }
}

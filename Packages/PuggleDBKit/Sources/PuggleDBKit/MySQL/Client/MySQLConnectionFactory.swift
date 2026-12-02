import Foundation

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
    let signIn: MySQLSignIn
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

    /// Connections report a slow greeting as a server waking up: Aurora’s, by kind or by an RDS host name.
    var reportsWaking: Bool { profile.kind == .auroraMySQL || RDSAuthToken.region(fromHost: host) != nil }

    /// The statements every new connection runs: the profile’s time zone and SQL mode as one `SET` (with
    /// `transaction_read_only = ON` on a read-only profile, so even a stored function that writes is refused by the
    /// server), then its init statements one at a time. `backslashEscapes` is how the session reads backslashes in
    /// literals: as escapes, unless its `sql_mode` has `NO_BACKSLASH_ESCAPES`.
    static func setupStatements(_ profile: MySQLProfile, backslashEscapes: Bool = true) -> [String] {
        var assignments: [String] = []
        if let zone = profile.sessionTimeZone?.trimmingCharacters(in: .whitespaces), !zone.isEmpty {
            assignments.append("time_zone = " + literal(zone, backslashEscapes: backslashEscapes))
        }
        if let mode = profile.sqlMode?.trimmingCharacters(in: .whitespaces) {
            assignments.append("sql_mode = " + literal(mode, backslashEscapes: backslashEscapes))
        }
        if profile.isReadOnly { assignments.append("transaction_read_only = ON") }
        var statements = assignments.isEmpty ? [] : ["SET " + assignments.joined(separator: ", ")]
        statements += MySQLInitStatements.split(profile.initStatements)
        return statements
    }

    /// A string literal: quotes doubled, and backslashes too when the session reads them as escapes.
    static func literal(_ text: String, backslashEscapes: Bool = true) -> String {
        let escaped = backslashEscapes ? text.replacingOccurrences(of: "\\", with: "\\\\") : text
        return "'" + escaped.replacingOccurrences(of: "'", with: "''") + "'"
    }

    // MARK: Opening

    /// A signed-in connection to `database` (nil or empty: none), reporting Test Connection’s `connecting` and
    /// `authenticating` steps when `steps` is given and the connect’s progress to `progress`. A side connection skips
    /// the session settings and the session’s hooks. Throws `DatabaseError` with a sentence.
    func open(database: String?, steps: StepReporter? = nil, progress: (@Sendable (MySQLConnectProgress) -> Void)? = nil,
              isSide: Bool = false) async throws -> MySQLClientConnection {
        let database = database.flatMap { $0.isEmpty ? nil : $0 }
        var credentials = try await signIn.credentials()
        var refreshed = false
        while true {
            progress?(.connecting(host: host, port: port))
            steps?.running(.connecting, "Connecting to \(place)…")
            var wanted = MySQLHandshakeResponse.wanted(localFiles: profile.allowsLocalFiles && !isSide)
            if database == nil { wanted.remove(.connectWithDB) }
            let options = MySQLStreamOptions(connectTimeout: connectTimeout, greetingLimit: isSide ? min(greetingLimit, .seconds(15)) : greetingLimit,
                                             reportsWaking: reportsWaking && !isSide, tls: plan, wanted: wanted, proxy: streams.proxy,
                                             progress: progress)
            let stream: any MySQLByteStream
            do {
                stream = try await streams.open(host: host, port: port, options: options)
            } catch let refusal as MySQLGreetingRefusal {
                throw MySQLSignInWords.refusal(refusal.error.serverError, user: credentials.user, database: database, place: place, signIn: signIn)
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
                ok = try await MySQLDeadline.run(connectTimeout, expire: { stream.close() }, onTimeout: { limit in
                    DatabaseError.connection(message: "\(place) didn’t answer the sign-in within \(limit.wholeSecondsText).")
                }) {
                    try await MySQLAuthenticator.signIn(packets, credentials: credentials, database: database, attributes: attributes)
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
                throw MySQLSignInWords.refusal(error, user: credentials.user, database: database, place: place, signIn: signIn)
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
            let setupStatements = isSide ? [] : Self.setupStatements(profile, backslashEscapes: !ok.status.contains(.noBackslashEscapes))
            let sqlMode = sqlMode
            let refusal = readOnlyRefusal.map { check in { @Sendable (sql: String) in check(sql, sqlMode.value) } }
            let startup = MySQLClientConnection.Startup(
                id: id, database: database ?? "", place: place, currentDatabase: current, status: ok.status, readOnlyRefusal: refusal,
                commandTimeout: commandTimeout, allowsLocalFiles: profile.allowsLocalFiles && !isSide, setupStatements: setupStatements,
                hooks: isSide ? MySQLClientConnection.Hooks() : hooks
            )
            let connection = MySQLClientConnection(stream: stream, leftover: packets.takeRemaining(), startup: startup)
            if !isSide {
                for statement in setupStatements {
                    do {
                        _ = try await connection.runInternal(statement, options: RelationalExecuteOptions(timeout: connectTimeout))
                    } catch let error as MySQLServerError where !error.isTimeout {
                        await connection.close()
                        throw DatabaseError.configuration(message: "The connection’s session settings failed on \(place): \(error.message) (\(statement))")
                    } catch {
                        await connection.close()
                        throw error
                    }
                }
            }
            steps?.succeeded(.authenticating, "Signed in as \(credentials.user).")
            return connection
        }
    }

    /// The hooks a session’s connections get: the side connection that stops statements, and the session’s watch.
    private var hooks: MySQLClientConnection.Hooks {
        let factory = self
        return MySQLClientConnection.Hooks(killQuery: { id in await factory.killQuery(id) }, watch: watch)
    }

    /// The connection attributes every connection sends.
    var attributes: [(String, String)] {
        let name = profile.applicationName.trimmingCharacters(in: .whitespaces)
        return [("_client_name", "PuggleDB"), ("_client_version", appVersion), ("program_name", name.isEmpty ? "PuggleDB" : name)]
    }

    // MARK: Stopping statements

    /// Stops the statement running on connection `id`: `KILL QUERY` on a short side connection, and when that’s refused,
    /// Aurora’s `CALL mysql.rds_kill_query`. Failures are ignored: the statement then runs to its end.
    func killQuery(_ id: UInt32) async {
        let side: MySQLClientConnection
        do {
            side = try await open(database: nil, isSide: true)
        } catch {
            return
        }
        do {
            _ = try await side.runInternal("KILL QUERY \(id)")
        } catch is MySQLServerError {
            _ = try? await side.runInternal("CALL mysql.rds_kill_query(\(id))")
        } catch {}
        await side.close()
    }
}

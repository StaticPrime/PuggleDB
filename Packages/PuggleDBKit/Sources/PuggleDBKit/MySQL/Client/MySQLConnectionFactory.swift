import Foundation
import Network

/// Opens a session’s connections, each within the connect timeout: the stream (TCP, the greeting, TLS), the sign-in
/// (with a secret read again once when a sign-in with it is refused) and which server the connection reached, then the
/// profile’s session settings and init statements. It also opens the short side connections that stop a running statement.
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
    /// How long a connection waits for the greeting once the server’s facts say it’s Aurora, whatever the profile’s kind.
    let auroraGreetingLimit: Duration
    let commandTimeout: Duration?
    /// A read-only profile’s check of a statement, given the session’s `sql_mode`; nil allows everything.
    let readOnlyRefusal: (@Sendable (_ sql: String, _ sqlMode: String) -> String?)?
    /// The session’s `sql_mode` as the server’s facts give it, for the read-only check; set once they’re read.
    let sqlMode = LockedValue("")
    /// Whether the server is Amazon Aurora, as its facts say; nil until they’re read, when the profile’s kind stands in.
    let isAurora = LockedValue<Bool?>(nil)
    /// Whether connections say which server they reached in Aurora’s form (`identityQuery(aurora:)`), as the server told
    /// the session’s first connection right after its sign-in (`auroraCheck`); nil until then, and when it wouldn’t say.
    let auroraIdentity = LockedValue<Bool?>(nil)
    /// Whether the server is Amazon RDS for MySQL, as its facts and the host’s name say (`MySQLServerInfo.isAmazonRDS`); nil
    /// until the facts are read, when the host’s name stands in.
    let isAmazonRDS = LockedValue<Bool?>(nil)
    /// The account it signs in as, as `CURRENT_USER()` names it: empty until the facts are read.
    let account = LockedValue("")
    /// The geographic spatial reference systems the server defines beyond MySQL’s own: MySQL’s own alone until they’re read.
    let spatialSystems = LockedValue(MySQLSpatialSystems.builtIn)
    let appVersion: String
    /// Who hears about failover signs from the session’s connections, set once the session exists.
    let watch: LockedValue<MySQLFailoverWatch>
    private let counter = LockedValue(0)

    init(profile: MySQLProfile, host: String, plan: MySQLTLSPlan, streams: MySQLStreamOpener, signIn: MySQLSignIn, connectTimeout: Duration?,
         greetingLimit: Duration, auroraGreetingLimit: Duration? = nil, commandTimeout: Duration?,
         readOnlyRefusal: (@Sendable (_ sql: String, _ sqlMode: String) -> String?)?, appVersion: String) {
        self.profile = profile
        self.host = host
        port = profile.effectivePort
        self.plan = plan
        self.streams = streams
        self.signIn = signIn
        self.connectTimeout = connectTimeout
        self.greetingLimit = greetingLimit
        self.auroraGreetingLimit = max(auroraGreetingLimit ?? greetingLimit, greetingLimit)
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

    /// Connections report a slow greeting as a server waking up: Aurora’s, by kind or once the server’s facts say so.
    var reportsWaking: Bool { profile.kind == .auroraMySQL || isAurora.value == true }

    /// How long the next connection waits for the greeting: as long as a paused instance may take to wake once the
    /// server’s facts say it’s Aurora.
    var currentGreetingLimit: Duration { isAurora.value == true ? auroraGreetingLimit : greetingLimit }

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

    /// MariaDB’s `sessionStart`: utf8mb4 in the server’s own default collation, since MariaDB has none of MySQL 8’s.
    static let mariaDBSessionStart = "NAMES utf8mb4, autocommit = 1, session_track_schema = ON"

    /// The statements every new connection runs, and runs again after a reset: `sessionStart` and the profile’s time zone and
    /// SQL mode as one `SET` (with `transaction_read_only = ON` on a read-only profile, so even a stored function that
    /// writes is refused by the server), then its init statements one at a time. `backslashEscapes` is how the session reads
    /// backslashes in literals: as escapes, unless its `sql_mode` has `NO_BACKSLASH_ESCAPES`.
    static func setupStatements(_ profile: MySQLProfile, backslashEscapes: Bool = true) -> [String] {
        if profile.kind == .mariaDB { return mariaDBSetupStatements(profile, backslashEscapes: backslashEscapes) }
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

    /// A MariaDB connection’s `setupStatements`: `mariaDBSessionStart` with the time zone and SQL mode, then `SET SESSION
    /// TRANSACTION READ ONLY` on a read-only profile (the variable’s name changed in MariaDB 11.1; the statement didn’t),
    /// then the init statements.
    static func mariaDBSetupStatements(_ profile: MySQLProfile, backslashEscapes: Bool) -> [String] {
        var assignments = [mariaDBSessionStart]
        if let zone = profile.sessionTimeZone?.trimmingCharacters(in: .whitespaces), !zone.isEmpty {
            assignments.append("time_zone = " + literal(zone, backslashEscapes: backslashEscapes))
        }
        if let mode = profile.sqlMode?.trimmingCharacters(in: .whitespaces) {
            assignments.append("sql_mode = " + literal(mode, backslashEscapes: backslashEscapes))
        }
        let readOnly = profile.isReadOnly ? ["SET SESSION TRANSACTION READ ONLY"] : []
        return ["SET " + assignments.joined(separator: ", ")] + readOnly + MySQLInitStatements.split(profile.initStatements)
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
    /// address rather than look the host up again. `refused` hears the server’s error when it refuses the connection. A
    /// session’s connection says which server it reached before anything else runs on it (`signedInIdentity`).
    func open(database: String?, steps: StepReporter? = nil, progress: (@Sendable (MySQLConnectProgress) -> Void)? = nil,
              for purpose: Purpose = .session, at remote: NWEndpoint? = nil,
              refused: (MySQLServerError) -> Void = { _ in }) async throws -> MySQLClientConnection {
        let database = database.flatMap { $0.isEmpty ? nil : $0 }
        var credentials = try await signIn.credentials()
        var refreshed = false
        while true {
            progress?(.connecting(host: host, port: port))
            steps?.running(.connecting, "Connecting to \(place)…")
            var wanted = MySQLHandshakeResponse.wanted(localFiles: profile.allowsLocalFiles && purpose == .session)
            if database == nil { wanted.remove(.connectWithDB) }
            if purpose == .passwordChange { wanted.insert(.canHandleExpiredPasswords) }
            // Each result column’s extended type name and format (uuid, inet6, json…), from MariaDB 10.5 on.
            if profile.kind == .mariaDB { wanted.insert(.mariaDBExtendedMetadata) }
            let options = MySQLStreamOptions(connectTimeout: connectTimeout,
                                             greetingLimit: purpose == .side ? min(currentGreetingLimit, .seconds(15)) : currentGreetingLimit,
                                             reportsWaking: reportsWaking && purpose != .side, tls: plan, wanted: wanted, proxy: streams.proxy,
                                             remote: remote, progress: progress, kind: profile.kind)
            let stream: any MySQLByteStream
            do {
                stream = try await streams.open(host: host, port: port, options: options)
            } catch let refusal as MySQLGreetingRefusal {
                refused(refusal.error.serverError)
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
            // A MariaDB server’s self-signed certificate waits for the password’s proof, which a token or no password can’t give.
            let pendingCertificate = stream.pendingCertificate
            if let pendingCertificate, credentials.password.isEmpty || credentials.isIAMToken {
                stream.close()
                throw DatabaseError.configuration(message: pendingCertificate.refusal)
            }
            progress?(.signingIn(user: credentials.user))
            steps?.running(.authenticating, "Signing in as \(credentials.user)…")
            let packets = MySQLDirectPackets(stream: stream)
            let ok: MySQLOK
            let identity: (server: String, keepsNumbers: Bool)?
            do {
                // The sign-in has the connect timeout too, and a cancel closes the stream, so a server that takes the
                // handshake response and never answers can’t hold the connect. A session’s connection then says which
                // server it reached within the same time, so a timeout or cancel there ends the connect as the sign-in’s
                // would: no statement of the person’s has run, and there’s nothing to stop.
                let attributes = attributes
                let place = place
                let mayFetchPublicKey = mayFetchPublicKey
                let identifies = purpose == .session
                let mariaDB = profile.kind == .mariaDB
                (ok, identity) = try await MySQLDeadline.run(connectTimeout, expire: { stream.close() }, onTimeout: { limit in
                    DatabaseError.connection(message: "\(place) didn’t answer the sign-in within \(limit.wholeSecondsText).")
                }) {
                    let outcome = try await MySQLAuthenticator.signIn(packets, credentials: credentials, database: database, attributes: attributes,
                                                                      mayFetchPublicKey: mayFetchPublicKey, mariaDB: mariaDB,
                                                                      provesCertificate: pendingCertificate != nil)
                    let ok = outcome.ok
                    // Nothing more is sent before the password proves a certificate that waits for it.
                    if let pendingCertificate {
                        guard let hash = outcome.passwordHash,
                              MariaDBCertificateProof.proves(info: ok.info, passwordHash: hash, scramble: packets.stream.greeting.scramble,
                                                             certificate: pendingCertificate.certificate) else { throw MariaDBUnprovenCertificate() }
                    }
                    guard identifies else { return (ok, nil) }
                    return (ok, try await signedInIdentity(packets))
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
                refused(error)
                let refusal = MySQLSignInWords.refusal(error, user: credentials.user, database: database, place: place, signIn: signIn)
                // MySQL refuses an account that requires TLS or a client certificate as it refuses a wrong password.
                if error.code == 1045, !signIn.usesIAM, !signIn.usesSecret, case .configuration(let message) = refusal,
                   let advice = plan.refusedPasswordAdvice(usedTLS: stream.tlsVersion != nil) {
                    throw DatabaseError.configuration(message: message + " " + advice)
                }
                throw refusal
            } catch is MariaDBUnprovenCertificate {
                stream.close()
                throw DatabaseError.configuration(message: pendingCertificate?.refusal ?? "The server’s certificate isn’t trusted.")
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
            let isAmazonRDS = isAmazonRDS
            let account = account
            let kindIsAurora = profile.kind == .auroraMySQL
            let hostIsAmazonRDS = isAmazonRDSHost
            let startup = MySQLClientConnection.Startup(
                id: id, database: database ?? "", place: place, currentDatabase: current, status: ok.status, readOnlyRefusal: refusal,
                commandTimeout: commandTimeout, allowsLocalFiles: profile.allowsLocalFiles && purpose == .session, setupStatements: setupStatements,
                spatialSystems: { [spatialSystems] in spatialSystems.value },
                hooks: purpose == .session ? hooks : MySQLClientConnection.Hooks(), serverIsAurora: { isAurora.value ?? kindIsAurora },
                account: { account.value }, serverIsAmazonRDS: { isAmazonRDS.value ?? hostIsAmazonRDS }, isMariaDB: profile.kind == .mariaDB
            )
            let connection = MySQLClientConnection(stream: stream, leftover: packets.takeRemaining(), startup: startup)
            // Known before anything runs on it, so even its settings and init statements can be stopped with KILL QUERY.
            connection.server.set(identity?.server)
            connection.keepsNumbers.set(identity?.keepsNumbers ?? false)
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

    /// The columns that end a row saying which server read it: its UUID, and on Aurora, whose instances share the cluster’s
    /// UUID, its instance too. A name may lead to several servers (a cluster’s reader endpoint, a load balancer, a proxy),
    /// each numbering its connections its own way. Every account may read them. MariaDB has no UUID: `mariaDB` columns
    /// say the server’s ID, host name and port (as `server_uuid`), then when it started (`mariaDBStartedColumn`).
    static func identityColumns(aurora: Bool, mariaDB: Bool = false) -> String {
        if mariaDB { return "CONCAT_WS(' ', @@server_id, @@hostname, @@port) AS server_uuid, \(mariaDBStartedColumn)" }
        return "@@server_uuid AS server_uuid" + (aurora ? ", @@aurora_server_id AS aurora_server_id" : "")
    }

    /// When a MariaDB server started, in seconds since 1970: exact, and the same for every statement, as MariaDB counts
    /// both `UNIX_TIMESTAMP()` and `Uptime` from the statement’s start. Every account may read it.
    static let mariaDBStartedColumn = "UNIX_TIMESTAMP() - CAST((SELECT VARIABLE_VALUE FROM information_schema.GLOBAL_STATUS "
        + "WHERE VARIABLE_NAME = 'UPTIME') AS SIGNED) AS mariadb_server_started"

    /// The statement a connection says which server it reached with, as `identityColumns` has a row say it, and the number
    /// that server knows the connection by (`connection_id`).
    static func identityQuery(aurora: Bool, mariaDB: Bool = false) -> String {
        "SELECT \(identityColumns(aurora: aurora, mariaDB: mariaDB)), CONNECTION_ID() AS connection_id"
    }

    /// Whether the server is Aurora, asked in a way that’s no error where it isn’t: a row (its instance) only on Aurora.
    static let auroraCheck = "SHOW VARIABLES LIKE 'aurora_server_id'"

    /// The form connections say which server they reached in (`identityQuery(aurora:)`), the same for all of a session’s
    /// connections so their answers compare: as the server told the first one (`auroraIdentity`), else as its facts say,
    /// else as the profile’s kind does.
    var identityForm: Bool { auroraIdentity.value ?? isAurora.value ?? (profile.kind == .auroraMySQL) }

    /// The statement this session’s connections say which server they reached with: MariaDB’s form on MariaDB connections
    /// (which reach only MariaDB, or are refused), else MySQL’s or Aurora’s (`identityForm`).
    var sessionIdentityQuery: String {
        profile.kind == .mariaDB ? Self.identityQuery(aurora: false, mariaDB: true) : Self.identityQuery(aurora: identityForm)
    }

    /// What a row of `identityQuery` says: which server read it, as text to compare, and whether that server knows the
    /// connection by `connectionID`, the number its greeting gave and the one `KILL QUERY` takes; something in between,
    /// such as a proxy, may number connections its own way. Nil for a row that doesn’t say.
    static func identity(from row: RelationalRow, connectionID: UInt32) -> (server: String, keepsNumbers: Bool)? {
        guard row.count > 1 else { return nil }
        let number = row[row.count - 1].flatMap { UInt64($0) }
        return (row.dropLast().map { $0 ?? "" }.joined(separator: " "), number == UInt64(connectionID))
    }

    /// Which server a connection reached, and whether that server knows it by its greeting’s number, as one statement says
    /// both (`identityQuery`): a side connection’s, before its `KILL QUERY`. Nil when the server won’t say.
    func identity(of connection: MySQLClientConnection) async throws -> (server: String, keepsNumbers: Bool)? {
        let sql = sessionIdentityQuery
        do {
            guard let row = try await connection.runInternal(sql, options: RelationalExecuteOptions(timeout: connectTimeout)).last?.rows.first else {
                return nil
            }
            return Self.identity(from: row, connectionID: connection.connectionID)
        } catch let error as MySQLServerError where !error.isTimeout {
            return nil
        }
    }

    /// What a session’s connection says right after its sign-in, before anything else runs on it: which server it reached,
    /// and whether that server knows it by its greeting’s number, so every statement after, its settings and the profile’s
    /// init statements too, can be stopped with `KILL QUERY` wherever that surely reaches it. The session’s first connection
    /// asks first whether the server is Aurora (`auroraCheck`), whose instances share the cluster’s UUID, and its answer sets
    /// the form for them all. Nil when the server won’t say, and when it won’t say whether it’s Aurora: the UUID alone might
    /// then be the one a cluster’s instances share, so that connection is one PuggleDB can’t be sure of (the session’s later
    /// connections say it in the form the server’s facts give). MariaDB connections, which never reach Aurora, ask only
    /// MariaDB’s form. Throws the server’s refusal when the account’s password has expired.
    private func signedInIdentity(_ packets: MySQLDirectPackets) async throws -> (server: String, keepsNumbers: Bool)? {
        if profile.kind != .mariaDB, auroraIdentity.value == nil, isAurora.value == nil {
            do {
                let named = try await Self.firstRow(of: Self.auroraCheck, on: packets) != nil
                auroraIdentity.set(named)
            } catch let error as MySQLServerError where !MySQLPasswordExpired.codes.contains(error.code) {
                return nil
            }
        }
        do {
            guard let row = try await Self.firstRow(of: sessionIdentityQuery, on: packets) else { return nil }
            return Self.identity(from: row, connectionID: packets.stream.greeting.connectionID)
        } catch let error as MySQLServerError where !MySQLPasswordExpired.codes.contains(error.code) {
            return nil
        }
    }

    /// The first row `sql` answers (nil for none) on a connection its sign-in still holds, read with the replies numbered
    /// as the client’s reader checks them. Throws the server’s refusal as `MySQLServerError`.
    private static func firstRow(of sql: String, on packets: MySQLDirectPackets) async throws -> RelationalRow? {
        var sequence = try await packets.send([MySQLCommand.query.rawValue] + Array(sql.utf8), sequenceID: 0)
        var tracker = MySQLResponseTracker(capabilities: packets.stream.capabilities)
        var columns = 0
        var first: RelationalRow?
        var refusal: MySQLServerError?
        while !tracker.isFinished {
            let packet = try await packets.next()
            guard packet.firstSequenceID == sequence || packet.isError else {
                throw MySQLProtocolError("a reply was numbered \(packet.firstSequenceID) where \(sequence) was due")
            }
            sequence = packet.sequenceID &+ 1
            switch try tracker.consume(packet, readsColumns: false) {
            case .columnCount(let count):
                columns = count
            case .row(let row) where first == nil:
                var reader = MySQLReader(row.payload)
                var values: RelationalRow = []
                for _ in 0..<columns { values.append(try reader.readLengthEncodedBytes().map { String(decoding: $0, as: UTF8.self) }) }
                first = values
            case .error(let error):
                refusal = error.serverError
            case .localFile:
                throw MySQLProtocolError("the server asked for a local file")
            case .ok, .column, .columnsEnded, .row, .endOfRows:
                break
            }
        }
        if let refusal { throw refusal }
        return first
    }

    /// How long the server may take to answer a `KILL QUERY`.
    static let killLimit = Duration.seconds(15)
    /// How many side connections a stop opens when they reach other servers than the statement’s.
    static let killAttempts = 4

    /// Stops the statement `stop` is for: `KILL QUERY` on a short side connection to the address its connection reached,
    /// unless the stop has been withdrawn by the time that’s up. It goes out only where PuggleDB is sure its number names
    /// the statement’s connection: the server knows both connections by the numbers their greetings gave, and the side
    /// connection checked, in one transaction with the `KILL QUERY`, that it reached the statement’s server (proxies keep a
    /// transaction on one server, as they don’t keep single statements). A side connection that reached another server,
    /// where the number is another connection’s, is tried again a few times. Where PuggleDB can’t be sure, nothing goes
    /// out, and the stop is refused (`MySQLStopRefusal`): the statement’s connection is closed instead, saying why. When
    /// Aurora refuses `KILL QUERY`, its `CALL mysql.rds_kill_query` (only on Aurora, by the server’s facts or else the
    /// profile’s kind: elsewhere the procedure doesn’t exist). Other failures are ignored: the statement then runs to its
    /// end.
    func killQuery(_ stop: MySQLStatementStop) async {
        guard stop.server != nil, stop.keepsNumbers else {
            stop.refuse(stop.server == nil ? .unknown : .renumbered)
            return
        }
        for _ in 0..<Self.killAttempts {
            guard !stop.isWithdrawn, let side = try? await open(database: nil, for: .side, at: stop.remote) else { return }
            let outcome = try? await MySQLDeadline.run(Self.killLimit, expire: { side.closeNow() }, onTimeout: { _ in CancellationError() }) {
                try await tryKill(stop, on: side)
            }
            await side.close()
            switch outcome {
            case .otherServer?:
                continue
            case .refused(let reason)?:
                stop.refuse(reason)
            case .done?, nil:
                break
            }
            return
        }
        stop.refuse(.otherServers)
    }

    /// How a side connection’s try at stopping a statement ended.
    private enum KillTry: Sendable {
        /// `KILL QUERY` went out, or the stop was withdrawn first.
        case done
        /// The side connection reached another server than the statement’s, or couldn’t say which.
        case otherServer
        /// PuggleDB can’t be sure `KILL QUERY` would reach the statement’s connection.
        case refused(MySQLStopRefusal)
    }

    /// One side connection’s try at the stop: the check that it reached the statement’s server, and that the server knows it
    /// by its greeting’s number, then `KILL QUERY`, in one transaction.
    private func tryKill(_ stop: MySQLStatementStop, on side: MySQLClientConnection) async throws -> KillTry {
        guard !stop.isWithdrawn else { return .done }
        do {
            _ = try await side.runInternal("START TRANSACTION")
        } catch let error as MySQLServerError where !error.isTimeout {
            return .refused(.transactionRefused)
        }
        guard let reached = try await identity(of: side), reached.server == stop.server else { return .otherServer }
        guard reached.keepsNumbers else { return .refused(.renumbered) }
        guard stop.send() else { return .done }
        try await Self.kill(stop.connectionID, on: side, isAurora: isAurora.value ?? (profile.kind == .auroraMySQL))
        stop.answered()
        _ = try? await side.runInternal("COMMIT")
        return .done
    }

    private static func kill(_ id: UInt32, on side: MySQLClientConnection, isAurora: Bool) async throws {
        do {
            _ = try await side.runInternal("KILL QUERY \(id)")
        } catch is MySQLServerError where isAurora {
            _ = try await side.runInternal("CALL mysql.rds_kill_query(\(id))")
        }
    }
}

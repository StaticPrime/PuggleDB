import CryptoKit
import Foundation
import Network
import Security
import os
@testable import PuggleDBKit

/// A MySQL server in the test’s process, listening on a free port of 127.0.0.1 and speaking the wire protocol: the
/// greeting (after a delay, or as an error, when asked), the SSLRequest and TLS (with the PostgreSQL fixture’s
/// certificate for `localhost`), every sign-in plug-in PuggleDB answers (with auth switches, caching_sha2_password’s
/// fast and full authentication, and RSA key requests), COM_QUERY with text rows, prepared statements with binary
/// rows, several results, `LOCAL INFILE`, warnings, session tracking, COM_PING, COM_INIT_DB, COM_RESET_CONNECTION,
/// `KILL QUERY`, and accounts whose password has expired, changed with `ALTER USER USER() IDENTIFIED BY …`.
///
/// Each test scripts the replies to its own statements with `Settings.respond`; the client’s own queries (the server’s
/// facts and which server it is, `aurora_version` and `aurora_server_id`, the `SET NAMES …` each connection starts with,
/// `SHOW WARNINGS`, `KILL QUERY`, `USE`, BEGIN/COMMIT/ROLLBACK) are answered here from the settings. Everything the
/// client sends is recorded in `events` and `requests`.
///
///     let server = try await ScriptedMySQLServer.start { settings in
///         settings.respond = { request in
///             request.sql == "SELECT name FROM t" ? .text(["name"], [["a"], [nil]]) : .ok()
///         }
///     }
///     defer { server.stop() }
///     let session = try await server.session()
final class ScriptedMySQLServer: Sendable {
    /// An account the server knows.
    struct Account: Sendable {
        var user: String
        var password: String
        var plugin: MySQLAuthPlugin
        /// caching_sha2_password only: the server has the account in its cache, so the first sign-in is a fast one.
        /// After a full authentication it’s cached anyway.
        var isCached: Bool
        /// mysql_clear_password only: checks the password sent in place of comparing it with `password`, as Aurora
        /// checks an IAM token.
        var verify: (@Sendable (String) -> Bool)?
        /// The password has expired (`PASSWORD EXPIRE`): signing in is refused with 1862, except to a client that says it
        /// handles expired passwords, which may then run nothing but `ALTER USER USER() IDENTIFIED BY …` (1820 for the
        /// rest) until it has.
        var isExpired = false
        /// Changing the password takes the current one (`PASSWORD REQUIRE CURRENT`): 3892 without `REPLACE`.
        var requiresCurrentPassword = false
        /// Signs in as the operating system’s user, through the server’s socket file (`auth_socket`): anyone who comes over
        /// the network is refused with 1698, whatever the password.
        var signsInThroughSocket = false

        init(user: String, password: String, plugin: MySQLAuthPlugin = .cachingSHA2Password, isCached: Bool = false,
             verify: (@Sendable (String) -> Bool)? = nil, isExpired: Bool = false, requiresCurrentPassword: Bool = false) {
            self.user = user
            self.password = password
            self.plugin = plugin
            self.isCached = isCached
            self.verify = verify
            self.isExpired = isExpired
            self.requiresCurrentPassword = requiresCurrentPassword
        }

        /// An IAM account as Aurora has it (`IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'`): the server asks for
        /// mysql_clear_password, and the token must be one the test keys signed for `host:port` and this user, made in
        /// the last 15 minutes.
        static func iam(user: String, host: String, port: Int, region: String = "us-east-1", credentials: AWSCredentials,
                        tokens: OSAllocatedUnfairLock<[String]>? = nil) -> Account {
            Account(user: user, password: "", plugin: .clearPassword, verify: { token in
                tokens?.withLock { $0.append(token) }
                return ScriptedMySQLServer.checkIAMToken(token, host: host, port: port, user: user, region: region, credentials: credentials)
            })
        }
    }

    struct Settings: Sendable {
        /// `@@version`, also in the greeting.
        var version = "8.0.42"
        /// The plug-in the greeting names.
        var authPlugin = MySQLAuthPlugin.cachingSHA2Password
        var accounts = [Account(user: "admin", password: ScriptedMySQLServer.password)]
        /// Offers TLS (`CLIENT_SSL`), with the fixture’s certificate for `localhost`.
        var offersTLS = false
        /// The newest TLS version it takes; nil for the newest the Mac has. Under TLS 1.2 it hands out sessions, as MySQL’s
        /// servers do.
        var tlsMaximumVersion: tls_protocol_version_t?
        /// The identity it presents with TLS: the fixture’s name and folder.
        var tlsIdentity = (name: "server", folder: "Fixtures/PostgresTLS")
        /// Takes only clients that present a certificate (any one), as an account with `REQUIRE X509` does.
        var requiresClientCertificate = false
        /// `require_secure_transport`: a sign-in without TLS is refused with 3159.
        var requiresTLS = false
        /// Has `aurora_version` (elsewhere there’s no such variable), and answers Aurora’s topology queries.
        var auroraVersion: String?
        /// `@@aurora_server_id`: the instance reached.
        var auroraServerID = "puggledb-test-instance-1"
        /// `@@server_uuid`: which server it is.
        var serverUUID = UUID().uuidString.lowercased()
        /// The number `CONNECTION_ID()` gives a connection, from the one its greeting gave: the same, as a server’s are, unless
        /// a test stands in for something in between that numbers connections its own way, such as a proxy.
        var connectionNumber: @Sendable (UInt32) -> UInt32 = { $0 }
        /// What a connection’s question of which server it reached (`MySQLConnectionFactory.identityQuery`) gets, given the
        /// answer the server has for it: that answer, unless a test has it wait, or refused, as by something in between
        /// that won’t pass the question on.
        var identityAnswer: @Sendable (ScriptedMySQLReply) -> ScriptedMySQLReply = { $0 }
        /// What the question whether the server is Aurora (`MySQLConnectionFactory.auroraCheck`) gets, given the answer the
        /// server has for it: that answer, unless a test has it refused.
        var auroraCheckAnswer: @Sendable (ScriptedMySQLReply) -> ScriptedMySQLReply = { $0 }
        /// Sent in place of the OK for `BEGIN` and `START TRANSACTION`, as by a server that won’t keep a transaction; nil
        /// takes them.
        var transactionRefusal: ScriptedMySQLError?
        /// `information_schema.replica_host_status`’s rows: SERVER_ID, SESSION_ID, CPU, REPLICA_LAG_IN_MILLISECONDS,
        /// LAST_UPDATE_TIMESTAMP. Empty: one row, the writer reached, updated now.
        var replicas: [[String?]] = []
        var innoDBReadOnly = false
        var readOnly = false
        var localInfile = true
        /// The databases besides the system ones; signing in to (or `USE` of) another is refused with 1049.
        var databases = ["pugshop"]
        /// How long the greeting waits once TCP is connected, as a paused serverless instance holds it.
        var greetingDelay = Duration.zero
        /// Only connections accepted after this many wait `greetingDelay`: a side connection that takes its time.
        var greetingDelayStartsAfter = 0
        /// The errors that end the session’s transaction, as InnoDB’s deadlock (1213) does.
        var rollsBackOn: Set<Int> = []
        /// How long `KILL QUERY` takes to do its work, as one that’s still on its way.
        var killDelay = Duration.zero
        /// Sent instead of the greeting (1040 too many connections, 1130 host not allowed).
        var greetingError: ScriptedMySQLError?
        /// The sequence ID the greeting goes out with: 0, as the protocol has it, unless a test numbers it wrongly.
        var greetingSequence: UInt8 = 0
        /// How far past its due sequence ID the sign-in’s OK goes out: 0, as the protocol has it, unless a test numbers
        /// it wrongly.
        var signInOKShift: UInt8 = 0
        /// Asked once a sign-in’s password has passed: an error to refuse it with all the same (1203 or 1226 for an account
        /// with no connections left), or nil to let it in.
        var signInRefusal: @Sendable () -> ScriptedMySQLError? = { nil }
        /// Sent in place of `KILL QUERY`’s OK: 1095, as Aurora answers its master user stopping another account’s
        /// statement. `CALL mysql.rds_kill_query` stops it only when `auroraVersion` is set; elsewhere the procedure
        /// doesn’t exist (1305).
        var killRefusal: ScriptedMySQLError?
        /// Offers `CLIENT_DEPRECATE_EOF`; without it results have EOF packets, as old servers send.
        var deprecatesEOF = true
        /// `SHOW WARNINGS`’s rows.
        var warnings: [ScriptedMySQLWarning] = []
        /// The geographic spatial reference systems a session reads as it starts (`MySQLSpatial.systemsSQL`): each one’s
        /// SRID and first axis (`"Lat",NORTH`).
        var spatialSystems: [[String?]] = []
        /// Replacements for the client’s facts query (`sql_mode`, `time_zone`, `hostname`…, by variable name). A `sql_mode`
        /// with `NO_BACKSLASH_ESCAPES` shows in the status flags too.
        var variables: [String: String] = [:]
        /// What COM_STMT_PREPARE answers for a statement: the columns it returns (none by default), or an error.
        var prepare: @Sendable (String) -> ScriptedMySQLPreparation = { _ in .columns([]) }
        /// `disconnect_on_expired_password`: off, every client is let in to an account whose password has expired (to do
        /// nothing but change it), whether or not it says it handles that.
        var disconnectsOnExpiredPassword = true
        /// Offers `CLIENT_CAN_HANDLE_EXPIRED_PASSWORDS`; without it no client can say it handles them.
        var handlesExpiredPasswords = true
        /// Says why a new password (`ALTER USER USER() IDENTIFIED BY …`) is refused; nil takes it.
        var refuseNewPassword: @Sendable (String) -> ScriptedMySQLError? = { _ in nil }
        /// How long a new password’s answer waits once the server has it.
        var passwordChangeDelay = Duration.zero
        /// Closes the connection on the first new password, before (false) or after (true) taking it, without answering;
        /// nil answers every one.
        var dropsFirstPasswordChange: Bool?
        /// Answers every statement the server doesn’t answer itself.
        var respond: @Sendable (ScriptedMySQLRequest) async -> ScriptedMySQLReply = { _ in .ok() }
    }

    /// The password the default account signs in with.
    static let password = "Pug-Test-Pass-1"

    let port: UInt16
    let settings: Settings
    private let listener: NWListener
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var events: [ScriptedMySQLEvent] = []
        var requests: [ScriptedMySQLRequest] = []
        var sessions: [UInt32: ScriptedMySQLSession] = [:]
        /// Every connection’s session from when it’s accepted until it ends, so it lives until it’s ready.
        var live: [ObjectIdentifier: ScriptedMySQLSession] = [:]
        var greetings: [String: ScriptedMySQLGreetingRecord] = [:]
        var cached: Set<String> = []
        /// The passwords changed since the server started, by user, and the users whose password expired since.
        var changedPasswords: [String: String] = [:]
        var expired: Set<String> = []
        var passwordChanges = 0
        var nextConnectionID: UInt32 = 100
        var accepted = 0
        var isStopped = false
    }

    private init(listener: NWListener, port: UInt16, settings: Settings) {
        self.listener = listener
        self.port = port
        self.settings = settings
        for account in settings.accounts where account.isCached {
            state.withLock { _ = $0.cached.insert(account.user) }
        }
    }

    /// A server listening on a free port of 127.0.0.1.
    static func start(_ configure: (inout Settings) -> Void = { _ in }) async throws -> ScriptedMySQLServer {
        var settings = Settings()
        configure(&settings)
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let box = ScriptedMySQLFramerBox()
        if settings.offersTLS {
            let identity = try ClientIdentity(pkcs12: try PGTestTLS.data(settings.tlsIdentity.name + ".p12", subdirectory: settings.tlsIdentity.folder),
                                              password: PGTestTLS.password).identity
            let tls = NWProtocolTLS.Options()
            let security = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
            if let maximum = settings.tlsMaximumVersion { sec_protocol_options_set_max_tls_protocol_version(security, maximum) }
            if let secIdentity = sec_identity_create(identity) { sec_protocol_options_set_local_identity(security, secIdentity) }
            sec_protocol_options_set_tls_resumption_enabled(security, true)
            sec_protocol_options_set_tls_tickets_enabled(security, true)
            if settings.requiresClientCertificate {
                sec_protocol_options_set_peer_authentication_required(security, true)
                sec_protocol_options_set_verify_block(security, { _, _, complete in complete(true) }, DispatchQueue(label: "ScriptedMySQLServer.tls"))
            }
            box.tlsOptions = tls
        }
        let framer = NWProtocolFramer.Options(definition: ScriptedMySQLGreetingFramer.definition)
        framer[ScriptedMySQLGreetingFramer.boxKey] = box
        parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        let listener = try NWListener(using: parameters)
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            ready.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let waiting = ready.withLock { value -> CheckedContinuation<UInt16, any Error>? in
                    defer { value = nil }
                    return value
                }
                switch state {
                case .ready: waiting?.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): waiting?.resume(throwing: error)
                default: if let waiting { ready.withLock { $0 = waiting } }
                }
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: DispatchQueue(label: "ScriptedMySQLServer.listener"))
        }
        let server = ScriptedMySQLServer(listener: listener, port: port, settings: settings)
        box.server = server
        listener.newConnectionHandler = { [weak server] connection in
            guard let server else { return connection.cancel() }
            server.accept(connection)
        }
        return server
    }

    // MARK: Profiles and sessions

    /// The fixture certificate the server presents, as a CA certificate a profile trusts (it signs itself).
    static func certificateAuthority() throws -> CACertificate {
        let identity = try PGTestTLS.identity("server")
        var reference: SecCertificate?
        SecIdentityCopyCertificate(identity, &reference)
        guard let reference else { throw CocoaError(.fileReadCorruptFile) }
        let der = SecCertificateCopyData(reference) as Data
        let pem = "-----BEGIN CERTIFICATE-----\n" + der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n-----END CERTIFICATE-----\n"
        return CACertificate(fileName: "scripted.pem", pem: pem)
    }

    /// A MySQL profile for this server, signing in as `user` (TLS when the server offers it, without checking the
    /// certificate). `host` may be "localhost", the name on the fixture’s certificate.
    func profile(user: String = "admin", database: String = "", host: String = "127.0.0.1", tlsMode: MySQLTLSMode? = nil,
                 _ configure: (inout MySQLProfile) -> Void = { _ in }) -> MySQLProfile {
        var profile = MySQLProfile(name: "Scripted", host: host, port: Int(port), database: database, authentication: .password(user: user),
                                   tlsMode: tlsMode ?? .preferred, certificateAuthorities: .system)
        // Long enough for a busy Mac while every suite runs at once; tests of timing out set their own.
        profile.connectTimeoutSeconds = 30
        // It offers no TLS unless it’s asked to, and tests reach it by made-up names too.
        profile.allowsPublicKeyRetrieval = true
        configure(&profile)
        return profile
    }

    /// The secrets the default account needs.
    var secrets: ConnectionSecrets { ConnectionSecrets(password: Self.password) }

    /// A session to this server through the real client.
    func session(user: String = "admin", database: String = "", connector: MySQLConnector = MySQLConnector(appVersion: "9.9.9"),
                 _ configure: (inout MySQLProfile) -> Void = { _ in }) async throws -> any MySQLSession {
        try await connector.connect(profile(user: user, database: database, configure), secrets: secrets)
    }

    func stop() {
        let sessions = state.withLock { state -> [ScriptedMySQLSession] in
            state.isStopped = true
            return Array(state.live.values)
        }
        listener.cancel()
        for session in sessions { session.close() }
    }

    // MARK: What it received

    /// Everything received, in order.
    var events: [ScriptedMySQLEvent] { state.withLock { $0.events } }
    /// The statements received (queries and prepared executions), in order, the client’s own included.
    var requests: [ScriptedMySQLRequest] { state.withLock { $0.requests } }
    /// The statements received that the script answered (the client’s own queries left out).
    var scriptedRequests: [ScriptedMySQLRequest] { requests.filter { !$0.isClientsOwn } }
    /// The SQL of every query and prepared statement received.
    var queries: [String] { requests.map(\.sql) }
    /// The sign-ins that reached the server.
    var signIns: [ScriptedMySQLEvent] { events.filter { if case .signIn = $0 { true } else { false } } }
    /// Connections accepted, signed in or not.
    var acceptedConnections: Int { state.withLock { $0.accepted } }
    /// Connections open now.
    var openSessions: Int { state.withLock { $0.sessions.count } }

    func record(_ event: ScriptedMySQLEvent) {
        state.withLock { $0.events.append(event) }
    }

    func record(_ request: ScriptedMySQLRequest) {
        state.withLock { $0.requests.append(request) }
    }

    // MARK: Server-side events

    /// Ends every connection at once, as a failover or a crash does.
    func dropConnections() {
        let sessions = state.withLock { Array($0.live.values) }
        for session in sessions { session.close() }
    }

    /// Ends one connection with an error first, as the server does to an idle connection (4031) or on shutdown (1053).
    /// Without `closing` only the error goes out, as when the client doesn’t hear the close.
    func end(connectionID: UInt32, with error: ScriptedMySQLError, closing: Bool = true) {
        state.withLock { $0.sessions[connectionID] }?.end(with: error, closing: closing)
    }

    /// `KILL QUERY id`: interrupts the statement that connection is waiting in.
    func kill(_ connectionID: UInt32) {
        record(.kill(connectionID))
        state.withLock { $0.sessions[connectionID] }?.interrupt()
    }

    // MARK: Connections

    /// The greeting for a new connection, made by the framer and kept for the session by the client’s address.
    func makeGreeting(for key: String) -> ScriptedMySQLGreetingRecord {
        var capabilities: MySQLCapabilities = [
            .longPassword, .foundRows, .longFlag, .connectWithDB, .noSchema, .odbc, .localFiles, .ignoreSpace, .protocol41, .interactive,
            .ignoreSigpipe, .transactions, .reserved, .secureConnection, .multiStatements, .multiResults, .psMultiResults, .pluginAuth,
            .connectAttributes, .pluginAuthLengthEncodedData, .sessionTrack, .queryAttributes,
        ]
        if settings.handlesExpiredPasswords { capabilities.insert(.canHandleExpiredPasswords) }
        if settings.deprecatesEOF { capabilities.insert(.deprecateEOF) }
        if settings.offersTLS { capabilities.insert(.ssl) }
        let id = state.withLock { state -> UInt32 in
            state.nextConnectionID += 1
            return state.nextConnectionID
        }
        let scramble = Self.scramble()
        let greeting = MySQLGreeting(serverVersion: settings.version, connectionID: id, scramble: scramble, capabilities: capabilities,
                                     authPlugin: settings.authPlugin.rawValue)
        let record = ScriptedMySQLGreetingRecord(greeting: greeting)
        state.withLock { $0.greetings[key] = record }
        return record
    }

    /// Whether `token` is an IAM token the keys signed for `host:port` and `user` in `region`, made in the last 15
    /// minutes: the token is made again for its own `X-Amz-Date` and compared.
    static func checkIAMToken(_ token: String, host: String, port: Int, user: String, region: String, credentials: AWSCredentials,
                              now: Date = Date()) -> Bool {
        guard let query = token.split(separator: "?", maxSplits: 1).last,
              let stamp = query.split(separator: "&").first(where: { $0.hasPrefix("X-Amz-Date=") })?.dropFirst("X-Amz-Date=".count),
              let date = AWSRequestSignature.date(fromAMZDate: String(stamp)) else { return false }
        guard now.timeIntervalSince(date) < TimeInterval(RDSAuthToken.lifetimeSeconds), date.timeIntervalSince(now) < 300 else { return false }
        return token == RDSAuthToken.make(host: host, port: port, user: user, region: region, credentials: credentials, date: date)
    }

    /// A new 20-byte scramble of printable characters, as MySQL makes them.
    static func scramble() -> [UInt8] {
        (0..<20).map { _ in UInt8.random(in: 0x21...0x7E) }
    }

    private func accept(_ connection: NWConnection) {
        let session = ScriptedMySQLSession(server: self, connection: connection)
        let stopped = state.withLock { state -> Bool in
            state.accepted += 1
            guard !state.isStopped else { return true }
            state.live[ObjectIdentifier(session)] = session
            return false
        }
        guard !stopped else { return connection.cancel() }
        session.start()
    }

    /// Forgets a session that ended.
    func release(_ session: ScriptedMySQLSession) {
        state.withLock { _ = $0.live.removeValue(forKey: ObjectIdentifier(session)) }
    }

    /// The greeting the framer sent to the client at `key`.
    func greeting(for key: String) -> ScriptedMySQLGreetingRecord? {
        state.withLock { $0.greetings.removeValue(forKey: key) }
    }

    func register(_ session: ScriptedMySQLSession, id: UInt32) -> Bool {
        state.withLock { state in
            guard !state.isStopped else { return false }
            state.sessions[id] = session
            return true
        }
    }

    func ended(_ id: UInt32) {
        state.withLock { _ = $0.sessions.removeValue(forKey: id) }
    }

    func isCached(_ user: String) -> Bool { state.withLock { $0.cached.contains(user) } }

    func cache(_ user: String) {
        state.withLock { _ = $0.cached.insert(user) }
    }

    /// An account as it is now, its password changed or expired since the server started, or neither.
    func current(_ account: Account) -> Account {
        state.withLock { state in
            var current = account
            if let password = state.changedPasswords[account.user] {
                current.password = password
                current.isExpired = false
            }
            if state.expired.contains(account.user) { current.isExpired = true }
            return current
        }
    }

    /// Gives an account a new password, which hasn’t expired, as another program would.
    func changePassword(of user: String, to password: String) {
        state.withLock { state in
            state.changedPasswords[user] = password
            state.expired.remove(user)
            state.cached.remove(user)
        }
    }

    /// Expires an account’s password (`ALTER USER … PASSWORD EXPIRE`).
    func expirePassword(of user: String) {
        state.withLock { _ = $0.expired.insert(user) }
    }

    /// Counts a password change; true for the first.
    func isFirstPasswordChange() -> Bool {
        state.withLock { state in
            state.passwordChanges += 1
            return state.passwordChanges == 1
        }
    }

    /// The new password in `ALTER USER USER() IDENTIFIED BY '…'` (and the current one after `REPLACE`), read back as the
    /// server reads literals; nil for another statement.
    static func passwordChange(_ sql: String, backslashEscapes: Bool) -> (new: String, current: String?)? {
        let start = "ALTER USER USER() IDENTIFIED BY "
        guard sql.hasPrefix(start) else { return nil }
        var rest = Substring(sql.dropFirst(start.count))
        func literal() -> String? {
            guard rest.popFirst() == "'" else { return nil }
            var text = ""
            while let character = rest.popFirst() {
                if character == "\\", backslashEscapes, let escaped = rest.popFirst() {
                    text.append(escaped)
                } else if character == "'" {
                    guard rest.first == "'" else { return text }
                    text.append(rest.removeFirst())
                } else {
                    text.append(character)
                }
            }
            return nil
        }
        guard let new = literal() else { return nil }
        guard !rest.isEmpty else { return (new, nil) }
        guard rest.hasPrefix(" REPLACE ") else { return nil }
        rest = rest.dropFirst(" REPLACE ".count)
        guard let current = literal(), rest.isEmpty else { return nil }
        return (new, current)
    }

    /// The RSA key pair caching_sha2_password and sha256_password encrypt with, made once per test process.
    static var rsaKey: SecKey { ScriptedMySQLRSAKey.shared.key }

    /// The public key as a server sends it: PEM, X.509 SubjectPublicKeyInfo.
    static let publicKeyPEM: [UInt8] = {
        guard let publicKey = SecKeyCopyPublicKey(rsaKey), let pkcs1 = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            fatalError("The scripted server couldn’t read its RSA public key.")
        }
        func length(_ count: Int) -> [UInt8] {
            if count < 0x80 { return [UInt8(count)] }
            if count < 0x100 { return [0x81, UInt8(count)] }
            return [0x82, UInt8(count >> 8), UInt8(count & 0xFF)]
        }
        let algorithm: [UInt8] = [0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00]
        let bitString: [UInt8] = [0x03] + length(pkcs1.count + 1) + [0x00] + [UInt8](pkcs1)
        let body = algorithm + bitString
        let der = [0x30] + length(body.count) + body
        let base64 = Data(der).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Array("-----BEGIN PUBLIC KEY-----\n\(base64)\n-----END PUBLIC KEY-----\n".utf8)
    }()
}

/// The scripted server’s RSA key pair.
///
/// `@unchecked Sendable`: it holds one `SecKey` in a `let`; the Security framework allows using a key from any thread.
final class ScriptedMySQLRSAKey: @unchecked Sendable {
    static let shared = ScriptedMySQLRSAKey()
    let key: SecKey

    private init() {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            fatalError("The scripted server couldn’t make its RSA key.")
        }
        self.key = key
    }
}

/// The greeting a connection got, and what the framer saw before handing the connection over.
final class ScriptedMySQLGreetingRecord: @unchecked Sendable {
    let greeting: MySQLGreeting
    private let lock = NSLock()
    private var usedTLSValue = false

    init(greeting: MySQLGreeting) {
        self.greeting = greeting
    }

    /// The client sent an SSLRequest and TLS started.
    var usedTLS: Bool {
        get { lock.withLock { usedTLSValue } }
        set { lock.withLock { usedTLSValue = newValue } }
    }
}

/// An error the server sends.
struct ScriptedMySQLError: Hashable, Sendable {
    var code: Int
    var sqlState: String
    var message: String

    init(code: Int, sqlState: String = "HY000", message: String) {
        self.code = code
        self.sqlState = sqlState
        self.message = message
    }

    var packet: [UInt8] {
        var writer = MySQLWriter()
        writer.write(0xFF)
        writer.writeUInt16(UInt16(code))
        writer.write(UInt8(ascii: "#"))
        writer.write(Array(sqlState.utf8.prefix(5)))
        writer.write(Array(message.utf8))
        return writer.bytes
    }
}

/// A row of `SHOW WARNINGS`.
struct ScriptedMySQLWarning: Hashable, Sendable {
    var level: String
    var code: Int
    var message: String
}

/// A statement the server received.
struct ScriptedMySQLRequest: Hashable, Sendable {
    var sql: String
    /// A prepared execution’s values as text: numbers in decimal, binary values `0x…`, NULL as nil.
    var parameters: [String?]
    /// The wire types the values came as.
    var parameterTypes: [MySQLFieldType]
    var isPrepared: Bool
    var connectionID: UInt32
    /// The connection’s database when it ran.
    var database: String
    /// One of the client’s own queries, which the server answered itself.
    var isClientsOwn: Bool
}

/// One thing the server received.
enum ScriptedMySQLEvent: Hashable, Sendable {
    case sslRequest
    case signIn(user: String, database: String?, plugin: String, attributes: [String: String], usedTLS: Bool, connectionID: UInt32)
    case authSwitch(plugin: String)
    case fullAuthentication
    case publicKeyRequest
    case signedIn(user: String)
    case refused(code: Int)
    case query(String)
    case prepare(String)
    case execute(String)
    case closeStatement(UInt32)
    case command(UInt8)
    case localFile(name: String, bytes: [UInt8])
    case kill(UInt32)
}

/// A column of a scripted result.
struct ScriptedMySQLColumn: Hashable, Sendable {
    var definition: MySQLColumnDefinition

    init(_ name: String, type: MySQLFieldType, flags: MySQLColumnFlags = [], characterSetID: UInt16 = MySQLCharacterSet.utf8mb4DefaultID,
         columnLength: UInt32 = 0, decimals: UInt8 = 0) {
        definition = MySQLColumnDefinition(schema: "pugshop", table: "t", orgTable: "t", name: name, orgName: name, characterSetID: characterSetID,
                                           columnLength: columnLength, type: type, flags: flags, decimals: decimals)
    }

    static func varchar(_ name: String) -> ScriptedMySQLColumn { ScriptedMySQLColumn(name, type: .varString, columnLength: 160) }
    static func int(_ name: String, unsigned: Bool = false) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .long, flags: unsigned ? [.unsigned, .number] : [.number], characterSetID: MySQLCharacterSet.binaryID, columnLength: 11)
    }
    static func bigint(_ name: String, unsigned: Bool = false) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .longLong, flags: unsigned ? [.unsigned, .number] : [.number], characterSetID: MySQLCharacterSet.binaryID, columnLength: 20)
    }
    static func decimal(_ name: String, precision: UInt32 = 10, scale: UInt8 = 2) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .newDecimal, flags: [.number], characterSetID: MySQLCharacterSet.binaryID, columnLength: precision + 2, decimals: scale)
    }
    static func double(_ name: String) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .double, flags: [.number], characterSetID: MySQLCharacterSet.binaryID, columnLength: 22, decimals: 31)
    }
    static func float(_ name: String) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .float, flags: [.number], characterSetID: MySQLCharacterSet.binaryID, columnLength: 12, decimals: 31)
    }
    static func datetime(_ name: String, fractionalDigits: UInt8 = 0) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .dateTime, flags: [.binary], characterSetID: MySQLCharacterSet.binaryID, columnLength: 26, decimals: fractionalDigits)
    }
    static func date(_ name: String) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .date, flags: [.binary], characterSetID: MySQLCharacterSet.binaryID, columnLength: 10)
    }
    static func time(_ name: String, fractionalDigits: UInt8 = 0) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .time, flags: [.binary], characterSetID: MySQLCharacterSet.binaryID, columnLength: 17, decimals: fractionalDigits)
    }
    static func blob(_ name: String) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .blob, flags: [.blob, .binary], characterSetID: MySQLCharacterSet.binaryID, columnLength: 65_535)
    }
    static func text(_ name: String) -> ScriptedMySQLColumn { ScriptedMySQLColumn(name, type: .blob, flags: [.blob], columnLength: 262_140) }
    static func json(_ name: String) -> ScriptedMySQLColumn {
        ScriptedMySQLColumn(name, type: .json, flags: [.blob, .binary], characterSetID: MySQLCharacterSet.binaryID, columnLength: 4_294_967_295)
    }
}

/// What COM_STMT_PREPARE answers.
enum ScriptedMySQLPreparation: Sendable {
    /// The statement is prepared, and returns these columns; parsing it left this many warnings.
    case columns([ScriptedMySQLColumn], warnings: UInt16 = 0)
    case error(ScriptedMySQLError)
    /// Waits for a lock; `KILL QUERY` interrupts it with 1317, and otherwise it ends as a lock wait timeout (1205).
    case delay(Duration)
}

/// What a statement returns.
indirect enum ScriptedMySQLReply: Sendable {
    case ok(affectedRows: UInt64 = 0, lastInsertID: UInt64 = 0, warnings: UInt16 = 0, info: String = "")
    case error(ScriptedMySQLError)
    /// A result set; values are text (binary-charset columns take `0x…`), sent in the text or binary protocol as the
    /// statement came.
    case rows(columns: [ScriptedMySQLColumn], rows: [[String?]], warnings: UInt16 = 0)
    /// Several results, as a CALL returns them: each but the last says more follow.
    case results([ScriptedMySQLReply])
    /// Asks for a local file, then answers OK with one row for each line received.
    case localFile(name: String)
    /// Waits before answering; `KILL QUERY` interrupts it with 1317.
    case delay(Duration, then: ScriptedMySQLReply)
    /// Ends the connection without a word, as a lost network does.
    case dropConnection
    /// Numbered `by` past where it’s due, as a server or a proxy that loses count sends it.
    case misnumbered(ScriptedMySQLReply, by: UInt8)

    /// A result of VARCHAR columns.
    static func text(_ names: [String], _ rows: [[String?]]) -> ScriptedMySQLReply {
        .rows(columns: names.map { .varchar($0) }, rows: rows)
    }

    static func error(_ code: Int, _ message: String, sqlState: String = "HY000") -> ScriptedMySQLReply {
        .error(ScriptedMySQLError(code: code, sqlState: sqlState, message: message))
    }
}

// MARK: The greeting framer

/// The framer’s per-listener settings.
final class ScriptedMySQLFramerBox: @unchecked Sendable {
    weak var server: ScriptedMySQLServer?
    var tlsOptions: NWProtocolTLS.Options?
}

/// Writes the greeting when a connection starts (after the settings’ delay), then reads the client’s first packet: an
/// SSLRequest starts TLS above the framer; anything else is handed up to the session. Afterwards it passes bytes
/// through.
final class ScriptedMySQLGreetingFramer: NWProtocolFramerImplementation {
    static let label = "Scripted MySQL greeting"
    static let definition = NWProtocolFramer.Definition(implementation: ScriptedMySQLGreetingFramer.self)
    static let boxKey = "PuggleDBTests.mysqlBox"

    private var box: ScriptedMySQLFramerBox?
    private var record: ScriptedMySQLGreetingRecord?
    private var greeted = false
    private var settled = false

    required init(framer: NWProtocolFramer.Instance) {}

    static func key(_ endpoint: NWEndpoint?) -> String {
        endpoint.map { "\($0)" } ?? "?"
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        box = framer.options[Self.boxKey] as? ScriptedMySQLFramerBox
        guard let server = box?.server else { return .ready }
        let delay = server.acceptedConnections > server.settings.greetingDelayStartsAfter ? server.settings.greetingDelay : .zero
        if delay > .zero {
            framer.scheduleWakeup(wakeupTime: .milliseconds(UInt64(delay.inSeconds * 1000)))
        } else {
            greet(framer)
        }
        return .willMarkReady
    }

    private func greet(_ framer: NWProtocolFramer.Instance) {
        guard !greeted, let server = box?.server else { return }
        greeted = true
        if let error = server.settings.greetingError {
            framer.writeOutput(data: Data(MySQLPackets.frame(error.packet, sequenceID: 0).bytes))
            return
        }
        let record = server.makeGreeting(for: Self.key(framer.remote))
        self.record = record
        framer.writeOutput(data: Data(MySQLPackets.frame(record.greeting.packet, sequenceID: server.settings.greetingSequence).bytes))
    }

    func wakeup(framer: NWProtocolFramer.Instance) {
        greet(framer)
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !settled else { return 0 }
        guard greeted, record != nil else {
            // Nothing is read before the greeting (or after a refusal).
            return 0
        }
        var header: [UInt8] = []
        _ = framer.parseInput(minimumIncompleteLength: 4, maximumLength: 4) { buffer, _ in
            if let buffer, buffer.count >= 4 { header = Array(buffer.prefix(4)) }
            return 0
        }
        guard header.count == 4 else { return 4 }
        let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16
        if length == 32, let tls = box?.tlsOptions {
            var consumed = false
            _ = framer.parseInput(minimumIncompleteLength: 36, maximumLength: 36) { buffer, _ in
                guard let buffer, buffer.count >= 36 else { return 0 }
                consumed = true
                return 36
            }
            guard consumed else { return 36 }
            box?.server?.record(.sslRequest)
            record?.usedTLS = true
            try? framer.prependApplicationProtocol(options: tls)
        }
        settled = true
        // Hands on whatever the framer holds: the handshake response, or after an SSLRequest the ClientHello, which a
        // MySQL client sends at once (no reply comes between them) and which goes up into the TLS just added.
        do {
            var pending = Data()
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1 << 20) { buffer, _ in
                guard let buffer else { return 0 }
                pending = Data(buffer)
                return buffer.count
            }
            if !pending.isEmpty {
                framer.deliverInput(data: pending, message: NWProtocolFramer.Message(instance: framer), isComplete: false)
            }
        }
        framer.passThroughInput()
        framer.passThroughOutput()
        framer.markReady()
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }

    func cleanup(framer: NWProtocolFramer.Instance) {}
}

// MARK: One connection

/// One client connection to the scripted server.
final class ScriptedMySQLSession: @unchecked Sendable {
    private weak var server: ScriptedMySQLServer?
    private let connection: NWConnection
    private let lock = NSLock()
    private var assembler = MySQLPacketAssembler()
    private var interruption: CheckedContinuation<Bool, Never>?
    private var interrupted = false
    private var id: UInt32 = 0
    private var capabilities: MySQLCapabilities = []
    private var database = ""
    private var inTransaction = false
    /// The account signed in as, and whether its password has expired, so nothing but changing it is taken.
    private var account: ScriptedMySQLServer.Account?
    private var mustChangePassword = false
    private var statements: [UInt32: (sql: String, parameters: Int)] = [:]
    private var nextStatement: UInt32 = 1
    private var closed = false

    init(server: ScriptedMySQLServer, connection: NWConnection) {
        self.server = server
        self.connection = connection
    }

    func start() {
        let queue = DispatchQueue(label: "ScriptedMySQLSession")
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Task { await self?.run() }
            case .failed, .cancelled:
                self?.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func close() {
        lock.withLock { closed = true }
        connection.forceCancel()
        finish()
    }

    /// Sends an error and closes, as the server ending a connection does; without `closing`, only sends it.
    func end(with error: ScriptedMySQLError, closing: Bool) {
        let bytes = MySQLPackets.frame(error.packet, sequenceID: 0).bytes
        connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] _ in if closing { self?.close() } })
    }

    /// Interrupts a waiting statement (`KILL QUERY`).
    func interrupt() {
        let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            interrupted = true
            defer { interruption = nil }
            return interruption
        }
        waiting?.resume(returning: true)
    }

    private func finish() {
        let id = lock.withLock { self.id }
        if id != 0 { server?.ended(id) }
        server?.release(self)
        interrupt()
    }

    // MARK: Reading and writing

    private func next() async throws -> MySQLPacket {
        while true {
            if let packet = try lock.withLock({ try assembler.next() }) { return packet }
            let bytes: [UInt8] = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: [UInt8](data))
                    } else if let error {
                        continuation.resume(throwing: error)
                    } else if isComplete {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(returning: [])
                    }
                }
            }
            lock.withLock { assembler.append(bytes) }
        }
    }

    @discardableResult
    private func send(_ payload: [UInt8], sequence: UInt8) async throws -> UInt8 {
        let (bytes, next) = MySQLPackets.frame(payload, sequenceID: sequence)
        try await write(bytes)
        return next
    }

    /// How many bytes of a result's rows go out in one write, at least (a row's packet isn't split).
    static let rowWrite = 16 << 10

    /// Writes packets already framed, returning once the connection has taken them.
    private func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    // MARK: Signing in

    private func run() async {
        guard let server else { return }
        guard let record = server.greeting(for: ScriptedMySQLGreetingFramer.key(connection.endpoint)) else {
            close()
            return
        }
        let greeting = record.greeting
        let id = greeting.connectionID
        lock.withLock { self.id = id }
        guard server.register(self, id: id) else {
            close()
            return
        }
        do {
            let first = try await next()
            let response = try MySQLHandshakeResponse.parse(first.payload)
            capabilities = response.capabilities.intersection(greeting.capabilities)
            let usedTLS = record.usedTLS
            server.record(.signIn(user: response.user, database: response.database, plugin: response.plugin, attributes: response.attributes,
                                  usedTLS: usedTLS, connectionID: id))
            var sequence = first.sequenceID &+ 1
            guard try await signIn(response, greeting: greeting, usedTLS: usedTLS, sequence: &sequence) else {
                close()
                return
            }
            try await commands()
        } catch {
            close()
        }
    }

    /// Checks the sign-in; false when it was refused (the error is sent).
    private func signIn(_ response: MySQLHandshakeResponse.Parsed, greeting: MySQLGreeting, usedTLS: Bool, sequence: inout UInt8) async throws -> Bool {
        guard let server else { return false }
        let settings = server.settings
        func refuse(_ code: Int, _ state: String, _ message: String) async throws -> Bool {
            server.record(.refused(code: code))
            try await send(ScriptedMySQLError(code: code, sqlState: state, message: message).packet, sequence: sequence)
            return false
        }
        if settings.requiresTLS, !usedTLS {
            return try await refuse(3159, "HY000", "Connections using insecure transport are prohibited while --require_secure_transport=ON.")
        }
        guard let account = settings.accounts.first(where: { $0.user == response.user }).map(server.current) else {
            return try await refuse(1045, "28000", "Access denied for user '\(response.user)'@'localhost' (using password: YES)")
        }
        if account.signsInThroughSocket {
            return try await refuse(1698, "28000", "Access denied for user '\(account.user)'@'localhost'")
        }
        var scramble = greeting.scramble
        var answer = response.authResponse
        if response.plugin != account.plugin.rawValue {
            scramble = account.plugin == .clearPassword ? [] : ScriptedMySQLServer.scramble()
            server.record(.authSwitch(plugin: account.plugin.rawValue))
            var payload: [UInt8] = [0xFE] + Array(account.plugin.rawValue.utf8) + [0]
            payload += scramble + (scramble.isEmpty ? [] : [0])
            sequence = try await send(payload, sequence: sequence)
            let reply = try await next()
            sequence = reply.sequenceID &+ 1
            answer = reply.payload
        }
        var passed = false
        switch account.plugin {
        case .nativePassword:
            passed = answer == MySQLAuthPlugin.nativeScramble(password: account.password, scramble: scramble)
        case .clearPassword:
            if let verify = account.verify {
                passed = answer.last == 0 && verify(String(decoding: answer.dropLast(), as: UTF8.self))
            } else {
                passed = answer == MySQLAuthPlugin.clearText(account.password)
            }
        case .cachingSHA2Password:
            let expected = MySQLAuthPlugin.cachingSHA2Scramble(password: account.password, scramble: scramble)
            if answer == expected, server.isCached(account.user) || account.password.isEmpty {
                sequence = try await send([0x01, MySQLAuthPlugin.fastAuthSuccess], sequence: sequence)
                passed = true
            } else {
                server.record(.fullAuthentication)
                sequence = try await send([0x01, MySQLAuthPlugin.performFullAuthentication], sequence: sequence)
                passed = try await fullAuthentication(account, scramble: scramble, usedTLS: usedTLS, sequence: &sequence, requested: false)
            }
        case .sha256Password:
            if usedTLS {
                passed = answer == MySQLAuthPlugin.clearText(account.password)
            } else {
                passed = try await fullAuthentication(account, scramble: scramble, usedTLS: false, sequence: &sequence,
                                                      requested: answer == [MySQLAuthPlugin.sha256RequestPublicKey])
            }
        }
        guard passed else {
            return try await refuse(1045, "28000", "Access denied for user '\(account.user)'@'localhost' (using password: YES)")
        }
        if let refusal = settings.signInRefusal() {
            return try await refuse(refusal.code, refusal.sqlState, refusal.message)
        }
        if account.plugin == .cachingSHA2Password { server.cache(account.user) }
        self.account = account
        if account.isExpired {
            guard response.capabilities.contains(.canHandleExpiredPasswords) || !settings.disconnectsOnExpiredPassword else {
                return try await refuse(1862, "HY000", "Your password has expired. To log in you must change it using a client that supports expired passwords.")
            }
            mustChangePassword = true
        }
        if let name = response.database, !name.isEmpty {
            guard knows(name) else { return try await refuse(1049, "42000", "Unknown database '\(name)'") }
            database = name
        }
        server.record(.signedIn(user: account.user))
        try await send(ok(), sequence: sequence &+ settings.signInOKShift)
        return true
    }

    /// caching_sha2_password’s full authentication and sha256_password’s exchange: the password in clear over TLS, or
    /// the RSA key sent (on request) and the encrypted password read back.
    private func fullAuthentication(_ account: ScriptedMySQLServer.Account, scramble: [UInt8], usedTLS: Bool, sequence: inout UInt8, requested: Bool) async throws
        -> Bool {
        var asked = requested
        if !asked {
            let packet = try await next()
            sequence = packet.sequenceID &+ 1
            if usedTLS { return packet.payload == MySQLAuthPlugin.clearText(account.password) }
            asked = packet.payload == [MySQLAuthPlugin.requestPublicKey] || packet.payload == [MySQLAuthPlugin.sha256RequestPublicKey]
            guard asked else { return false }
        }
        server?.record(.publicKeyRequest)
        sequence = try await send([0x01] + ScriptedMySQLServer.publicKeyPEM, sequence: sequence)
        let encrypted = try await next()
        sequence = encrypted.sequenceID &+ 1
        guard let plain = SecKeyCreateDecryptedData(ScriptedMySQLServer.rsaKey, .rsaEncryptionOAEPSHA1, Data(encrypted.payload) as CFData, nil) as Data? else {
            return false
        }
        var bytes = [UInt8](plain)
        let nonce = Array(scramble.prefix(20))
        if !nonce.isEmpty { for index in bytes.indices { bytes[index] ^= nonce[index % nonce.count] } }
        return bytes == MySQLAuthPlugin.clearText(account.password)
    }

    private func knows(_ name: String) -> Bool {
        ["information_schema", "mysql", "performance_schema", "sys"].contains(name.lowercased()) || (server?.settings.databases.contains(name) ?? false)
    }

    // MARK: Commands

    private func commands() async throws {
        while true {
            let packet = try await next()
            guard let command = packet.payload.first, let server else { return }
            var sequence = packet.sequenceID &+ 1
            let argument = Array(packet.payload.dropFirst())
            if mustChangePassword, ![.query, .ping, .quit, .statementClose].map(\MySQLCommand.rawValue).contains(command) {
                server.record(.command(command))
                try await send(Self.mustChangePasswordError.packet, sequence: sequence)
                continue
            }
            switch command {
            case MySQLCommand.quit.rawValue:
                server.record(.command(command))
                close()
                return
            case MySQLCommand.ping.rawValue, MySQLCommand.resetConnection.rawValue:
                server.record(.command(command))
                if command == MySQLCommand.resetConnection.rawValue {
                    inTransaction = false
                    statements = [:]
                }
                try await send(ok(), sequence: sequence)
            case MySQLCommand.initDB.rawValue:
                server.record(.command(command))
                let name = String(decoding: argument, as: UTF8.self)
                if knows(name) {
                    database = name
                    try await send(ok(schemaChange: name), sequence: sequence)
                } else {
                    try await send(ScriptedMySQLError(code: 1049, sqlState: "42000", message: "Unknown database '\(name)'").packet, sequence: sequence)
                }
            case MySQLCommand.query.rawValue:
                let sql = String(decoding: argument, as: UTF8.self)
                server.record(.query(sql))
                try await answer(sql, parameters: [], types: [], prepared: false, sequence: &sequence)
            case MySQLCommand.statementPrepare.rawValue:
                let sql = String(decoding: argument, as: UTF8.self)
                server.record(.prepare(sql))
                let columns: [ScriptedMySQLColumn]
                let warnings: UInt16
                switch server.settings.prepare(sql) {
                case .columns(let list, let count): (columns, warnings) = (list, count)
                case .error(let error):
                    try await send(error.packet, sequence: sequence)
                    continue
                case .delay(let duration):
                    let error = await wait(duration) ? ScriptedMySQLError(code: 1317, sqlState: "70100", message: "Query execution was interrupted")
                        : ScriptedMySQLError(code: 1205, message: "Lock wait timeout exceeded; try restarting transaction")
                    try await send(error.packet, sequence: sequence)
                    continue
                }
                let count = Self.placeholders(in: sql)
                let statement = nextStatement
                nextStatement += 1
                statements[statement] = (sql, count)
                var writer = MySQLWriter()
                writer.write(0)
                writer.writeUInt32(statement)
                writer.writeUInt16(UInt16(columns.count))
                writer.writeUInt16(UInt16(count))
                writer.write(0)
                writer.writeUInt16(warnings)
                sequence = try await send(writer.bytes, sequence: sequence)
                for _ in 0..<count {
                    sequence = try await send(MySQLColumnDefinition(name: "?", type: .varString).packet, sequence: sequence)
                }
                if count > 0, !capabilities.contains(.deprecateEOF) { sequence = try await send(eof(), sequence: sequence) }
                for column in columns { sequence = try await send(column.definition.packet, sequence: sequence) }
                if !columns.isEmpty, !capabilities.contains(.deprecateEOF) { sequence = try await send(eof(), sequence: sequence) }
            case MySQLCommand.statementExecute.rawValue:
                var reader = MySQLReader(argument)
                let statement = try reader.readUInt32()
                guard let prepared = statements[statement] else {
                    try await send(ScriptedMySQLError(code: 1243, message: "Unknown prepared statement handler").packet, sequence: sequence)
                    continue
                }
                _ = try reader.readUInt8()
                _ = try reader.readUInt32()
                let (values, types) = try Self.parameters(&reader, count: prepared.parameters)
                server.record(.execute(prepared.sql))
                try await answer(prepared.sql, parameters: values, types: types, prepared: true, sequence: &sequence)
            case MySQLCommand.statementClose.rawValue:
                var reader = MySQLReader(argument)
                let statement = try reader.readUInt32()
                statements[statement] = nil
                server.record(.closeStatement(statement))
            case MySQLCommand.statementReset.rawValue:
                server.record(.command(command))
                try await send(ok(), sequence: sequence)
            default:
                server.record(.command(command))
                try await send(ScriptedMySQLError(code: 1047, sqlState: "08S01", message: "Unknown command").packet, sequence: sequence)
            }
        }
    }

    /// `?` placeholders outside quotes and comments.
    static func placeholders(in sql: String) -> Int {
        var count = 0
        var quote: Character?
        var previous: Character?
        for character in sql {
            if let open = quote {
                if character == open, previous != "\\" { quote = nil }
            } else if character == "'" || character == "\"" || character == "`" {
                quote = character
            } else if character == "?" {
                count += 1
            }
            previous = character
        }
        return count
    }

    /// A COM_STMT_EXECUTE’s values as text, and their wire types.
    static func parameters(_ reader: inout MySQLReader, count: Int) throws -> ([String?], [MySQLFieldType]) {
        guard count > 0 else { return ([], []) }
        let bitmap = try reader.readBytes((count + 7) / 8)
        let bound = try reader.readUInt8()
        var types: [(MySQLFieldType, Bool)] = []
        if bound == 1 {
            for _ in 0..<count {
                let type = MySQLFieldType(rawValue: try reader.readUInt8()) ?? .varString
                let flag = try reader.readUInt8()
                types.append((type, flag & 0x80 != 0))
            }
        }
        var values: [String?] = []
        for index in 0..<count {
            if bitmap[index / 8] & (1 << UInt8(index % 8)) != 0 {
                values.append(nil)
                continue
            }
            let (type, unsigned) = index < types.count ? types[index] : (.varString, false)
            switch type {
            case .tiny, .short, .long, .longLong:
                let size = type == .tiny ? 1 : type == .short ? 2 : type == .long ? 4 : 8
                let raw = try reader.readInteger(size)
                if unsigned {
                    values.append(String(raw))
                } else {
                    let shift = UInt64(64 - 8 * size)
                    values.append(String(Int64(bitPattern: raw << shift) >> Int64(shift)))
                }
            case .float:
                values.append(String(Float(bitPattern: UInt32(try reader.readInteger(4)))))
            case .double:
                values.append(String(Double(bitPattern: try reader.readInteger(8))))
            case .null:
                values.append(nil)
            case .date, .dateTime, .timestamp, .time:
                let bytes = try reader.readBytes(Int(try reader.readUInt8()))
                values.append(MySQLWireText.hex(bytes))
            case .blob, .tinyBlob, .mediumBlob, .longBlob:
                values.append(MySQLWireText.hex(try reader.readLengthEncodedBytes() ?? []))
            default:
                values.append(String(decoding: try reader.readLengthEncodedBytes() ?? [], as: UTF8.self))
            }
        }
        return (values, types.map(\.0))
    }

    // MARK: Answering

    private func answer(_ sql: String, parameters: [String?], types: [MySQLFieldType], prepared: Bool, sequence: inout UInt8) async throws {
        guard let server else { return }
        let settings = server.settings
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        var own = true
        let reply: ScriptedMySQLReply
        if let change = ScriptedMySQLServer.passwordChange(trimmed, backslashEscapes: !status.contains(.noBackslashEscapes)) {
            reply = changePassword(to: change.new, replacing: change.current)
        } else if mustChangePassword {
            reply = .error(Self.mustChangePasswordError)
        } else if trimmed == MySQLServerFacts.factsSQL {
            reply = .text(Self.factNames, [factsRow()])
        } else if trimmed == AuroraTopologyReader.instanceQuery, let version = settings.auroraVersion {
            reply = .text(["@@aurora_version", "@@aurora_server_id", "@@innodb_read_only"],
                          [[version, settings.auroraServerID, settings.innoDBReadOnly ? "1" : "0"]])
        } else if trimmed == AuroraTopologyReader.topologyQuery, settings.auroraVersion != nil {
            let now = Self.timestamp(Date())
            let rows = settings.replicas.isEmpty ? [[settings.auroraServerID, AuroraReplicaStatus.writerSessionID, "2.5", "0", now]] : settings.replicas
            reply = .text(["SERVER_ID", "SESSION_ID", "CPU", "REPLICA_LAG_IN_MILLISECONDS", "LAST_UPDATE_TIMESTAMP"], rows)
        } else if trimmed == MySQLClientSession.databasesSQL {
            let names = (["information_schema", "mysql", "performance_schema", "sys"] + settings.databases).sorted()
            reply = .rows(columns: [.varchar("SCHEMA_NAME"), .decimal("size_bytes", precision: 41, scale: 0)], rows: names.map { [$0, nil] })
        } else if trimmed == MySQLServerFacts.auroraSQL {
            reply = .text(["Variable_name", "Value"], settings.auroraVersion.map { [["aurora_version", $0]] } ?? [])
        } else if trimmed == MySQLConnectionFactory.auroraCheck {
            reply = settings.auroraCheckAnswer(.text(["Variable_name", "Value"], settings.auroraVersion == nil ? [] : [["aurora_server_id", settings.auroraServerID]]))
        } else if trimmed == MySQLSpatial.systemsSQL {
            reply = .text(["SRS_ID", "AXIS"], settings.spatialSystems)
        } else if upper == "SHOW WARNINGS" {
            reply = .rows(columns: [.varchar("Level"), .int("Code", unsigned: true), .varchar("Message")],
                          rows: settings.warnings.map { [$0.level, String($0.code), $0.message] })
        } else if upper.hasPrefix("KILL QUERY "), let target = UInt32(upper.dropFirst("KILL QUERY ".count)) {
            if let refusal = settings.killRefusal {
                reply = .error(refusal)
            } else {
                if settings.killDelay > .zero { try await Task.sleep(for: settings.killDelay) }
                server.kill(target)
                reply = .ok()
            }
        } else if upper.hasPrefix("CALL MYSQL.RDS_KILL_QUERY("), let target = UInt32(upper.dropFirst("CALL MYSQL.RDS_KILL_QUERY(".count).dropLast()) {
            if settings.auroraVersion == nil, settings.killRefusal != nil {
                reply = .error(1305, "PROCEDURE mysql.rds_kill_query does not exist", sqlState: "42000")
            } else {
                server.kill(target)
                reply = .ok()
            }
        } else if upper == "SELECT @@SERVER_UUID" {
            reply = .text(["@@server_uuid"], [[settings.serverUUID]])
        } else if upper == "SELECT @@SERVER_UUID, @@AURORA_SERVER_ID" {
            reply = settings.auroraVersion == nil ? .error(1193, "Unknown system variable 'aurora_server_id'")
                : .text(["@@server_uuid", "@@aurora_server_id"], [[settings.serverUUID, settings.auroraServerID]])
        } else if upper == "SELECT @@SERVER_UUID AS SERVER_UUID, CONNECTION_ID() AS CONNECTION_ID" {
            // Which server a connection reached, with the number it knows the connection by: the one its greeting gave,
            // unless the settings number it another way.
            reply = settings.identityAnswer(.text(["server_uuid", "connection_id"], [[settings.serverUUID, String(settings.connectionNumber(id))]]))
        } else if upper == "SELECT @@SERVER_UUID AS SERVER_UUID, @@AURORA_SERVER_ID AS AURORA_SERVER_ID, CONNECTION_ID() AS CONNECTION_ID" {
            reply = settings.identityAnswer(settings.auroraVersion == nil ? .error(1193, "Unknown system variable 'aurora_server_id'")
                : .text(["server_uuid", "aurora_server_id", "connection_id"],
                        [[settings.serverUUID, settings.auroraServerID, String(settings.connectionNumber(id))]]))
        } else if upper.hasPrefix("SET NAMES UTF8MB4 COLLATE UTF8MB4_0900_AI_CI") {
            // What each of a session’s connections starts with.
            reply = .ok()
        } else if upper.hasPrefix("USE ") {
            let name = trimmed.dropFirst(4).trimmingCharacters(in: CharacterSet(charactersIn: "` ;"))
            if knows(name) {
                database = name
                server.record(ScriptedMySQLRequest(sql: sql, parameters: parameters, parameterTypes: types, isPrepared: prepared, connectionID: id,
                                                   database: database, isClientsOwn: true))
                try await send(ok(schemaChange: name), sequence: sequence)
                return
            }
            reply = .error(1049, "Unknown database '\(name)'", sqlState: "42000")
        } else if upper == "BEGIN" || upper == "START TRANSACTION" || upper == "START TRANSACTION READ ONLY" {
            if let refusal = settings.transactionRefusal {
                reply = .error(refusal)
            } else {
                inTransaction = true
                reply = .ok()
            }
        } else if upper == "COMMIT" || upper == "ROLLBACK" {
            inTransaction = false
            reply = .ok()
        } else {
            own = false
            reply = await settings.respond(ScriptedMySQLRequest(sql: sql, parameters: parameters, parameterTypes: types, isPrepared: prepared,
                                                                connectionID: id, database: database, isClientsOwn: false))
        }
        if own {
            server.record(ScriptedMySQLRequest(sql: sql, parameters: parameters, parameterTypes: types, isPrepared: prepared, connectionID: id,
                                               database: database, isClientsOwn: true))
        } else {
            server.record(ScriptedMySQLRequest(sql: sql, parameters: parameters, parameterTypes: types, isPrepared: prepared, connectionID: id,
                                               database: database, isClientsOwn: false))
        }
        try await send(reply, binary: prepared, more: false, sequence: &sequence)
    }

    /// ER_MUST_CHANGE_PASSWORD, which an account whose password has expired gets for anything else.
    static let mustChangePasswordError = ScriptedMySQLError(code: 1820, message: "You must reset your password using ALTER USER statement before executing this statement.")

    /// Answers `ALTER USER USER() IDENTIFIED BY …`, taking the new password unless the settings refuse it.
    private func changePassword(to new: String, replacing current: String?) -> ScriptedMySQLReply {
        guard let server, let account else { return .dropConnection }
        if account.requiresCurrentPassword || current != nil {
            guard let current else { return .error(3892, "Current password needs to be specified in the REPLACE clause in order to change it.") }
            guard current == account.password else {
                return .error(3891, "Incorrect current password. Specify the correct password which has to be replaced.")
            }
        }
        if let refusal = server.settings.refuseNewPassword(new) { return .error(refusal) }
        let drops = server.isFirstPasswordChange() ? server.settings.dropsFirstPasswordChange : nil
        if drops == false { return .dropConnection }
        server.changePassword(of: account.user, to: new)
        self.account = server.current(account)
        mustChangePassword = false
        if drops == true { return .dropConnection }
        return server.settings.passwordChangeDelay > .zero ? .delay(server.settings.passwordChangeDelay, then: .ok()) : .ok()
    }

    /// A `datetime(6)` in UTC, as `replica_host_status` writes `LAST_UPDATE_TIMESTAMP`.
    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSS"
        return formatter.string(from: date)
    }

    /// The client’s facts query’s one row, from the settings.
    private func factsRow() -> [String?] {
        guard let settings = server?.settings else { return [] }
        let defaults: [String: String] = [
            "version": settings.version, "version_comment": "Source distribution", "hostname": "scripted", "sql_mode": "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES",
            "lower_case_table_names": "0", "time_zone": "SYSTEM", "system_time_zone": "UTC", "current_user": "admin@%",
            "character_set_connection": "utf8mb4", "collation_connection": "utf8mb4_0900_ai_ci", "read_only": settings.readOnly ? "1" : "0",
            "super_read_only": "0", "innodb_read_only": settings.innoDBReadOnly ? "1" : "0", "require_secure_transport": settings.requiresTLS ? "1" : "0",
            "local_infile": settings.localInfile ? "1" : "0", "performance_schema": "1", "basedir": "/usr/", "datadir": "/var/lib/mysql/",
        ]
        return Self.factNames.map { settings.variables[$0] ?? defaults[$0] }
    }

    /// The facts query’s columns, in order.
    static let factNames = ["version", "version_comment", "hostname", "sql_mode", "lower_case_table_names", "time_zone", "system_time_zone",
                            "current_user", "character_set_connection", "collation_connection", "read_only", "super_read_only", "innodb_read_only",
                            "require_secure_transport", "local_infile", "performance_schema", "basedir", "datadir"]

    private func send(_ reply: ScriptedMySQLReply, binary: Bool, more: Bool, sequence: inout UInt8) async throws {
        switch reply {
        case .ok(let affected, let insertID, let warnings, let info):
            sequence = try await send(ok(affectedRows: affected, lastInsertID: insertID, warnings: warnings, info: info, more: more), sequence: sequence)
        case .error(let error):
            if server?.settings.rollsBackOn.contains(error.code) == true { inTransaction = false }
            sequence = try await send(error.packet, sequence: sequence)
        case .rows(let columns, let rows, let warnings):
            var count = MySQLWriter()
            count.writeLengthEncodedInteger(UInt64(columns.count))
            sequence = try await send(count.bytes, sequence: sequence)
            for column in columns { sequence = try await send(column.definition.packet, sequence: sequence) }
            if !capabilities.contains(.deprecateEOF) { sequence = try await send(eof(), sequence: sequence) }
            // The rows go out as a server writes them, many to a write, rather than each waiting for the last to be taken:
            // on a busy Mac those waits alone made a few thousand rows take longer than a client gives a stopped
            // statement to end.
            var pending: [UInt8] = []
            for row in rows {
                let payload = binary ? Self.binaryRow(row, columns: columns) : Self.textRow(row, columns: columns)
                let (bytes, next) = MySQLPackets.frame(payload, sequenceID: sequence)
                pending += bytes
                sequence = next
                if pending.count >= Self.rowWrite {
                    try await write(pending)
                    pending.removeAll(keepingCapacity: true)
                }
            }
            if !pending.isEmpty { try await write(pending) }
            if capabilities.contains(.deprecateEOF) {
                var end = ok(warnings: warnings, more: more)
                end[0] = 0xFE
                sequence = try await send(end, sequence: sequence)
            } else {
                sequence = try await send(eof(warnings: warnings, more: more), sequence: sequence)
            }
        case .results(let parts):
            for (index, part) in parts.enumerated() {
                try await send(part, binary: binary, more: index < parts.count - 1, sequence: &sequence)
            }
        case .localFile(let name):
            sequence = try await send([0xFB] + Array(name.utf8), sequence: sequence)
            var received: [UInt8] = []
            while true {
                let packet = try await next()
                sequence = packet.sequenceID &+ 1
                if packet.payload.isEmpty { break }
                received += packet.payload
            }
            server?.record(.localFile(name: name, bytes: received))
            let lines = received.split(separator: UInt8(ascii: "\n")).count
            sequence = try await send(ok(affectedRows: UInt64(lines), info: "Records: \(lines)  Deleted: 0  Skipped: 0  Warnings: 0"), sequence: sequence)
        case .delay(let duration, let then):
            let killed = await wait(duration)
            if killed {
                sequence = try await send(ScriptedMySQLError(code: 1317, sqlState: "70100", message: "Query execution was interrupted").packet, sequence: sequence)
            } else {
                try await send(then, binary: binary, more: more, sequence: &sequence)
            }
        case .dropConnection:
            close()
        case .misnumbered(let inner, let shift):
            sequence = sequence &+ shift
            try await send(inner, binary: binary, more: more, sequence: &sequence)
        }
    }

    /// Waits up to `duration`; true when `KILL QUERY` interrupted it.
    private func wait(_ duration: Duration) async -> Bool {
        lock.withLock { interrupted = false }
        let timer = Task {
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                defer { interruption = nil }
                return interruption
            }
            waiting?.resume(returning: false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            let already = lock.withLock { () -> Bool in
                if interrupted || closed { return true }
                interruption = continuation
                return false
            }
            if already { continuation.resume(returning: true) }
        }
    }

    private var status: MySQLServerStatus {
        var status: MySQLServerStatus = [.autocommit]
        if inTransaction { status.insert(.inTransaction) }
        if server?.settings.variables["sql_mode"]?.contains("NO_BACKSLASH_ESCAPES") == true { status.insert(.noBackslashEscapes) }
        return status
    }

    private func ok(affectedRows: UInt64 = 0, lastInsertID: UInt64 = 0, warnings: UInt16 = 0, info: String = "", more: Bool = false,
                    schemaChange: String? = nil) -> [UInt8] {
        var status = status
        if more { status.insert(.moreResultsExist) }
        var writer = MySQLWriter()
        writer.write(0)
        writer.writeLengthEncodedInteger(affectedRows)
        writer.writeLengthEncodedInteger(lastInsertID)
        if schemaChange != nil, capabilities.contains(.sessionTrack) { status.insert(.sessionStateChanged) }
        writer.writeUInt16(status.rawValue)
        writer.writeUInt16(warnings)
        if capabilities.contains(.sessionTrack) {
            if !info.isEmpty || status.contains(.sessionStateChanged) { writer.writeLengthEncodedString(info) }
            if let schemaChange, status.contains(.sessionStateChanged) {
                var entry = MySQLWriter()
                entry.writeLengthEncodedString(schemaChange)
                var block = MySQLWriter()
                block.write(1)
                block.writeLengthEncodedBytes(entry.bytes)
                writer.writeLengthEncodedBytes(block.bytes)
            }
        } else {
            writer.write(Array(info.utf8))
        }
        return writer.bytes
    }

    private func eof(warnings: UInt16 = 0, more: Bool = false) -> [UInt8] {
        var status = status
        if more { status.insert(.moreResultsExist) }
        var writer = MySQLWriter()
        writer.write(0xFE)
        writer.writeUInt16(warnings)
        writer.writeUInt16(status.rawValue)
        return writer.bytes
    }

    // MARK: Rows

    private static func valueBytes(_ text: String, column: ScriptedMySQLColumn) -> [UInt8] {
        if column.definition.isBinary, column.definition.type != .json, let bytes = hexBytes(text),
           [.varString, .string, .blob, .tinyBlob, .mediumBlob, .longBlob, .geometry, .bit, .varchar].contains(column.definition.type) {
            return bytes
        }
        return Array(text.utf8)
    }

    /// The bytes `0x…` text holds; nil for text that isn’t hex.
    static func hexBytes(_ text: String) -> [UInt8]? {
        guard text.hasPrefix("0x") || text.hasPrefix("0X") else { return nil }
        let digits = Array(text.utf8.dropFirst(2))
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

    static func textRow(_ row: [String?], columns: [ScriptedMySQLColumn]) -> [UInt8] {
        var writer = MySQLWriter()
        for (index, value) in row.enumerated() {
            guard let value else {
                writer.write(0xFB)
                continue
            }
            writer.writeLengthEncodedBytes(index < columns.count ? valueBytes(value, column: columns[index]) : Array(value.utf8))
        }
        return writer.bytes
    }

    static func binaryRow(_ row: [String?], columns: [ScriptedMySQLColumn]) -> [UInt8] {
        var writer = MySQLWriter()
        writer.write(0)
        var bitmap = [UInt8](repeating: 0, count: (columns.count + 9) / 8)
        for (index, value) in row.enumerated() where value == nil {
            bitmap[(index + 2) / 8] |= 1 << UInt8((index + 2) % 8)
        }
        writer.write(bitmap)
        for (index, value) in row.enumerated() {
            guard let value, index < columns.count else { continue }
            let column = columns[index]
            switch column.definition.type {
            case .tiny: writer.writeInteger(UInt64(bitPattern: Int64(value) ?? 0), 1)
            case .short, .year: writer.writeInteger(UInt64(bitPattern: Int64(value) ?? 0), 2)
            case .long, .int24: writer.writeInteger(UInt64(bitPattern: Int64(value) ?? 0), 4)
            case .longLong:
                writer.writeInteger(column.definition.isUnsigned ? (UInt64(value) ?? 0) : UInt64(bitPattern: Int64(value) ?? 0), 8)
            case .float: writer.writeUInt32((Float(value) ?? 0).bitPattern)
            case .double: writer.writeUInt64((Double(value) ?? 0).bitPattern)
            case .date, .dateTime, .timestamp: writer.write(temporal(value))
            case .time: writer.write(time(value))
            default: writer.writeLengthEncodedBytes(valueBytes(value, column: column))
            }
        }
        return writer.bytes
    }

    /// "2026-12-01", "2026-12-01 10:20:30.123456" in the binary protocol’s layout, with its length byte.
    private static func temporal(_ text: String) -> [UInt8] {
        let parts = text.split(whereSeparator: { "-: .".contains($0) }).map { Int($0) ?? 0 }
        guard parts.count >= 3 else { return [0] }
        var bytes: [UInt8] = [UInt8(parts[0] & 0xFF), UInt8(parts[0] >> 8), UInt8(parts[1]), UInt8(parts[2])]
        if parts.count >= 6 { bytes += [UInt8(parts[3]), UInt8(parts[4]), UInt8(parts[5])] }
        if parts.count >= 7, let fraction = text.split(separator: ".").last {
            let micro = Int(fraction.padding(toLength: 6, withPad: "0", startingAt: 0)) ?? 0
            bytes += [UInt8(micro & 0xFF), UInt8((micro >> 8) & 0xFF), UInt8((micro >> 16) & 0xFF), UInt8((micro >> 24) & 0xFF)]
        }
        return [UInt8(bytes.count)] + bytes
    }

    /// "-12:34:56.000001" in the binary protocol’s layout, with its length byte.
    private static func time(_ text: String) -> [UInt8] {
        let negative = text.hasPrefix("-")
        let body = negative ? String(text.dropFirst()) : text
        let parts = body.split(whereSeparator: { ":.".contains($0) }).map { Int($0) ?? 0 }
        guard parts.count >= 3 else { return [0] }
        let days = parts[0] / 24
        var bytes: [UInt8] = [negative ? 1 : 0, UInt8(days & 0xFF), UInt8((days >> 8) & 0xFF), UInt8((days >> 16) & 0xFF), UInt8((days >> 24) & 0xFF),
                              UInt8(parts[0] % 24), UInt8(parts[1]), UInt8(parts[2])]
        if parts.count >= 4, let fraction = body.split(separator: ".").last {
            let micro = Int(fraction.padding(toLength: 6, withPad: "0", startingAt: 0)) ?? 0
            bytes += [UInt8(micro & 0xFF), UInt8((micro >> 8) & 0xFF), UInt8((micro >> 16) & 0xFF), UInt8((micro >> 24) & 0xFF)]
        }
        return [UInt8(bytes.count)] + bytes
    }
}

import CryptoKit
import Foundation
import Network
import Security
import os
@testable import PuggleDBKit

/// A local Redshift stand-in for the client's tests, in the test's process on a port of 127.0.0.1: the SSLRequest (and
/// TLS with a fixture's certificate), the startup message with Redshift's parameters, Redshift's sign-ins (MD5, the
/// SHA-256 digest exchange, the password itself, an identity provider's token), both query protocols, notices and
/// cancel requests. Each test scripts its own statements' replies; `version()`, the session's settings and the database
/// list are answered here. Everything the client sends is recorded.
final class RedshiftScriptedServer: Sendable {
    enum Auth: Sendable {
        case trust
        case cleartext(password: String)
        case md5(password: String)
        /// The SHA-256 digest exchange for a password kept as `sha256|…`, with the salt it's kept with; `algorithm` is
        /// what the request names (0 is SHA-256).
        case sha256(password: String, salt: [UInt8] = RedshiftScriptedServer.salt, algorithm: Int32 = 0)
        /// An identity provider's token (request 14), checked against this one.
        case token(String)
    }

    struct Settings: Sendable {
        var auth = Auth.trust
        /// Answers SSLRequest with `S` and does TLS with the fixture's certificate; otherwise `N`.
        var offersTLS = false
        /// The identity TLS presents: the fixture's name and folder (RedisTLS's is for localhost, signed by its `ca.pem`).
        var tlsIdentity = (name: "server", folder: "Fixtures/RedisTLS")
        /// Refuses a startup without TLS, as a cluster with `require_ssl` does.
        var requiresTLS = false
        /// Asked of each startup: a notice refuses that connection.
        var startupRefusal: @Sendable (_ startup: [String: String]) -> PGNotice? = { _ in nil }
        /// How long signing in takes, as a Serverless workgroup that's starting does.
        var signInDelay = Duration.zero
        /// Redshift's release, in `version()`.
        var version = "1.0.77467"
        var isCaseSensitiveIdentifier = false
        /// Refuses `SHOW enable_case_sensitive_identifier`, as a server that doesn't know it would.
        var refusesCaseSetting = false
        /// The user `current_user` names; empty for the startup's.
        var currentUser = ""
        /// Extra ParameterStatus messages, and replacements for the usual ones.
        var parameters: [String: String] = [:]
        /// What SHOW DATABASES lists: name, owner ID, type.
        var databases: [(name: String, owner: String, type: String)] = [("dev", "100", "local"), ("padb_harvest", "1", "local"),
                                                                        ("sales_share", "100", "shared")]
        /// Refuses SHOW DATABASES, so the client reads `pg_database`.
        var refusesShowDatabases = false
        /// Answers every other statement; by default with a tag that's the statement's first word ("SET", "BEGIN").
        var respond: @Sendable (_ sql: String, _ parameters: [String?]) async -> Reply = { sql, _ in
            .command(sql.split(separator: " ").first.map { $0.uppercased() } ?? "SELECT")
        }
    }

    /// What a statement returns.
    indirect enum Reply: Sendable {
        case rows(columns: [Column], rows: [PGRow], tag: String? = nil)
        case command(String)
        case error(PGNotice)
        case notices([PGNotice], then: Reply)
        /// Waits before answering; a cancel request interrupts it.
        case delay(Duration, then: Reply)

        static func text(_ names: [String], _ rows: [PGRow]) -> Reply {
            .rows(columns: names.map { Column(name: $0, type: PGTypeOID.varchar) }, rows: rows)
        }
    }

    struct Column: Sendable {
        var name: String
        var type: UInt32
        var modifier: Int32 = -1
    }

    /// One thing the server received.
    enum Event: Hashable, Sendable {
        case sslRequest
        case startup([String: String])
        case password(String)
        case digest(digest: [UInt8], clientNonce: [UInt8])
        case token(String)
        case query(String)
        case parse(String)
        case bind([String?])
        case cancel(processID: Int32)
        case terminate
    }

    /// The salt a `sha256|…` password is kept with, as raw bytes.
    static let salt: [UInt8] = Array(0..<32)
    /// The server's nonce in each digest request.
    static let serverNonce: [UInt8] = Array("server-nonce-0001".utf8)
    static let secretKey: [UInt8] = [0xCA, 0xFE, 0xBA, 0xBE]

    let port: UInt16
    let settings: Settings
    private let listener: NWListener
    private let queue = DispatchQueue(label: "RedshiftScriptedServer")
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var events: [Event] = []
        var sessions: [Int32: RedshiftScriptedWireSession] = [:]
        var nextProcessID: Int32 = 1_073_000
        var isStopped = false
    }

    private init(listener: NWListener, port: UInt16, settings: Settings) {
        self.listener = listener
        self.port = port
        self.settings = settings
    }

    /// A server listening on a free port of 127.0.0.1.
    static func start(_ configure: (inout Settings) -> Void = { _ in }) async throws -> RedshiftScriptedServer {
        var settings = Settings()
        configure(&settings)
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        if settings.offersTLS {
            let identity = try ClientIdentity(pkcs12: try PGTestTLS.data(settings.tlsIdentity.name + ".p12", subdirectory: settings.tlsIdentity.folder),
                                              password: PGTestTLS.password).identity
            let tls = NWProtocolTLS.Options()
            let security = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
            if let secIdentity = sec_identity_create(identity) { sec_protocol_options_set_local_identity(security, secIdentity) }
            let framer = NWProtocolFramer.Options(definition: ScriptedSSLFramer.definition)
            framer[ScriptedSSLFramer.tlsKey] = ScriptedTLSOptionsBox(options: tls)
            parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        }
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
            listener.start(queue: DispatchQueue(label: "RedshiftScriptedServer.listener"))
        }
        let server = RedshiftScriptedServer(listener: listener, port: port, settings: settings)
        listener.newConnectionHandler = { [weak server] connection in
            guard let server else { return connection.cancel() }
            server.accept(connection)
        }
        return server
    }

    /// A profile for this server, signing in as `user` with a password, TLS off unless `sslMode` says.
    func profile(user: String = "puggle", sslMode: PostgresSSLMode = .disable, _ configure: (inout RedshiftProfile) -> Void = { _ in })
        -> RedshiftProfile {
        var profile = RedshiftProfile(name: "Scripted", host: "127.0.0.1", port: Int(port), user: user, sslMode: sslMode)
        // Long enough for a busy Mac; tests of timing out set their own.
        profile.loginTimeoutSeconds = 30
        configure(&profile)
        return profile
    }

    func stop() {
        let sessions = state.withLock { state -> [RedshiftScriptedWireSession] in
            state.isStopped = true
            return Array(state.sessions.values)
        }
        listener.cancel()
        for session in sessions { session.close() }
    }

    var events: [Event] { state.withLock { $0.events } }
    /// The SQL the server received, in order.
    var queries: [String] {
        events.compactMap { event in
            switch event {
            case .query(let sql), .parse(let sql): sql
            default: nil
            }
        }
    }
    /// Startup messages received (each a connection that got that far).
    var startups: [[String: String]] {
        events.compactMap { if case .startup(let parameters) = $0 { parameters } else { nil } }
    }
    /// Connections open now, signed in or not.
    var openSessions: Int { state.withLock { $0.sessions.count } }

    func record(_ event: Event) {
        state.withLock { $0.events.append(event) }
    }

    /// Ends a connection as Redshift does when an administrator ends its session: a FATAL error, then the end. With a
    /// code and message, as Redshift ends a session for another reason (57P05 for one idle too long).
    func terminate(processID: Int32, code: String = "57P01", message: String = "terminating connection due to administrator command") {
        state.withLock { $0.sessions[processID] }?.terminate(code: code, message: message)
    }

    /// Ends a connection with a FATAL error in place of answering the next message the client sends, then the end: how
    /// a client sees a session Redshift ended while the client was already sending, the FATAL still on its way.
    func endOnNextMessage(processID: Int32, code: String, message: String) {
        state.withLock { $0.sessions[processID] }?.endOnNextMessage(code: code, message: message)
    }

    /// Stops answering a connection while leaving it open, as a connection looks to its client once the network under it
    /// went away (a Mac that slept, a network that changed): what it's sent is still read, and nothing comes back, not
    /// even an end.
    func silence(processID: Int32) {
        state.withLock { $0.sessions[processID] }?.silence()
    }

    private func accept(_ connection: NWConnection) {
        let processID = state.withLock { state -> Int32 in
            state.nextProcessID += 1
            return state.nextProcessID
        }
        let session = RedshiftScriptedWireSession(server: self, connection: connection, processID: processID, queue: queue)
        let stopped = state.withLock { state -> Bool in
            guard !state.isStopped else { return true }
            state.sessions[processID] = session
            return false
        }
        guard !stopped else { return connection.cancel() }
        session.start()
    }

    func ended(_ processID: Int32) {
        state.withLock { _ = $0.sessions.removeValue(forKey: processID) }
    }

    func cancel(processID: Int32, secretKey: [UInt8]) {
        record(.cancel(processID: processID))
        guard secretKey == Self.secretKey, let session = state.withLock({ $0.sessions[processID] }) else { return }
        session.interrupt()
    }
}

/// One client connection to the scripted server.
final class RedshiftScriptedWireSession: @unchecked Sendable {
    private weak var server: RedshiftScriptedServer?
    private let connection: NWConnection
    private let processID: Int32
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var buffer: [UInt8] = []
    private var interruption: CheckedContinuation<Void, Never>?
    private var interrupted = false
    private var transaction = PGTransactionStatus.idle
    private var user = ""
    private var skippingToSync = false
    private var pending: (sql: String, parameters: [String?])?
    /// `silence()` was called: nothing more is sent.
    private var isSilent = false
    /// The FATAL error that ends the session in place of answering the client's next message (`endOnNextMessage`).
    private var pendingEnd: (code: String, message: String)?

    init(server: RedshiftScriptedServer, connection: NWConnection, processID: Int32, queue: DispatchQueue) {
        self.server = server
        self.connection = connection
        self.processID = processID
        self.queue = queue
    }

    func start() {
        connection.start(queue: queue)
        Task { await self.run() }
    }

    func close() {
        connection.forceCancel()
        interrupt()
    }

    func silence() {
        lock.withLock { isSilent = true }
    }

    func endOnNextMessage(code: String, message: String) {
        lock.withLock { pendingEnd = (code, message) }
    }

    func terminate(code: String, message: String) {
        error(PGNotice(severity: "FATAL", code: code, message: message), severity: "FATAL")
        let connection = connection
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: I/O

    private func fill() async throws {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: error)
                } else if isComplete {
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
        lock.withLock { buffer += data }
    }

    private func read(_ count: Int) async throws -> [UInt8] {
        while lock.withLock({ buffer.count }) < count { try await fill() }
        return lock.withLock {
            defer { buffer.removeFirst(count) }
            return Array(buffer[0..<count])
        }
    }

    private func int32(_ bytes: ArraySlice<UInt8>) -> Int32 {
        let start = bytes.startIndex
        return Int32(bitPattern: UInt32(bytes[start]) << 24 | UInt32(bytes[start + 1]) << 16 | UInt32(bytes[start + 2]) << 8 | UInt32(bytes[start + 3]))
    }

    private func readMessage() async throws -> (type: UInt8, body: [UInt8]) {
        let header = try await read(5)
        let length = Int(int32(header[1...]))
        return (header[0], try await read(length - 4))
    }

    private func send(_ bytes: [UInt8]) {
        guard !lock.withLock({ isSilent }) else { return }
        connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    private func message(_ type: Character, _ build: (inout PGMessageWriter) -> Void = { _ in }) {
        var writer = PGMessageWriter(type.asciiValue)
        build(&writer)
        send(writer.finished())
    }

    private func fields(_ notice: PGNotice, severity: String, into writer: inout PGMessageWriter) {
        for (code, value) in [("S", severity), ("V", severity), ("C", notice.code), ("M", notice.message)] as [(String, String)] {
            writer.int8(Character(code).asciiValue ?? 0)
            writer.string(value)
        }
        for (code, value) in [("D", notice.detail), ("H", notice.hint), ("P", notice.position.map(String.init)), ("W", notice.context)] {
            if let value {
                writer.int8(Character(code).asciiValue ?? 0)
                writer.string(value)
            }
        }
        writer.int8(0)
    }

    private func error(_ notice: PGNotice, severity: String = "ERROR") {
        message("E") { fields(notice, severity: severity, into: &$0) }
    }

    private func notice(_ notice: PGNotice) {
        message("N") { fields(notice, severity: notice.severity, into: &$0) }
    }

    private func authentication(_ code: Int32, _ build: (inout PGMessageWriter) -> Void = { _ in }) {
        message("R") { writer in
            writer.int32(code)
            build(&writer)
        }
    }

    private func readyForQuery() {
        message("Z") { writer in
            switch transaction {
            case .idle: writer.int8(UInt8(ascii: "I"))
            case .inTransaction: writer.int8(UInt8(ascii: "T"))
            case .failed: writer.int8(UInt8(ascii: "E"))
            }
        }
    }

    func interrupt() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            interrupted = true
            defer { interruption = nil }
            return interruption
        }
        waiting?.resume()
    }

    /// Waits `duration`, or less when interrupted; true when interrupted.
    private func wait(_ duration: Duration) async -> Bool {
        lock.withLock { interrupted = false }
        let timer = Task {
            try? await Task.sleep(for: duration)
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { interruption = nil }
                return interruption
            }
            waiting?.resume()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let already = lock.withLock { () -> Bool in
                if interrupted { return true }
                interruption = continuation
                return false
            }
            if already { continuation.resume() }
        }
        timer.cancel()
        return lock.withLock { interrupted }
    }

    // MARK: The conversation

    private func run() async {
        defer {
            let connection = connection
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            queue.asyncAfter(deadline: .now() + 2) { connection.forceCancel() }
            server?.ended(processID)
        }
        do {
            guard try await handshake() else { return }
            while true {
                let (type, body) = try await readMessage()
                if let ending = lock.withLock({ pendingEnd }) {
                    terminate(code: ending.code, message: ending.message)
                    return
                }
                guard try await handle(type, body) else { return }
            }
        } catch {
            return
        }
    }

    /// The untyped first messages and the sign-in; false when the connection ends there.
    private func handshake() async throws -> Bool {
        guard let server else { return false }
        let settings = server.settings
        var parameters: [String: String] = [:]
        while true {
            let length = Int(int32(try await read(4)[...]))
            let body = try await read(length - 4)
            let code = int32(body[0..<4])
            switch code {
            case PGFrontend.sslRequestCode:
                server.record(.sslRequest)
                send([UInt8(ascii: "N")])
                continue
            case PGFrontend.cancelRequestCode:
                server.cancel(processID: int32(body[4..<8]), secretKey: Array(body[8...]))
                return false
            default:
                var fields = body[4...].split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
                while fields.count >= 2 {
                    let name = fields.removeFirst()
                    if name.isEmpty { break }
                    parameters[name] = fields.removeFirst()
                }
            }
            break
        }
        server.record(.startup(parameters))
        user = parameters["user"] ?? ""
        let database = parameters["database"] ?? "dev"
        let usesTLS = connection.metadata(definition: NWProtocolTLS.definition) != nil
        if settings.requiresTLS, !usesTLS {
            error(PGNotice(severity: "FATAL", code: "28000",
                           message: "no pg_hba.conf entry for host \"::ffff:127.0.0.1\", user \"\(user)\", database \"\(database)\", SSL off"), severity: "FATAL")
            return false
        }
        if settings.signInDelay > .zero { try? await Task.sleep(for: settings.signInDelay) }
        if let refusal = settings.startupRefusal(parameters) {
            error(refusal, severity: "FATAL")
            return false
        }
        guard try await signIn(settings.auth, usesTLS: usesTLS) else { return false }
        if user.isEmpty { user = settings.currentUser.isEmpty ? "AzureAD:puggle@example.com" : settings.currentUser }
        authentication(0)
        var status: [String: String] = [
            "server_version": "8.0.2", "server_encoding": "UNICODE", "client_encoding": "UNICODE", "DateStyle": "ISO, MDY", "TimeZone": "UTC",
            "integer_datetimes": "on", "application_name": parameters["application_name"] ?? "", "is_superuser": "off",
            "session_authorization": user,
        ]
        status.merge(settings.parameters) { _, new in new }
        for (name, value) in status.sorted(by: { $0.key < $1.key }) {
            message("S") { writer in
                writer.string(name)
                writer.string(value)
            }
        }
        message("K") { writer in
            writer.int32(processID)
            writer.raw(RedshiftScriptedServer.secretKey)
        }
        readyForQuery()
        return true
    }

    private func signIn(_ auth: RedshiftScriptedServer.Auth, usesTLS: Bool) async throws -> Bool {
        let failed = PGNotice(severity: "FATAL", code: "28000", message: "password authentication failed for user \"\(user)\"")
        switch auth {
        case .trust:
            return true
        case .cleartext(let password):
            authentication(3)
            let given = try await passwordMessage()
            server?.record(.password(given))
            guard given == password else { return refuse(failed) }
            return true
        case .md5(let password):
            let salt: [UInt8] = [9, 8, 7, 6]
            authentication(5) { $0.raw(salt) }
            let given = try await passwordMessage()
            server?.record(.password(given))
            guard given == PGMD5.response(user: user, password: password, salt: salt) else { return refuse(failed) }
            return true
        case .sha256(let password, let salt, let algorithm):
            authentication(13) { writer in
                writer.int32(algorithm)
                writer.int32(Int32(salt.count))
                writer.raw(salt)
                writer.int32(Int32(RedshiftScriptedServer.serverNonce.count))
                writer.raw(RedshiftScriptedServer.serverNonce)
            }
            let (type, body) = try await readMessage()
            guard type == UInt8(ascii: "d"), body.count >= 8 else { return refuse(failed) }
            let digestLength = Int(int32(body[0..<4]))
            guard body.count >= 8 + digestLength else { return refuse(failed) }
            let digest = Array(body[4..<(4 + digestLength)])
            let nonceLength = Int(int32(body[(4 + digestLength)..<(8 + digestLength)]))
            let nonce = Array(body[(8 + digestLength)...].prefix(nonceLength))
            server?.record(.digest(digest: digest, clientNonce: nonce))
            let stored = Array(SHA256.hash(data: Array(password.utf8) + salt))
            guard digest == Array(SHA256.hash(data: stored + RedshiftScriptedServer.serverNonce + nonce)) else { return refuse(failed) }
            return true
        case .token(let expected):
            authentication(14)
            let (type, body) = try await readMessage()
            let token = String(decoding: body.prefix { $0 != 0 }, as: UTF8.self)
            server?.record(.token(token))
            guard type == UInt8(ascii: "i"), token == expected else {
                return refuse(PGNotice(severity: "FATAL", code: "28000", message: "Invalid token"))
            }
            return true
        }
    }

    private func passwordMessage() async throws -> String {
        let (type, body) = try await readMessage()
        guard type == UInt8(ascii: "p") else { return "" }
        return String(decoding: body.prefix { $0 != 0 }, as: UTF8.self)
    }

    private func refuse(_ notice: PGNotice) -> Bool {
        error(notice, severity: "FATAL")
        return false
    }

    // MARK: Queries

    /// Handles one message after sign-in; false to end the connection.
    private func handle(_ type: UInt8, _ body: [UInt8]) async throws -> Bool {
        guard let server else { return false }
        let text = { (bytes: ArraySlice<UInt8>) in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
        switch Character(Unicode.Scalar(type)) {
        case "Q":
            let sql = text(body[...])
            server.record(.query(sql))
            await simpleQuery(sql)
        case "P":
            let name = text(body[...])
            let sql = text(body[(name.utf8.count + 1)...])
            server.record(.parse(sql))
            guard !skippingToSync else { return true }
            pending = (sql, [])
            message("1")
        case "B":
            var offset = 0
            func cString() -> String {
                let value = text(body[offset...])
                offset += value.utf8.count + 1
                return value
            }
            func int16() -> Int {
                defer { offset += 2 }
                return Int(Int16(bitPattern: UInt16(body[offset]) << 8 | UInt16(body[offset + 1])))
            }
            _ = cString()
            _ = cString()
            offset += int16() * 2
            var parameters: [String?] = []
            for _ in 0..<int16() {
                let length = Int(int32(body[offset..<offset + 4]))
                offset += 4
                if length < 0 {
                    parameters.append(nil)
                } else {
                    parameters.append(String(decoding: body[offset..<offset + length], as: UTF8.self))
                    offset += length
                }
            }
            server.record(.bind(parameters))
            guard !skippingToSync else { return true }
            pending?.parameters = parameters
            message("2")
        case "D":
            // Described with the reply when it's executed.
            break
        case "E":
            guard !skippingToSync, let pending else { return true }
            self.pending = nil
            if await !send(reply(pending.sql, pending.parameters)) { skippingToSync = true }
        case "S":
            skippingToSync = false
            pending = nil
            readyForQuery()
        case "X":
            server.record(.terminate)
            return false
        default:
            error(PGNotice(severity: "FATAL", code: "08P01", message: "invalid frontend message type \(type)"), severity: "FATAL")
            return false
        }
        return true
    }

    /// A script's statements, split at semicolons (the tests' SQL has none inside strings).
    static func statements(_ sql: String) -> [String] {
        sql.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func simpleQuery(_ sql: String) async {
        let statements = Self.statements(sql)
        if statements.isEmpty { message("I") }
        for statement in statements {
            guard await send(reply(statement, [])) else {
                if transaction == .inTransaction { transaction = .failed }
                break
            }
            track(statement)
        }
        readyForQuery()
    }

    /// Sends a reply; false after an error.
    private func send(_ reply: RedshiftScriptedServer.Reply) async -> Bool {
        var reply = reply
        while true {
            switch reply {
            case .notices(let notices, let then):
                for item in notices { notice(item) }
                reply = then
            case .delay(let duration, let then):
                if await wait(duration) {
                    error(PGNotice(severity: "ERROR", code: "57014", message: "Query (\(processID)) cancelled on user's request"))
                    return false
                }
                reply = then
            case .error(let notice):
                error(notice)
                return false
            case .command(let tag):
                message("C") { $0.string(tag) }
                return true
            case .rows(let columns, let rows, let tag):
                rowDescription(columns)
                for row in rows { dataRow(row) }
                message("C") { $0.string(tag ?? "SELECT \(rows.count)") }
                return true
            }
        }
    }

    private func rowDescription(_ columns: [RedshiftScriptedServer.Column]) {
        message("T") { writer in
            writer.int16(Int16(columns.count))
            for column in columns {
                writer.string(column.name)
                writer.int32(0)
                writer.int16(0)
                writer.int32(Int32(bitPattern: column.type))
                writer.int16(-1)
                writer.int32(column.modifier)
                writer.int16(0)
            }
        }
    }

    private func dataRow(_ row: PGRow) {
        message("D") { writer in
            writer.int16(Int16(row.count))
            for value in row {
                if let value {
                    let bytes = Array(value.utf8)
                    writer.int32(Int32(bytes.count))
                    writer.raw(bytes)
                } else {
                    writer.int32(-1)
                }
            }
        }
    }

    /// Follows BEGIN, COMMIT and ROLLBACK.
    private func track(_ statement: String) {
        switch statement.split(separator: " ").first?.uppercased() ?? "" {
        case "BEGIN", "START": transaction = .inTransaction
        case "COMMIT", "END", "ROLLBACK", "ABORT": transaction = .idle
        default: break
        }
    }

    /// The client's own statements, then the test's.
    private func reply(_ sql: String, _ parameters: [String?]) async -> RedshiftScriptedServer.Reply {
        guard let server else { return .command("SELECT") }
        let settings = server.settings
        if sql == "SELECT version()" || sql == "SELECT version(), current_user" {
            let banner = "PostgreSQL 8.0.2 on i686-pc-linux-gnu, compiled by GCC gcc (GCC) 3.4.2 20041017 (Red Hat 3.4.2-6.fc3), Redshift \(settings.version)"
            return .rows(columns: [.init(name: "version", type: PGTypeOID.text), .init(name: "current_user", type: 19)], rows: [[banner, user]])
        }
        if sql == "SHOW enable_case_sensitive_identifier" {
            if settings.refusesCaseSetting {
                return .error(PGNotice(severity: "ERROR", code: "42704", message: "unrecognized configuration parameter \"enable_case_sensitive_identifier\""))
            }
            return .text(["enable_case_sensitive_identifier"], [[settings.isCaseSensitiveIdentifier ? "on" : "off"]])
        }
        if sql == "SHOW DATABASES" {
            if settings.refusesShowDatabases { return .error(PGNotice(severity: "ERROR", code: "42601", message: "syntax error at or near \"DATABASES\"")) }
            return .text(["database_name", "database_owner", "database_type", "database_acl", "parameters", "database_isolation_level"],
                         settings.databases.map { [$0.name, $0.owner, $0.type, nil, nil, "Snapshot Isolation"] })
        }
        if sql == "SELECT usesysid, usename FROM pg_catalog.pg_user" {
            return .text(["usesysid", "usename"], [["1", "rdsdb"], ["100", "puggle_admin"]])
        }
        if sql.hasPrefix("SELECT d.datname AS database_name") {
            return .text(["database_name", "database_owner", "allows_connections"],
                         settings.databases.filter { $0.type == "local" }.map { [$0.name, $0.owner == "1" ? "rdsdb" : "puggle_admin", "t"] } + [["template0", "rdsdb", "f"]])
        }
        return await settings.respond(sql, parameters)
    }
}

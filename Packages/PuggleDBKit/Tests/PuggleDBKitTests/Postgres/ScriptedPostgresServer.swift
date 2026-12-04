import CryptoKit
import Foundation
import Network
import Security
import os
@testable import PuggleDBKit

/// A PostgreSQL server in the test's process, listening on a port of 127.0.0.1: the SSLRequest (and TLS with the
/// PostgresTLS fixture's certificate), the startup message and every sign-in exchange, both query protocols with
/// portals and row limits, COPY both ways, cancel requests, notices and notifications. Each test scripts the replies
/// to its own statements; the client's own queries (versions, type names, databases, target checks) are answered
/// here. Everything the client sends is recorded.
final class ScriptedPostgresServer: Sendable {
    enum Auth: Sendable {
        case trust
        case cleartext(password: String)
        case md5(password: String)
        case scram(password: String, iterations: Int = 4096, offersPlus: Bool = true)
        /// Kerberos tokens as `ScriptedKerberosContext` makes and expects them.
        case gss
        /// A TLS client certificate whose common name is the user.
        case certificate
        /// SASL with mechanisms the client doesn't know.
        case sasl([String])
    }

    struct Settings: Sendable {
        var auth = Auth.trust
        /// Answers SSLRequest with `S` and does TLS (and direct TLS) with the fixture's certificate; otherwise `N`.
        var offersTLS = false
        /// The newest TLS version it takes; nil for the newest the Mac has. Under TLS 1.2 it hands out sessions, as a load
        /// balancer in front of a server does.
        var tlsMaximumVersion: tls_protocol_version_t?
        /// The identity it presents with TLS: the fixture’s name and folder.
        var tlsIdentity = (name: "server", folder: "Fixtures/PostgresTLS")
        /// Asks for a client certificate during the TLS handshake.
        var requestsClientCertificate = false
        /// pg_hba.conf with only `hostssl` lines: a plain startup is refused.
        var requiresTLS = false
        /// pg_hba.conf with only `hostnossl` lines: an encrypted startup is refused.
        var refusesTLS = false
        /// Sent instead of signing in.
        var startupError: PGNotice?
        /// Asked of each connection: a notice refuses that one, as a server that takes no more does.
        var startupRefusal: @Sendable () -> PGNotice? = { nil }
        /// Ends SCRAM with a signature that doesn't prove the password, as an impostor would.
        var tampersServerSignature = false
        /// How long a cancel request takes to reach its connection.
        var cancelDelay = Duration.zero
        /// How long a connection stays open after the client's Terminate, as a server process dropping temporary tables
        /// takes to end.
        var endDelay = Duration.zero
        /// Fails the client's type name lookups, as a very short statement_timeout would.
        var failsTypeLookups = false
        /// How many times in a row, on each connection, putting `statement_timeout` back is cancelled by the short
        /// timeout still in force, as on a server too busy to run even that in time.
        var cancelledTimeoutRestores = 0
        var version = "17.2"
        var versionNumber = "170002"
        /// Extra ParameterStatus messages (`in_hot_standby`…), and replacements for the usual ones.
        var parameters: [String: String] = [:]
        /// Leaves out ParameterStatus for `in_hot_standby` and `default_transaction_read_only`, as servers before 14.
        var isOlderThan14 = false
        var inRecovery = false
        var isReadOnly = false
        /// Answers the client's type name lookups for these OIDs (any modifier); others get format_type's "???".
        var typeNames: [UInt32: String] = [:]
        /// A database's own type names, in place of `typeNames` on connections to it: an OID names a type only in its
        /// own database.
        var typeNamesByDatabase: [ScalarName: [UInt32: String]] = [:]
        var databases: [PGDatabase] = [PGDatabase(name: "postgres", owner: "postgres", size: 7_000_000)]
        /// Answers every other statement.
        var respond: @Sendable (_ sql: String, _ parameters: [String?]) async -> Reply = { _, _ in .command("SELECT 0") }
    }

    /// What a statement returns.
    indirect enum Reply: Sendable {
        case rows(columns: [Column], rows: [PGRow], tag: String? = nil)
        case command(String)
        case error(PGNotice)
        case empty
        /// COPY … TO STDOUT, one CopyData per line.
        case copyOut([String])
        /// COPY … FROM STDIN; with `failAfter`, the server refuses the data once it holds more bytes than that.
        case copyIn(failAfter: Int? = nil)
        case notices([PGNotice], then: Reply)
        /// Waits before answering; a cancel request or the statement timeout interrupts it.
        case delay(Duration, then: Reply)

        static func text(_ names: [String], _ rows: [PGRow], tag: String? = nil) -> Reply {
            .rows(columns: names.map { Column(name: $0, type: PGTypeOID.text) }, rows: rows, tag: tag)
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
        case saslMechanism(String)
        case gssToken([UInt8])
        case query(String)
        case parse(name: String, sql: String)
        case bind(portal: String, parameters: [String?])
        case describe(String)
        case execute(portal: String, maxRows: Int32)
        case close(String)
        case sync
        case flush
        case copyData([UInt8])
        case copyDone
        case copyFail(String)
        case cancel(processID: Int32)
        case terminate
    }

    let port: UInt16
    let settings: Settings
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ScriptedPostgresServer")
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// The fixture's server certificate (DER), for checking channel binding.
    let certificate: [UInt8]?

    private struct State: Sendable {
        var events: [Event] = []
        var sessions: [Int32: ScriptedPGSession] = [:]
        var nextProcessID: Int32 = 5_000
        var startups = 0
        var isStopped = false
    }

    static let secretKey: [UInt8] = [0xDE, 0xAD, 0xBE, 0xEF]

    private init(listener: NWListener, port: UInt16, settings: Settings, certificate: [UInt8]?) {
        self.listener = listener
        self.port = port
        self.settings = settings
        self.certificate = certificate
    }

    /// A server listening on a free port of 127.0.0.1.
    static func start(_ configure: (inout Settings) -> Void = { _ in }) async throws -> ScriptedPostgresServer {
        var settings = Settings()
        configure(&settings)
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        var certificate: [UInt8]?
        if settings.offersTLS {
            let identity = try ClientIdentity(pkcs12: try PGTestTLS.data(settings.tlsIdentity.name + ".p12", subdirectory: settings.tlsIdentity.folder),
                                              password: PGTestTLS.password).identity
            var reference: SecCertificate?
            SecIdentityCopyCertificate(identity, &reference)
            certificate = reference.map { [UInt8](SecCertificateCopyData($0) as Data) }
            let tls = NWProtocolTLS.Options()
            let security = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
            if let maximum = settings.tlsMaximumVersion { sec_protocol_options_set_max_tls_protocol_version(security, maximum) }
            if let secIdentity = sec_identity_create(identity) { sec_protocol_options_set_local_identity(security, secIdentity) }
            sec_protocol_options_set_tls_resumption_enabled(security, true)
            sec_protocol_options_set_tls_tickets_enabled(security, true)
            if settings.requestsClientCertificate {
                sec_protocol_options_set_peer_authentication_required(security, true)
                sec_protocol_options_set_verify_block(security, { _, _, complete in complete(true) }, DispatchQueue.global())
            }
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
            listener.start(queue: DispatchQueue(label: "ScriptedPostgresServer.listener"))
        }
        let server = ScriptedPostgresServer(listener: listener, port: port, settings: settings, certificate: certificate)
        listener.newConnectionHandler = { [weak server] connection in
            guard let server else { return connection.cancel() }
            server.accept(connection)
        }
        return server
    }

    /// The server as a profile's host.
    var host: PostgresHost { PostgresHost(host: "127.0.0.1", port: Int(port)) }

    /// A profile for this server, signing in as `user`.
    func profile(user: String = "alice", auth: PostgresAuthMethod = .password, sslMode: PostgresSSLMode = .prefer,
                 _ configure: (inout PostgresProfile) -> Void = { _ in }) -> PostgresProfile {
        var profile = PostgresProfile(name: "Scripted", hosts: [host], database: "postgres", username: user, auth: auth, sslMode: sslMode)
        // Long enough for a busy Mac (reading a client certificate's .p12 alone can take seconds while every suite
        // runs at once); tests of timing out set their own.
        profile.connectTimeoutSeconds = 30
        configure(&profile)
        return profile
    }

    func stop() {
        let sessions = state.withLock { state -> [ScriptedPGSession] in
            state.isStopped = true
            return Array(state.sessions.values)
        }
        listener.cancel()
        for session in sessions { session.close() }
    }

    var events: [Event] { state.withLock { $0.events } }
    var queries: [String] {
        events.compactMap { event in
            switch event {
            case .query(let sql), .parse(_, let sql): sql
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

    /// Sends a NotificationResponse to every connection listening on `channel`.
    func notify(_ channel: String, payload: String) {
        let sessions = state.withLock { Array($0.sessions.values) }
        for session in sessions { session.notify(channel, payload: payload, from: 999) }
    }

    /// Ends a connection as `pg_terminate_backend` does: a FATAL error, then the end. Without `closing` only the error
    /// goes out, as when the client doesn’t hear the close.
    func terminate(processID: Int32, closing: Bool = true) {
        state.withLock { $0.sessions[processID] }?.terminate(closing: closing)
    }

    /// Ends every connection at once, as a crashed server would.
    func dropConnections() {
        let sessions = state.withLock { Array($0.sessions.values) }
        for session in sessions { session.close() }
    }

    private func accept(_ connection: NWConnection) {
        let processID = state.withLock { state -> Int32 in
            state.nextProcessID += 1
            return state.nextProcessID
        }
        let session = ScriptedPGSession(server: self, connection: connection, processID: processID, queue: queue)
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
final class ScriptedPGSession: @unchecked Sendable {
    private weak var server: ScriptedPostgresServer?
    private let connection: NWConnection
    private let processID: Int32
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var buffer: [UInt8] = []
    private var listening: Set<String> = []
    private var interruption: CheckedContinuation<Void, Never>?
    private var interrupted = false
    private var statementTimeout = "0"
    /// Restores of `statement_timeout` still to cancel (`Settings.cancelledTimeoutRestores`), counted down.
    private lazy var restoresToCancel = server?.settings.cancelledTimeoutRestores ?? 0
    private var transaction = PGTransactionStatus.idle
    private var user = ""
    /// The database the startup named.
    private var database = ""
    // Extended protocol
    private var statements: [String: String] = [:]
    private var portals: [String: Portal] = [:]
    private var skippingToSync = false

    private final class Portal {
        var sql: String
        var reply: ScriptedPostgresServer.Reply
        var columns: [ScriptedPostgresServer.Column]
        var rows: [PGRow]
        var sent = 0
        var tag: String
        var started = false

        init(sql: String, reply: ScriptedPostgresServer.Reply) {
            self.sql = sql
            self.reply = reply
            var inner = reply
            while true {
                switch inner {
                case .notices(_, let then), .delay(_, let then): inner = then
                default:
                    if case .rows(let columns, let rows, let tag) = inner {
                        self.columns = columns
                        self.rows = rows
                        self.tag = tag ?? "SELECT \(rows.count)"
                    } else {
                        columns = []
                        rows = []
                        if case .command(let tag) = inner { self.tag = tag } else { self.tag = "" }
                    }
                    return
                }
            }
        }
    }

    init(server: ScriptedPostgresServer, connection: NWConnection, processID: Int32, queue: DispatchQueue) {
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

    func terminate(closing: Bool) {
        error(PGNotice(severity: "FATAL", code: "57P01", message: "terminating connection due to administrator command"), severity: "FATAL")
        guard closing else { return }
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

    /// One typed message: its type and body.
    private func readMessage() async throws -> (type: UInt8, body: [UInt8]) {
        let header = try await read(5)
        let length = Int(int32(header[1...]))
        return (header[0], try await read(length - 4))
    }

    private func send(_ bytes: [UInt8]) {
        connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    private func message(_ type: Character, _ build: (inout PGMessageWriter) -> Void = { _ in }) {
        var writer = PGMessageWriter(type.asciiValue)
        build(&writer)
        send(writer.finished())
    }

    private func error(_ notice: PGNotice, severity: String = "ERROR") {
        message("E") { writer in
            writer.int8(UInt8(ascii: "S"))
            writer.string(severity)
            writer.int8(UInt8(ascii: "V"))
            writer.string(severity)
            writer.int8(UInt8(ascii: "C"))
            writer.string(notice.code)
            writer.int8(UInt8(ascii: "M"))
            writer.string(notice.message)
            for (code, value) in [("D", notice.detail), ("H", notice.hint), ("P", notice.position.map(String.init)), ("s", notice.schema),
                                  ("t", notice.table), ("c", notice.column), ("n", notice.constraint), ("W", notice.context), ("d", notice.dataType),
                                  ("F", notice.file), ("L", notice.line.map(String.init)), ("R", notice.routine)] {
                if let value {
                    writer.int8(Character(code).asciiValue ?? 0)
                    writer.string(value)
                }
            }
            writer.int8(0)
        }
    }

    private func notice(_ notice: PGNotice) {
        message("N") { writer in
            writer.int8(UInt8(ascii: "S"))
            writer.string(notice.severity)
            writer.int8(UInt8(ascii: "V"))
            writer.string(notice.severity)
            writer.int8(UInt8(ascii: "C"))
            writer.string(notice.code)
            writer.int8(UInt8(ascii: "M"))
            writer.string(notice.message)
            if let detail = notice.detail {
                writer.int8(UInt8(ascii: "D"))
                writer.string(detail)
            }
            writer.int8(0)
        }
    }

    private func authentication(_ code: Int32, _ data: [UInt8] = []) {
        message("R") { writer in
            writer.int32(code)
            writer.raw(data)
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

    func notify(_ channel: String, payload: String, from processID: Int32) {
        guard lock.withLock({ listening.contains(channel) }) else { return }
        message("A") { writer in
            writer.int32(processID)
            writer.string(channel)
            writer.string(payload)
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
            // What was sent goes out before the connection closes.
            let connection = connection
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            queue.asyncAfter(deadline: .now() + 2) { connection.forceCancel() }
            server?.ended(processID)
        }
        do {
            guard try await handshake() else { return }
            while true {
                let (type, body) = try await readMessage()
                guard try await handle(type, body) else { return }
            }
        } catch {
            return
        }
    }

    /// The untyped first messages and sign-in; false when the connection ends there.
    private func handshake() async throws -> Bool {
        guard let server else { return false }
        let settings = server.settings
        var parameters: [String: String] = [:]
        while true {
            let lengthBytes = try await read(4)
            let length = Int(int32(lengthBytes[...]))
            let body = try await read(length - 4)
            let code = int32(body[0..<4])
            switch code {
            case PGFrontend.sslRequestCode:
                server.record(.sslRequest)
                send([UInt8(ascii: "N")])
                continue
            case 80_877_104: // GSSENCRequest
                send([UInt8(ascii: "N")])
                continue
            case PGFrontend.cancelRequestCode:
                if settings.cancelDelay > .zero { try? await Task.sleep(for: settings.cancelDelay) }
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
        let database = parameters["database"] ?? user
        self.database = database
        let usesTLS = connection.metadata(definition: NWProtocolTLS.definition) != nil
        if settings.requiresTLS, !usesTLS {
            error(PGNotice(severity: "FATAL", code: "28000", message: "no pg_hba.conf entry for host \"127.0.0.1\", user \"\(user)\", database \"\(database)\", no encryption"), severity: "FATAL")
            return false
        }
        if settings.refusesTLS, usesTLS {
            error(PGNotice(severity: "FATAL", code: "28000", message: "no pg_hba.conf entry for host \"127.0.0.1\", user \"\(user)\", database \"\(database)\", SSL encryption"), severity: "FATAL")
            return false
        }
        if let startupError = settings.startupError ?? settings.startupRefusal() {
            error(startupError, severity: "FATAL")
            return false
        }
        guard try await signIn(settings.auth, usesTLS: usesTLS) else { return false }
        authentication(0)
        var status: [String: String] = [
            "server_version": settings.version, "server_encoding": "UTF8", "client_encoding": parameters["client_encoding"] ?? "SQL_ASCII",
            "DateStyle": parameters["DateStyle"] == "ISO" ? "ISO, MDY" : "ISO, MDY", "TimeZone": "UTC", "integer_datetimes": "on",
            "standard_conforming_strings": "on", "session_authorization": user, "application_name": parameters["application_name"] ?? "",
            "is_superuser": "on", "IntervalStyle": "postgres",
        ]
        if !settings.isOlderThan14 {
            status["in_hot_standby"] = settings.inRecovery ? "on" : "off"
            let options = parameters["options"] ?? ""
            status["default_transaction_read_only"] = settings.isReadOnly || options.contains("default_transaction_read_only=on") ? "on" : "off"
        }
        status.merge(settings.parameters) { _, new in new }
        for (name, value) in status.sorted(by: { $0.key < $1.key }) {
            message("S") { writer in
                writer.string(name)
                writer.string(value)
            }
        }
        message("K") { writer in
            writer.int32(processID)
            writer.raw(ScriptedPostgresServer.secretKey)
        }
        readyForQuery()
        return true
    }

    private func signIn(_ auth: ScriptedPostgresServer.Auth, usesTLS: Bool) async throws -> Bool {
        let failed = PGNotice(severity: "FATAL", code: "28P01", message: "password authentication failed for user \"\(user)\"")
        switch auth {
        case .trust:
            return true
        case .cleartext(let password):
            authentication(3)
            let given = try await passwordMessage()
            server?.record(.password(given))
            guard given == password else {
                error(failed, severity: "FATAL")
                return false
            }
            return true
        case .md5(let password):
            let salt: [UInt8] = [1, 2, 3, 4]
            authentication(5, salt)
            let given = try await passwordMessage()
            server?.record(.password(given))
            guard given == PGMD5.response(user: user, password: password, salt: salt) else {
                error(failed, severity: "FATAL")
                return false
            }
            return true
        case .scram(let password, let iterations, let offersPlus):
            return try await scram(password: password, iterations: iterations, offersPlus: offersPlus && usesTLS)
        case .gss:
            authentication(7)
            let (_, token) = try await readMessage()
            server?.record(.gssToken(token))
            guard token == Array("client-token".utf8) else {
                error(PGNotice(severity: "FATAL", code: "28000", message: "GSSAPI authentication failed for user \"\(user)\""), severity: "FATAL")
                return false
            }
            authentication(8, Array("server-token".utf8))
            return true
        case .certificate:
            var subject: String?
            if let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
                _ = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { certificate in
                    guard subject == nil else { return }
                    subject = SecCertificateCopySubjectSummary(sec_certificate_copy_ref(certificate).takeRetainedValue()) as String?
                }
            }
            guard subject == user else {
                error(PGNotice(severity: "FATAL", code: "28000", message: "certificate authentication failed for user \"\(user)\""), severity: "FATAL")
                return false
            }
            return true
        case .sasl(let mechanisms):
            authentication(10, mechanisms.flatMap { Array($0.utf8) + [0] } + [0])
            _ = try await readMessage()
            error(failed, severity: "FATAL")
            return false
        }
    }

    private func passwordMessage() async throws -> String {
        let (type, body) = try await readMessage()
        guard type == UInt8(ascii: "p") else { return "" }
        return String(decoding: body.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// The server's side of SCRAM-SHA-256(-PLUS), checking the client's proof and channel binding.
    private func scram(password: String, iterations: Int, offersPlus: Bool) async throws -> Bool {
        let mechanisms = (offersPlus ? ["SCRAM-SHA-256-PLUS"] : []) + ["SCRAM-SHA-256"]
        authentication(10, mechanisms.flatMap { Array($0.utf8) + [0] } + [0])
        let (_, initial) = try await readMessage()
        let mechanism = String(decoding: initial.prefix { $0 != 0 }, as: UTF8.self)
        server?.record(.saslMechanism(mechanism))
        let afterName = initial.dropFirst(mechanism.utf8.count + 1)
        let first = String(decoding: afterName.dropFirst(4), as: UTF8.self)
        // gs2 header, then client-first-bare.
        let parts = first.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return refuse("malformed SCRAM message") }
        let flag = String(parts[0])
        let bare = String(parts[2])
        let gs2Header = flag + "," + parts[1] + ","
        if flag == "y", offersPlus {
            return refuse("SCRAM channel binding negotiation error", code: "08P01")
        }
        if flag.hasPrefix("p="), mechanism != "SCRAM-SHA-256-PLUS" { return refuse("malformed SCRAM message") }
        guard let clientNonce = bare.split(separator: ",").first(where: { $0.hasPrefix("r=") })?.dropFirst(2) else { return refuse("no nonce") }
        let salt = Array("puggle-salt-0001".utf8)
        let nonce = clientNonce + "server-nonce-xyz"
        let serverFirst = "r=\(nonce),s=\(Data(salt).base64EncodedString()),i=\(iterations)"
        authentication(11, Array(serverFirst.utf8))
        let (_, finalBody) = try await readMessage()
        let clientFinal = String(decoding: finalBody, as: UTF8.self)
        guard let proofRange = clientFinal.range(of: ",p=") else { return refuse("no proof") }
        let withoutProof = String(clientFinal[..<proofRange.lowerBound])
        let proof = [UInt8](Data(base64Encoded: String(clientFinal[proofRange.upperBound...])) ?? Data())
        // Channel binding: c= must hold the gs2 header and, for p=, the certificate's hash.
        var binding = Array(gs2Header.utf8)
        if flag.hasPrefix("p="), let certificate = server?.certificate, let hash = PGChannelBinding.endPointHash(certificate: certificate) {
            binding += hash
        }
        guard withoutProof.hasPrefix("c=\(Data(binding).base64EncodedString()),r=\(nonce)") else {
            return refuse("SCRAM channel binding check failed", code: "28000")
        }
        let prepared = SCRAMConversation.preparedPassword(password, username: "", variant: .sha256)
        let salted = SCRAMConversation.pbkdf2(password: prepared, salt: salt, iterations: iterations, variant: .sha256)
        func hmac(_ key: [UInt8], _ text: String) -> [UInt8] { Array(HMAC<SHA256>.authenticationCode(for: Array(text.utf8), using: SymmetricKey(data: key))) }
        let clientKey = hmac(salted, "Client Key")
        let storedKey = Array(SHA256.hash(data: clientKey))
        let authMessage = "\(bare),\(serverFirst),\(withoutProof)"
        let signature = hmac(storedKey, authMessage)
        let recovered = zip(proof, signature).map { $0 ^ $1 }
        guard proof.count == 32, Array(SHA256.hash(data: recovered)) == storedKey else {
            error(PGNotice(severity: "FATAL", code: "28P01", message: "password authentication failed for user \"\(user)\""), severity: "FATAL")
            return false
        }
        var serverSignature = hmac(hmac(salted, "Server Key"), authMessage)
        if server?.settings.tampersServerSignature == true { serverSignature[0] ^= 0xFF }
        authentication(12, Array("v=\(Data(serverSignature).base64EncodedString())".utf8))
        return true
    }

    private func refuse(_ text: String, code: String = "08P01") -> Bool {
        error(PGNotice(severity: "FATAL", code: code, message: text), severity: "FATAL")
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
            server.record(.parse(name: name, sql: sql))
            guard !skippingToSync else { return true }
            if Self.statements(sql).count > 1 {
                failExtended(PGNotice(severity: "ERROR", code: "42601", message: "cannot insert multiple commands into a prepared statement"))
            } else {
                statements[name] = sql
                message("1")
            }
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
            let portal = cString()
            let statement = cString()
            let formats = int16()
            offset += formats * 2
            let count = int16()
            var parameters: [String?] = []
            for _ in 0..<count {
                let length = Int(int32(body[offset..<offset + 4]))
                offset += 4
                if length < 0 {
                    parameters.append(nil)
                } else {
                    parameters.append(String(decoding: body[offset..<offset + length], as: UTF8.self))
                    offset += length
                }
            }
            server.record(.bind(portal: portal, parameters: parameters))
            guard !skippingToSync else { return true }
            guard let sql = statements[statement] else {
                failExtended(PGNotice(severity: "ERROR", code: "26000", message: "prepared statement \"\(statement)\" does not exist"))
                return true
            }
            if transaction == .failed {
                failExtended(Self.aborted)
                return true
            }
            portals[portal] = Portal(sql: sql, reply: await reply(sql, parameters))
            message("2")
        case "D":
            let kind = body[0]
            let name = text(body[1...])
            server.record(.describe(name))
            guard !skippingToSync else { return true }
            if kind == UInt8(ascii: "S") {
                message("t") { $0.int16(0) }
                message("n")
            } else if let portal = portals[name] {
                if case .error = portal.reply {
                    message("n")
                } else if portal.columns.isEmpty {
                    message("n")
                } else {
                    rowDescription(portal.columns)
                }
            }
        case "E":
            let name = text(body[...])
            let maxRows = int32(body[(name.utf8.count + 1)...])
            server.record(.execute(portal: name, maxRows: maxRows))
            guard !skippingToSync, let portal = portals[name] else { return true }
            await execute(portal, maxRows: Int(maxRows))
        case "C":
            let name = text(body[1...])
            server.record(.close(name))
            guard !skippingToSync else { return true }
            if body[0] == UInt8(ascii: "P") { portals[name] = nil } else { statements[name] = nil }
            message("3")
        case "S":
            server.record(.sync)
            skippingToSync = false
            portals[""] = nil
            if transaction == .idle { portals = [:] }
            readyForQuery()
        case "H":
            server.record(.flush)
        case "d":
            server.record(.copyData(body))
        case "c":
            server.record(.copyDone)
        case "f":
            server.record(.copyFail(text(body[...])))
        case "X":
            server.record(.terminate)
            // As a server does: the process ends, its place under a connection limit with it, then the connection.
            if server.settings.endDelay > .zero {
                try? await Task.sleep(for: server.settings.endDelay)
                server.ended(processID)
            }
            return false
        default:
            error(PGNotice(severity: "FATAL", code: "08P01", message: "invalid frontend message type \(type)"), severity: "FATAL")
            return false
        }
        return true
    }

    private static let aborted = PGNotice(severity: "ERROR", code: "25P02", message: "current transaction is aborted, commands ignored until end of transaction block")

    private func failExtended(_ notice: PGNotice) {
        error(notice)
        skippingToSync = true
        if transaction == .inTransaction { transaction = .failed }
    }

    /// A script's statements, split at semicolons (the tests' SQL has none inside strings).
    static func statements(_ sql: String) -> [String] {
        sql.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func simpleQuery(_ sql: String) async {
        let statements = Self.statements(sql)
        if statements.isEmpty { message("I") }
        for statement in statements {
            if transaction == .failed, !Self.endsTransaction(statement) {
                error(Self.aborted)
                break
            }
            let portal = Portal(sql: statement, reply: await reply(statement, []))
            guard await run(portal, maxRows: 0, describe: true) else {
                if transaction == .inTransaction { transaction = .failed }
                break
            }
            track(statement)
        }
        readyForQuery()
    }

    private func execute(_ portal: Portal, maxRows: Int) async {
        guard await run(portal, maxRows: maxRows, describe: false) else {
            skippingToSync = true
            if transaction == .inTransaction { transaction = .failed }
            return
        }
        if portal.sent >= portal.rows.count { track(portal.sql) }
    }

    /// Sends a portal's results (for the simple protocol with its RowDescription). False after an error.
    private func run(_ portal: Portal, maxRows: Int, describe: Bool) async -> Bool {
        var reply = portal.reply
        while true {
            switch reply {
            case .notices(let notices, let then):
                if !portal.started { for item in notices { notice(item) } }
                reply = then
                continue
            case .delay(let duration, let then):
                if !portal.started {
                    let limit = Self.milliseconds(statementTimeout)
                    let waited = limit > 0 && limit < Int(duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000)
                        ? Duration.milliseconds(limit) : duration
                    if await wait(waited) {
                        error(PGNotice(severity: "ERROR", code: "57014", message: "canceling statement due to user request"))
                        return false
                    }
                    if waited != duration {
                        error(PGNotice(severity: "ERROR", code: "57014", message: "canceling statement due to statement timeout"))
                        return false
                    }
                }
                reply = then
                continue
            case .error(let notice):
                error(notice)
                return false
            case .empty:
                message("I")
                return true
            case .command(let tag):
                message("C") { $0.string(tag) }
                return true
            case .rows:
                portal.started = true
                if describe { rowDescription(portal.columns) }
                let begin = portal.sent
                let end = maxRows > 0 ? min(begin + maxRows, portal.rows.count) : portal.rows.count
                for row in portal.rows[begin..<end] { dataRow(row) }
                portal.sent = end
                if maxRows > 0, end < portal.rows.count {
                    message("s")
                } else {
                    // As the server does, a SELECT's tag counts the rows of this Execute only.
                    message("C") { $0.string(portal.tag.hasPrefix("SELECT") && begin > 0 ? "SELECT \(end - begin)" : portal.tag) }
                }
                return true
            case .copyOut(let lines):
                message("H") { writer in
                    writer.int8(0)
                    writer.int16(1)
                    writer.int16(0)
                }
                for line in lines { message("d") { $0.raw(Array((line + "\n").utf8)) } }
                message("c")
                message("C") { $0.string("COPY \(lines.count)") }
                return true
            case .copyIn(let failAfter):
                return await copyIn(failAfter: failAfter)
            }
        }
    }

    private func copyIn(failAfter: Int?) async -> Bool {
        message("G") { writer in
            writer.int8(0)
            writer.int16(2)
            writer.int16(0)
            writer.int16(0)
        }
        var received: [UInt8] = []
        while true {
            guard let (type, body) = try? await readMessage() else { return false }
            switch Character(Unicode.Scalar(type)) {
            case "d":
                server?.record(.copyData(body))
                received += body
                if let failAfter, received.count > failAfter {
                    error(PGNotice(severity: "ERROR", code: "22P02", message: "invalid input syntax for type integer: \"x\"", context: "COPY t, line 2"))
                    return false
                }
            case "c":
                server?.record(.copyDone)
                let lines = received.split(separator: UInt8(ascii: "\n")).count
                message("C") { $0.string("COPY \(lines)") }
                return true
            case "f":
                let reason = String(decoding: body.prefix { $0 != 0 }, as: UTF8.self)
                server?.record(.copyFail(reason))
                error(PGNotice(severity: "ERROR", code: "57014", message: "COPY from stdin failed: \(reason)"))
                return false
            default:
                continue
            }
        }
    }

    private func rowDescription(_ columns: [ScriptedPostgresServer.Column]) {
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

    private static func endsTransaction(_ statement: String) -> Bool {
        let word = statement.split(separator: " ").first?.uppercased() ?? ""
        return ["ROLLBACK", "COMMIT", "END", "ABORT"].contains(word)
    }

    /// Follows BEGIN, COMMIT, ROLLBACK (and ROLLBACK TO a savepoint), and LISTEN.
    private func track(_ statement: String) {
        let words = statement.split(separator: " ")
        switch words.first?.uppercased() ?? "" {
        case "BEGIN", "START": transaction = .inTransaction
        case "ROLLBACK" where words.count > 1 && words[1].uppercased() == "TO": transaction = .inTransaction
        case "COMMIT", "END", "ROLLBACK", "ABORT": transaction = .idle
        case "LISTEN":
            if words.count > 1 { lock.withLock { _ = listening.insert(String(words[1])) } }
        default: break
        }
    }

    private static func milliseconds(_ setting: String) -> Int {
        if setting.hasSuffix("ms") { return Int(setting.dropLast(2)) ?? 0 }
        if setting.hasSuffix("s") { return (Int(setting.dropLast()) ?? 0) * 1_000 }
        return Int(setting) ?? 0
    }

    /// The client's own queries, then the test's.
    private func reply(_ sql: String, _ parameters: [String?]) async -> ScriptedPostgresServer.Reply {
        guard let server else { return .empty }
        let settings = server.settings
        if sql == "SHOW server_version_num" {
            return .rows(columns: [.init(name: "server_version_num", type: PGTypeOID.text)], rows: [[settings.versionNumber]])
        }
        if sql == "SHOW transaction_read_only" {
            return .rows(columns: [.init(name: "transaction_read_only", type: PGTypeOID.text)], rows: [[settings.isReadOnly ? "on" : "off"]])
        }
        if sql == "SELECT pg_catalog.pg_is_in_recovery()" {
            return .rows(columns: [.init(name: "pg_is_in_recovery", type: PGTypeOID.bool)], rows: [[settings.inRecovery ? "t" : "f"]])
        }
        if sql.hasPrefix("SELECT t.o, t.m, pg_catalog.format_type") {
            if settings.failsTypeLookups { return .error(PGNotice(severity: "ERROR", code: "57014", message: "canceling statement due to statement timeout")) }
            let arrays = sql.split(separator: "'").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
            guard arrays.count == 2 else { return .error(PGNotice(severity: "ERROR", code: "42601", message: "bad lookup")) }
            let oids = arrays[0].trimmingCharacters(in: CharacterSet(charactersIn: "{}")).split(separator: ",").map(String.init)
            let modifiers = arrays[1].trimmingCharacters(in: CharacterSet(charactersIn: "{}")).split(separator: ",").map(String.init)
            let names = settings.typeNamesByDatabase[ScalarName(database)] ?? settings.typeNames
            let rows: [PGRow] = zip(oids, modifiers).map { oid, modifier in
                let name = UInt32(oid).flatMap { names[$0] } ?? "???"
                let shown = modifier == "-1" ? name : "\(name)(\(Int(modifier).map { $0 - 4 } ?? 0))"
                return [oid, modifier, shown]
            }
            return .rows(columns: [.init(name: "o", type: PGTypeOID.oid), .init(name: "m", type: PGTypeOID.int4), .init(name: "format_type", type: PGTypeOID.text)],
                         rows: rows)
        }
        if sql.hasPrefix("SELECT d.datname") {
            let rows: [PGRow] = settings.databases.map { database in
                [database.name, database.owner, database.encoding, database.isTemplate ? "t" : "f", database.allowsConnections ? "t" : "f",
                 database.size.map(String.init), database.comment]
            }
            return .text(["datname", "owner", "encoding", "datistemplate", "datallowconn", "size", "description"], rows)
        }
        if sql.hasPrefix("SELECT pg_catalog.current_setting('statement_timeout'), pg_catalog.set_config('statement_timeout', ") {
            let previous = statementTimeout
            let value = sql.split(separator: "'").dropFirst(5).first.map(String.init) ?? "0"
            statementTimeout = value
            return .text(["current_setting", "set_config"], [[previous, value]])
        }
        let word = sql.split(separator: " ").first?.uppercased() ?? ""
        if ["BEGIN", "COMMIT", "ROLLBACK", "LISTEN", "UNLISTEN", "SET", "NOTIFY", "SAVEPOINT", "RELEASE"].contains(word) {
            return .command(word)
        }
        if sql.hasPrefix("SELECT pg_catalog.set_config('statement_timeout', ") {
            if restoresToCancel > 0 {
                restoresToCancel -= 1
                return .error(PGNotice(severity: "ERROR", code: "57014", message: "canceling statement due to statement timeout"))
            }
            statementTimeout = sql.split(separator: "'").dropFirst(3).first.map(String.init) ?? "0"
            return .text(["set_config"], [[statementTimeout]])
        }
        return await settings.respond(sql, parameters)
    }
}

/// Answers an SSLRequest with `S` and adds TLS above itself, or lets a plain first message (or a direct TLS
/// handshake) through.
final class ScriptedSSLFramer: NWProtocolFramerImplementation {
    static let label = "Scripted PostgreSQL SSL"
    static let definition = NWProtocolFramer.Definition(implementation: ScriptedSSLFramer.self)
    static let tlsKey = "tls"
    private var isSettled = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !isSettled else { return 0 }
        var peeked: [UInt8] = []
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 8) { buffer, _ in
            if let buffer { peeked = Array(buffer) }
            return 0
        }
        guard let first = peeked.first else { return 8 }
        let tls = (framer.options[Self.tlsKey] as? ScriptedTLSOptionsBox)?.options
        if first == 0x16, let tls {
            // A ClientHello: direct TLS, which gets the bytes read so far.
            try? framer.prependApplicationProtocol(options: tls)
            settle(framer, handingOn: true)
            return 0
        }
        guard peeked.count == 8 else { return 8 }
        let code = Int32(bitPattern: UInt32(peeked[4]) << 24 | UInt32(peeked[5]) << 16 | UInt32(peeked[6]) << 8 | UInt32(peeked[7]))
        if code == PGFrontend.sslRequestCode, let tls {
            _ = framer.parseInput(minimumIncompleteLength: 8, maximumLength: 8) { _, _ in 8 }
            framer.writeOutput(data: Data([UInt8(ascii: "S")]))
            try? framer.prependApplicationProtocol(options: tls)
            settle(framer, handingOn: false)
        } else {
            settle(framer, handingOn: true)
        }
        return 0
    }

    /// Passes bytes through from now on. Bytes the framer has but didn't take don't pass through by themselves, so
    /// `handingOn` delivers them first.
    private func settle(_ framer: NWProtocolFramer.Instance, handingOn: Bool) {
        isSettled = true
        if handingOn {
            var pending = Data()
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1 << 16) { buffer, _ in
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
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

/// `@unchecked Sendable`: the options are set up once and only read by the framer afterwards.
final class ScriptedTLSOptionsBox: @unchecked Sendable {
    let options: NWProtocolTLS.Options

    init(options: NWProtocolTLS.Options) {
        self.options = options
    }
}

/// The PostgresTLS fixtures: identities made only for these tests (password "puggle").
enum PGTestTLS {
    static let password = "puggle"

    static func data(_ name: String, subdirectory: String = "Fixtures/PostgresTLS") throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: subdirectory) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: name])
        }
        return try Data(contentsOf: url)
    }

    /// `server` or `client`.
    static func identity(_ name: String) throws -> SecIdentity {
        try ClientIdentity(pkcs12: try data(name + ".p12"), password: password).identity
    }

    static func signatureCertificate(_ name: String) throws -> [UInt8] {
        [UInt8](try data(name + ".der", subdirectory: "Fixtures/PostgresTLS/signatures"))
    }
}

extension PostgresClientConnector {
    /// A connector for scripted servers, with Kerberos and the environment's AWS credentials scripted too.
    static func scripted(kerberos: (any KerberosClient)? = nil, environment: [String: String] = [:], now: Date? = nil) -> PostgresClientConnector {
        var connector = PostgresClientConnector(appVersion: "9.9.9")
        var services = SignInServices()
        if let kerberos { services.kerberos = kerberos }
        services.environment = { environment }
        connector.signInServices = services
        if let now { connector.now = { now } }
        return connector
    }
}

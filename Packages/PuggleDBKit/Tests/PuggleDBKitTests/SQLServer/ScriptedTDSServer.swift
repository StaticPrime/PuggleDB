import Foundation
import Network
import Security
import os
@testable import PuggleDBKit

/// A SQL Server in the test’s process, listening on a port of 127.0.0.1 and speaking real TDS to PuggleDB’s client:
/// PRELOGIN (without encryption; with `encrypts`, TLS in PRELOGIN packets; or with `strict`, TLS first and TDS 8.0, using
/// the PostgresTLS fixture’s certificate), LOGIN7 with a SQL login, SQL batches, sp_executesql and procedure calls,
/// attention, transactions, `USE`, resets and bulk loads. Each test scripts the replies to its own SQL with `respond`;
/// the client’s own queries (its SET options, the server’s facts, the database list) are answered here. Everything the
/// client sends is recorded.
///
/// Sign-ins beyond SQL logins are scripted too: Windows accounts with NTLM (the server checks the NTLMv2 response and its
/// MIC), Kerberos legs with tokens the test chooses, Microsoft Entra ID’s FEDAUTH with an access token or FEDAUTHINFO
/// first, routing to another server, refused sign-ins queued by the test, expired passwords and changing them, a
/// mirroring partner and a named instance.
///
/// Connect with `profile()` and `secrets` (Optional encryption, which a server without encryption needs, or Strict).
/// Result columns are declared by T-SQL type name and their values written from canonical text; types that travel as
/// text (xml, json, vector, spatial, sql_variant, text and ntext) are written as nvarchar(max).
final class ScriptedTDSServer: Sendable {
    struct Settings: Sendable {
        var user = "sa"
        /// The login’s password; nil takes any.
        var password: String? = "Pug-Pass-1"
        /// TLS from the first byte with ALPN `tds/8.0` (Strict), instead of PRELOGIN without encryption.
        var strict = false
        /// Encrypts as TDS 7.x does, with TLS in PRELOGIN packets, instead of PRELOGIN without encryption.
        var encrypts = false
        /// The newest TLS version it takes; nil for the newest the Mac has. Under TLS 1.2 it hands out sessions.
        var tlsMaximumVersion: tls_protocol_version_t?
        /// The identity it presents with TLS: the fixture’s name and folder.
        var tlsIdentity = (name: "server", folder: "Fixtures/PostgresTLS")
        var productVersion = "16.0.4135.4"
        var engineEdition = 3
        var edition = "Developer Edition (64-bit)"
        var serverName = "SCRIPTED"
        var hostPlatform = "Linux"
        /// The login’s default database, opened when LOGIN7 names none.
        var defaultDatabase = "master"
        var databases = ["master", "tempdb", "model", "msdb", "shop"]
        var collation = SQLServerCollation(lcid: 0x0409, flags: 0x0D, version: 0, sortID: 52)
        /// The server’s collation as `SERVERPROPERTY('Collation')` names it.
        var collationName = "SQL_Latin1_General_CP1_CI_AS"
        /// Refuses every sign-in with this error (18456 by default).
        var loginError: (number: Int, message: String)?
        /// Refuses the first sign-ins with these errors, one each, then signs in.
        var loginFailures: [(number: Int, message: String)] = []
        /// Asked of each sign-in: an error refuses that one, as a server that takes no more connections does.
        var loginRefusal: @Sendable () -> (number: Int, message: String)? = { nil }
        /// A named instance: PRELOGIN naming another one is told it isn’t this one.
        var instanceName: String?
        /// A Windows account that signs in with NTLM; the server checks the NTLMv2 response and its MIC.
        var windowsAccount: (user: String, domain: String, password: String)?
        /// Kerberos legs.
        var kerberos: KerberosScript?
        /// Microsoft Entra ID.
        var entra: EntraScript?
        /// Sends every connection on to this address after LOGINACK (routing ENVCHANGE 20).
        var routing: (host: String, port: Int)?
        /// Sends every connection back to this server itself, for a route that never ends.
        var routesToItself = false
        /// The password has expired: sign-ins fail with 18487 unless they change it.
        var passwordExpired = false
        /// Refuses a new password with this error (18466: not complex enough).
        var newPasswordError: Int?
        /// The mirroring partner every login response names (ENVCHANGE 13).
        var mirroringPartner: String?
        /// Answers every other request.
        var respond: @Sendable (Request) async -> [Reply] = { _ in [] }
    }

    /// Kerberos as the server plays it: the first token it expects (made from the server’s port, which service
    /// principal names carry), a token it sends back, and the answer it then waits for (nil: LOGINACK follows its token
    /// at once).
    struct KerberosScript: Sendable {
        var expectedToken: @Sendable (_ port: UInt16) -> [UInt8]
        var replyToken: [UInt8]?
        var expectedAnswer: [UInt8]?
    }

    /// Microsoft Entra ID as the server plays it: where its accounts sign in, the resource, the access tokens it takes,
    /// and whether PRELOGIN asks for FEDAUTH to be echoed.
    struct EntraScript: Sendable {
        var stsURL = "https://login.microsoftonline.com/pugs-tenant"
        var spn = "https://database.windows.net/"
        var acceptedTokens: Set<String> = []
        var requiresEcho = true
    }

    /// A request the script answers.
    struct Request: Sendable, Hashable {
        enum Kind: Sendable, Hashable {
            case batch
            /// sp_executesql: `sql` is its statement, `parameters` the statement’s own.
            case executeSQL
            /// A procedure called by name.
            case procedure
        }

        var kind: Kind
        /// The SQL of a batch or sp_executesql; empty for a procedure call.
        var sql: String
        /// The procedure’s name, for a procedure call.
        var procedure: String
        var parameters: [Parameter]
        /// The database the connection is in.
        var database: String
        /// The transaction descriptor the request carried in ALL_HEADERS (0 outside a transaction).
        var transaction: UInt64
    }

    /// A parameter as the client sent it.
    struct Parameter: Sendable, Hashable {
        var name: String
        /// Its value as canonical text, nil for NULL.
        var value: String?
        /// Its type as T-SQL names it ("nvarchar(4000)", "int").
        var typeName: String
        var isOutput: Bool
    }

    /// What a request returns, in order. A batch ends with a final DONE and a procedure call with DONEPROC, added here.
    enum Reply: Sendable {
        /// A result set: its columns (name and T-SQL type name) and rows as canonical text, then its count.
        case rows([Column], [[String?]])
        /// A statement’s count: "(n rows affected)".
        case count(Int)
        /// PRINT output or information (class 0–10).
        case message(String, number: Int = 0, line: Int = 1)
        /// An error (class 11 and up); the statement fails and the batch goes on.
        case error(String, number: Int = 50000, level: Int = 16, state: Int = 1, line: Int = 1)
        /// The connection moves to another database, as `USE` does.
        case useDatabase(String)
        case beginTransaction
        case commitTransaction
        case rollbackTransaction
        case returnStatus(Int)
        /// An output parameter’s value.
        case outputParameter(name: String, value: String?, typeName: String)
        /// Waits before going on; an attention ends the request there.
        case delay(Duration)
        /// A statement without a count.
        case done
    }

    /// A result column: its name and T-SQL type name.
    struct Column: Sendable {
        var name: String
        var typeName: String

        init(_ name: String, _ typeName: String = "nvarchar(100)") {
            self.name = name
            self.typeName = typeName
        }
    }

    /// One thing the server received.
    enum Event: Sendable, Hashable {
        case prelogin(encryption: UInt8)
        case login(Login)
        case batch(String)
        case rpc(String)
        case attention
        /// A request that came with RESETCONNECTION.
        case reset
        case bulkLoad(rows: [[String?]])
        /// A message the client dropped with IGNORE.
        case ignored
        /// An SSPI message’s token (NTLM’s AUTHENTICATE, Kerberos’s answer).
        case sspi([UInt8])
        /// What the server read in NTLM’s AUTHENTICATE: the service name (MsvAvTargetName), whether it had a MIC and
        /// channel bindings, and whether the response checked out.
        case ntlm(targetName: String?, hadMIC: Bool, hadChannelBindings: Bool, verified: Bool)
        /// FEDAUTHINFO sent, for a sign-in that asked where to sign in.
        case fedAuthInfo
        /// A Federated Authentication Token message’s token.
        case fedAuthToken(String)
        /// PRELOGIN’s instance name, when it had one.
        case preloginInstance(String)
    }

    /// What a LOGIN7 said.
    struct Login: Sendable, Hashable {
        var user: String
        var password: String
        var database: String
        var applicationName: String
        var serverName: String
        var packetSize: Int
        var tdsVersion: UInt32
        var readOnlyIntent: Bool
        /// The feature extension IDs asked for.
        var features: [UInt8]
        /// Windows or Kerberos: SSPI instead of a user name and password.
        var integratedSecurity = false
        var sspi: [UInt8] = []
        /// The new password, when the sign-in changes it.
        var newPassword: String?
        /// FEDAUTH’s library (1: an access token, 2: FEDAUTHINFO first), its echo bit and its token.
        var fedAuthLibrary: UInt8?
        var fedAuthEcho = false
        var fedAuthToken: String?
    }

    let port: UInt16
    let settings: Settings
    /// The fixture’s certificate (PEM), for a profile to pin.
    let certificatePEM: String?
    private let listener: NWListener
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var events: [Event] = []
        var requests: [Request] = []
        var sessions: [Int: ScriptedTDSSession] = [:]
        var nextSessionID = 51
        var isStopped = false
        var loginFailures: [(number: Int, message: String)] = []
        /// The login’s password since a sign-in changed it.
        var changedPassword: String?
    }

    private init(listener: NWListener, port: UInt16, settings: Settings, certificatePEM: String?) {
        self.listener = listener
        self.port = port
        self.settings = settings
        self.certificatePEM = certificatePEM
        state.withLock { $0.loginFailures = settings.loginFailures }
    }

    /// The next queued refusal, if any is left.
    func nextLoginFailure() -> (number: Int, message: String)? {
        state.withLock { state in state.loginFailures.isEmpty ? nil : state.loginFailures.removeFirst() }
    }

    /// The login’s password now: the settings’, or the one a sign-in changed it to.
    var currentPassword: String? { state.withLock { $0.changedPassword } ?? settings.password }

    func changePassword(to password: String) {
        state.withLock { $0.changedPassword = password }
    }

    /// A server listening on a free port of 127.0.0.1.
    static func start(_ configure: (inout Settings) -> Void = { _ in }) async throws -> ScriptedTDSServer {
        var settings = Settings()
        configure(&settings)
        let parameters: NWParameters
        var certificatePEM: String?
        if settings.strict || settings.encrypts {
            let identity = try ClientIdentity(pkcs12: try PGTestTLS.data(settings.tlsIdentity.name + ".p12", subdirectory: settings.tlsIdentity.folder),
                                              password: PGTestTLS.password).identity
            var reference: SecCertificate?
            SecIdentityCopyCertificate(identity, &reference)
            if let reference {
                let der = SecCertificateCopyData(reference) as Data
                certificatePEM = "-----BEGIN CERTIFICATE-----\n" + der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
                    + "\n-----END CERTIFICATE-----\n"
            }
            let tls = NWProtocolTLS.Options()
            let security = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
            if let maximum = settings.tlsMaximumVersion { sec_protocol_options_set_max_tls_protocol_version(security, maximum) }
            if let secIdentity = sec_identity_create(identity) { sec_protocol_options_set_local_identity(security, secIdentity) }
            sec_protocol_options_set_tls_resumption_enabled(security, true)
            sec_protocol_options_set_tls_tickets_enabled(security, true)
            if settings.strict {
                sec_protocol_options_add_tls_application_protocol(security, "tds/8.0")
                parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
            } else {
                parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
                let framer = NWProtocolFramer.Options(definition: ScriptedTDSEncryptionFramer.definition)
                framer[ScriptedTDSEncryptionFramer.tlsKey] = ScriptedTLSOptionsBox(options: tls)
                parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
            }
        } else {
            parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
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
            listener.start(queue: DispatchQueue(label: "ScriptedTDSServer.listener"))
        }
        let server = ScriptedTDSServer(listener: listener, port: port, settings: settings, certificatePEM: certificatePEM)
        listener.newConnectionHandler = { [weak server] connection in
            guard let server else { return connection.cancel() }
            server.accept(connection)
        }
        return server
    }

    /// A profile for this server, opening `database` (the login’s default when empty), with Optional encryption (or
    /// Strict, pinning the fixture’s certificate, for a strict server) and a generous connect timeout for a busy Mac.
    func profile(database: String = "", _ configure: (inout SQLServerProfile) -> Void = { _ in }) -> SQLServerProfile {
        var profile = SQLServerProfile(name: "Scripted", host: "127.0.0.1", port: Int(port), database: database, authentication: .sqlLogin(user: settings.user))
        if settings.strict {
            profile.encryption = .strict
            profile.serverCertificate = certificatePEM.map { CACertificate(fileName: "server.pem", pem: $0) }
        } else {
            profile.encryption = .optional
        }
        profile.connectTimeoutSeconds = 30
        configure(&profile)
        return profile
    }

    /// The login’s password.
    var secrets: ConnectionSecrets { ConnectionSecrets(password: settings.password ?? "any") }

    func stop() {
        let sessions = state.withLock { state -> [ScriptedTDSSession] in
            state.isStopped = true
            return Array(state.sessions.values)
        }
        listener.cancel()
        for session in sessions { session.close() }
    }

    /// Ends every connection at once, as a crashed server would.
    func dropConnections() {
        let sessions = state.withLock { Array($0.sessions.values) }
        for session in sessions { session.close() }
    }

    var events: [Event] { state.withLock { $0.events } }
    /// The script’s requests, in order.
    var requests: [Request] { state.withLock { $0.requests } }
    /// Every SQL batch received, the client’s own included.
    var batches: [String] { events.compactMap { if case .batch(let sql) = $0 { sql } else { nil } } }
    /// Every LOGIN7 received.
    var logins: [Login] { events.compactMap { if case .login(let login) = $0 { login } else { nil } } }
    /// What the server read in each NTLM AUTHENTICATE.
    var ntlmChecks: [(targetName: String?, hadMIC: Bool, hadChannelBindings: Bool, verified: Bool)] {
        events.compactMap { if case .ntlm(let name, let mic, let bindings, let verified) = $0 { (name, mic, bindings, verified) } else { nil } }
    }
    /// Connections open now.
    var openSessions: Int { state.withLock { $0.sessions.count } }

    func record(_ event: Event) {
        state.withLock { $0.events.append(event) }
    }

    func record(_ request: Request) {
        state.withLock { $0.requests.append(request) }
    }

    private func accept(_ connection: NWConnection) {
        let id = state.withLock { state -> Int in
            state.nextSessionID += 1
            return state.nextSessionID
        }
        let session = ScriptedTDSSession(server: self, connection: connection, id: id)
        let stopped = state.withLock { state -> Bool in
            guard !state.isStopped else { return true }
            state.sessions[id] = session
            return false
        }
        guard !stopped else { return connection.cancel() }
        session.start()
    }

    func ended(_ id: Int) {
        state.withLock { _ = $0.sessions.removeValue(forKey: id) }
    }
}

/// A scripted server’s half of TDS 7.x’s encryption, below TLS: it answers PRELOGIN that it encrypts, adds TLS above itself,
/// and carries the handshake in PRELOGIN packets until the client’s first application data (LOGIN7), which travels bare.
final class ScriptedTDSEncryptionFramer: NWProtocolFramerImplementation {
    static let label = "Scripted TDS encryption"
    static let definition = NWProtocolFramer.Definition(implementation: ScriptedTDSEncryptionFramer.self)
    static let tlsKey = "tls"

    private enum Phase {
        case answering
        case handshaking
        case settled
    }

    private var phase = Phase.answering

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while phase != .settled {
            var header: [UInt8] = []
            _ = framer.parseInput(minimumIncompleteLength: 8, maximumLength: 8) { buffer, _ in
                if let buffer, buffer.count >= 8 { header = Array(buffer.prefix(8)) }
                return 0
            }
            guard header.count == 8 else { return 8 }
            if header[0] == 0x17 {
                settle(framer)
                return 0
            }
            let length = Int(header[2]) << 8 | Int(header[3])
            guard length >= 8 else {
                framer.markFailed(error: .posix(.EPROTO))
                return 0
            }
            var payload: [UInt8]?
            _ = framer.parseInput(minimumIncompleteLength: length, maximumLength: length) { buffer, _ in
                guard let buffer, buffer.count >= length else { return 0 }
                payload = Array(buffer[8..<length])
                return length
            }
            guard let payload else { return length }
            if phase == .handshaking {
                framer.deliverInput(data: Data(payload), message: NWProtocolFramer.Message(instance: framer), isComplete: false)
                continue
            }
            write(ScriptedTDSSession.preloginAnswer(.on), type: TDSPacketType.tabularResult, framer)
            phase = .handshaking
            if let tls = framer.options[Self.tlsKey] as? ScriptedTLSOptionsBox {
                try? framer.prependApplicationProtocol(options: tls.options)
            }
            framer.markReady()
            return 0
        }
        return 0
    }

    /// Hands on what came with the first application data, then passes everything through.
    private func settle(_ framer: NWProtocolFramer.Instance) {
        phase = .settled
        var pending = Data()
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1 << 16) { buffer, _ in
            guard let buffer else { return 0 }
            pending = Data(buffer)
            return buffer.count
        }
        framer.deliverInput(data: pending, message: NWProtocolFramer.Message(instance: framer), isComplete: false)
        framer.passThroughInput()
        framer.passThroughOutput()
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        guard phase == .handshaking else {
            try? framer.writeOutputNoCopy(length: messageLength)
            return
        }
        var bytes: [UInt8] = []
        _ = framer.parseOutput(minimumIncompleteLength: messageLength, maximumLength: messageLength) { buffer, _ in
            if let buffer { bytes = Array(buffer) }
            return buffer?.count ?? 0
        }
        write(bytes, type: TDSPacketType.prelogin, framer)
    }

    private func write(_ payload: [UInt8], type: TDSPacketType, _ framer: NWProtocolFramer.Instance) {
        for packet in TDSPackets.split(payload, type: type, size: 4_096) { framer.writeOutput(data: Data(packet)) }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

/// One client connection to the scripted server.
///
/// `@unchecked Sendable`: its mutable state is behind `lock`.
final class ScriptedTDSSession: @unchecked Sendable {
    private weak var server: ScriptedTDSServer?
    private let connection: NWConnection
    private let id: Int
    private let queue = DispatchQueue(label: "ScriptedTDSSession")
    private let lock = NSLock()
    private var database = "master"
    private var loginDatabase = "master"
    private var transaction: UInt64 = 0
    private var nextTransaction: UInt64 = 0x1000
    private var isResponding = false
    private var attentionPending = false
    private var interruption: CheckedContinuation<Void, Never>?
    private var messages: AsyncStream<(type: UInt8, status: UInt8, payload: [UInt8])>.Continuation?
    /// A sign-in waiting for its next leg.
    private var pending: PendingSignIn?

    private enum PendingSignIn {
        case ntlm(login: ScriptedTDSServer.Login, negotiate: [UInt8], challenge: [UInt8])
        case kerberos(login: ScriptedTDSServer.Login, answer: [UInt8])
        case fedAuth(login: ScriptedTDSServer.Login)
    }

    init(server: ScriptedTDSServer, connection: NWConnection, id: Int) {
        self.server = server
        self.connection = connection
        self.id = id
    }

    func start() {
        connection.start(queue: queue)
        let (stream, continuation) = AsyncStream<(type: UInt8, status: UInt8, payload: [UInt8])>.makeStream()
        lock.withLock { messages = continuation }
        Task { await self.readPackets() }
        Task { await self.execute(stream) }
    }

    func close() {
        connection.forceCancel()
        lock.withLock { messages }?.finish()
        interrupt()
    }

    // MARK: Reading

    private func receive() async -> [UInt8]? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: [UInt8](data))
                } else if error != nil || isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// Reads packets into whole messages; an attention is handled at once, so it can stop a request being answered.
    private func readPackets() async {
        var buffer: [UInt8] = []
        var payload: [UInt8] = []
        var type: UInt8 = 0
        while let bytes = await receive() {
            buffer += bytes
            while buffer.count >= 8 {
                let length = Int(buffer[2]) << 8 | Int(buffer[3])
                guard length >= 8, buffer.count >= length else { break }
                let status = buffer[1]
                if payload.isEmpty { type = buffer[0] }
                payload += buffer[8..<length]
                buffer.removeFirst(length)
                guard status & 0x01 != 0 else { continue }
                if type == TDSPacketType.attention.rawValue {
                    attention()
                } else {
                    lock.withLock { messages }?.yield((type, status, payload))
                }
                payload = []
            }
        }
        close()
        server?.ended(id)
    }

    private func attention() {
        server?.record(.attention)
        let answersNow = lock.withLock { () -> Bool in
            if isResponding {
                attentionPending = true
                return false
            }
            return true
        }
        if answersNow {
            // The request had already been answered: the acknowledgement is a response of its own.
            send(done(status: 0x0020))
        } else {
            interrupt()
        }
    }

    private func interrupt() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { interruption = nil }
            return interruption
        }
        waiting?.resume()
    }

    // MARK: Executing

    private func execute(_ stream: AsyncStream<(type: UInt8, status: UInt8, payload: [UInt8])>) async {
        for await message in stream {
            if message.status & 0x02 != 0 {
                server?.record(.ignored)
                send(done(status: 0x0002))
                continue
            }
            switch message.type {
            case TDSPacketType.prelogin.rawValue: prelogin(message.payload)
            case TDSPacketType.login7.rawValue: login(message.payload)
            case TDSPacketType.sqlBatch.rawValue: await batch(message.payload, reset: message.status & 0x08 != 0)
            case TDSPacketType.rpc.rawValue: await rpc(message.payload, reset: message.status & 0x08 != 0)
            case TDSPacketType.bulkLoad.rawValue: await bulkLoad(message.payload)
            case TDSPacketType.sspi.rawValue: sspiMessage(message.payload)
            case TDSPacketType.federatedAuthenticationToken.rawValue: fedAuthTokenMessage(message.payload)
            default: close()
            }
        }
    }

    private func prelogin(_ payload: [UInt8]) {
        let encryption = (try? TDSPreloginRequestReader.encryption(payload)) ?? 0
        server?.record(.prelogin(encryption: encryption))
        let instance = TDSPreloginRequestReader.instance(payload)
        if !instance.isEmpty { server?.record(.preloginInstance(instance)) }
        // Without TLS (unless the connection is strict, already encrypted): NOT_SUP.
        var extra: [(UInt8, [UInt8])] = []
        if !instance.isEmpty {
            let matches = server?.settings.instanceName.map { $0.caseInsensitiveCompare(instance) == .orderedSame } ?? false
            extra.append((0x02, [matches ? 0 : 1]))
        }
        if server?.settings.entra?.requiresEcho == true { extra.append((0x06, [1])) }
        send(Self.preloginAnswer(.notSupported, extra))
    }

    /// PRELOGIN’s answer: the version, what it says about encryption, and any options more.
    static func preloginAnswer(_ encryption: TDSPrelogin.Encryption, _ extra: [(UInt8, [UInt8])] = []) -> [UInt8] {
        let options: [(UInt8, [UInt8])] = [(0x00, [16, 0, 0x10, 0x27, 0, 0]), (0x01, [encryption.rawValue])] + extra
        var writer = TDSWriter()
        var offset = options.count * 5 + 1
        for (token, data) in options {
            writer.uint8(token)
            writer.uint16BE(UInt16(offset))
            writer.uint16BE(UInt16(data.count))
            offset += data.count
        }
        writer.uint8(0xFF)
        for (_, data) in options { writer.raw(data) }
        return writer.bytes
    }

    private func login(_ payload: [UInt8]) {
        guard let server, let login = TDSLoginReader.read(payload) else { return close() }
        server.record(.login(login))
        let settings = server.settings
        if let failure = settings.loginError ?? settings.loginRefusal() ?? server.nextLoginFailure() {
            return refuse(failure.number, failure.message)
        }
        if login.integratedSecurity {
            if settings.windowsAccount != nil, login.sspi.starts(with: NTLM.signature) {
                let challenge = TDSNTLMTests.challenge(flags: 0xE289_8215, timestamp: NTLM.fileTime(Date()))
                lock.withLock { pending = .ntlm(login: login, negotiate: login.sspi, challenge: challenge) }
                return send(sspiToken(challenge))
            }
            if let kerberos = settings.kerberos, login.sspi == kerberos.expectedToken(server.port) {
                guard let reply = kerberos.replyToken else { return accept(login) }
                if let answer = kerberos.expectedAnswer {
                    lock.withLock { pending = .kerberos(login: login, answer: answer) }
                    return send(sspiToken(reply))
                }
                send(sspiToken(reply))
                return accept(login)
            }
            return refuse(18456, "Login failed for user ''.")
        }
        if let library = login.fedAuthLibrary {
            guard let entra = settings.entra else { return refuse(18456, "Login failed for user '<token-identified principal>'.") }
            // A FEDAUTH whose echo doesn't match PRELOGIN's FEDAUTHREQUIRED ends the connection (MS-TDS 3.3.5.5).
            guard login.fedAuthEcho == entra.requiresEcho else { return close() }
            if library == 2 {
                lock.withLock { pending = .fedAuth(login: login) }
                server.record(.fedAuthInfo)
                return send(fedAuthInfo(entra))
            }
            guard let token = login.fedAuthToken, entra.acceptedTokens.contains(token) else {
                return refuse(18456, "Login failed for user '<token-identified principal>'.")
            }
            return accept(login)
        }
        guard login.user == settings.user, server.currentPassword.map({ $0 == login.password }) ?? true else {
            return refuse(18456, "Login failed for user '\(login.user)'.")
        }
        if let newPassword = login.newPassword {
            if let error = settings.newPasswordError {
                return refuse(error, "Login failed for user '\(login.user)'. Reason: Password change failed.")
            }
            server.changePassword(to: newPassword)
        } else if settings.passwordExpired, server.currentPassword == settings.password {
            return refuse(18487, "Login failed for user '\(login.user)'. Reason: The password of the account has expired.")
        }
        accept(login)
    }

    /// NTLM’s AUTHENTICATE or Kerberos’s answer.
    private func sspiMessage(_ payload: [UInt8]) {
        server?.record(.sspi(payload))
        let waiting = lock.withLock { () -> PendingSignIn? in
            defer { pending = nil }
            return pending
        }
        switch waiting {
        case .ntlm(let login, let negotiate, let challenge)?:
            guard let account = server?.settings.windowsAccount else { return close() }
            let check = ScriptedNTLMCheck.verify(payload, negotiate: negotiate, challenge: challenge, account: account)
            server?.record(.ntlm(targetName: check.targetName, hadMIC: check.hadMIC, hadChannelBindings: check.hadChannelBindings, verified: check.verified))
            if check.verified { accept(login) } else { refuse(18456, "Login failed for user '\(account.domain)\\\(account.user)'.") }
        case .kerberos(let login, let answer)?:
            if payload == answer { accept(login) } else { refuse(18456, "Login failed for user ''.") }
        default:
            close()
        }
    }

    /// The access token after FEDAUTHINFO.
    private func fedAuthTokenMessage(_ payload: [UInt8]) {
        guard payload.count >= 8, case .fedAuth(let login)? = lock.withLock({ pending }) else { return close() }
        lock.withLock { pending = nil }
        let length = Int(payload[4]) | Int(payload[5]) << 8 | Int(payload[6]) << 16 | Int(payload[7]) << 24
        let token = TDSWireText.utf16(payload[8..<min(8 + length, payload.count)])
        server?.record(.fedAuthToken(token))
        if server?.settings.entra?.acceptedTokens.contains(token) == true { accept(login) } else { refuse(18456, "Login failed for user '<token-identified principal>'.") }
    }

    /// Refuses the sign-in with `number` and ends the connection as a server does, closing its side after the refusal: the
    /// client reads the refusal before the close however busy the Mac is, where a close at a set time could throw away a
    /// refusal not yet sent.
    private func refuse(_ number: Int, _ text: String) {
        var writer = TDSWriter()
        writer.raw(message(text, number: number, level: 14, state: 1, isError: true))
        writer.raw(done(status: 0x0002))
        send(writer.bytes)
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    }

    /// The login response for an accepted sign-in.
    private func accept(_ login: ScriptedTDSServer.Login) {
        guard let settings = server?.settings else { return close() }
        let database = login.database.isEmpty ? settings.defaultDatabase : login.database
        lock.withLock {
            self.database = database
            loginDatabase = database
        }
        var writer = TDSWriter()
        writer.raw(environment(type: 1, new: database, old: "master"))
        writer.raw(message("Changed database context to '\(database)'.", number: 5701, level: 0, state: 2, isError: false))
        writer.raw(collationChange(settings.collation))
        writer.raw(environment(type: 2, new: "us_english", old: ""))
        if let partner = settings.mirroringPartner { writer.raw(environment(type: 13, new: partner, old: "")) }
        writer.raw(loginAck(version: login.tdsVersion == TDSLogin.tds80 ? TDSLogin.tds80 : TDSLogin.tds74, product: settings.productVersion))
        writer.raw(environment(type: 4, new: String(min(max(login.packetSize, 512), 32_767)), old: "4096"))
        if let routing = settings.routing ?? (settings.routesToItself ? ("127.0.0.1", Int(server?.port ?? 0)) : nil) {
            writer.raw(routingChange(host: routing.host, port: routing.port))
        }
        let acknowledged = login.features.filter { $0 == 0x0A || $0 == 0x02 }
        if !acknowledged.isEmpty {
            writer.uint8(0xAE)
            for feature in acknowledged {
                writer.uint8(feature)
                if feature == 0x0A {
                    writer.uint32(1)
                    writer.uint8(1)
                } else {
                    writer.uint32(0)
                }
            }
            writer.uint8(0xFF)
        }
        writer.raw(done(status: 0))
        send(writer.bytes)
    }

    private func sspiToken(_ token: [UInt8]) -> [UInt8] {
        var writer = TDSWriter()
        writer.uint8(0xED)
        writer.uint16(UInt16(token.count))
        writer.raw(token)
        return writer.bytes
    }

    private func fedAuthInfo(_ entra: ScriptedTDSServer.EntraScript) -> [UInt8] {
        let sts = TDSWireText.utf16Bytes(entra.stsURL)
        let spn = TDSWireText.utf16Bytes(entra.spn)
        var body = TDSWriter()
        body.uint32(2)
        let dataStart = 4 + 2 * 9
        body.uint8(0x02)
        body.uint32(UInt32(spn.count))
        body.uint32(UInt32(dataStart))
        body.uint8(0x01)
        body.uint32(UInt32(sts.count))
        body.uint32(UInt32(dataStart + spn.count))
        body.raw(spn)
        body.raw(sts)
        var writer = TDSWriter()
        writer.uint8(0xEE)
        writer.uint32(UInt32(body.count))
        writer.raw(body.bytes)
        return writer.bytes
    }

    private func routingChange(host: String, port: Int) -> [UInt8] {
        var value = TDSWriter()
        value.uint8(0)
        value.uint16(UInt16(port))
        value.usVarchar(host)
        var body = TDSWriter()
        body.uint8(20)
        body.uint16(UInt16(value.count))
        body.raw(value.bytes)
        body.uint16(0)
        var writer = TDSWriter()
        writer.uint8(0xE3)
        writer.uint16(UInt16(body.count))
        writer.raw(body.bytes)
        return writer.bytes
    }

    // MARK: Requests

    private func batch(_ payload: [UInt8], reset: Bool) async {
        let (descriptor, bodyStart) = Self.allHeaders(payload)
        let sql = TDSWireText.utf16(payload[bodyStart...])
        server?.record(.batch(sql))
        var writer = TDSWriter()
        if reset { writer.raw(resetSession()) }
        if sql.hasPrefix("SET ROWCOUNT 0") {
            writer.raw(done(status: 0))
            return send(writer.bytes)
        }
        if sql.contains("SERVERPROPERTY('ServerName')") {
            writer.raw(serverInfo())
            writer.raw(done(status: 0))
            return send(writer.bytes)
        }
        if sql.contains("FROM sys.databases AS d") {
            writer.raw(databaseList())
            writer.raw(done(status: 0))
            return send(writer.bytes)
        }
        let request = ScriptedTDSServer.Request(kind: .batch, sql: sql, procedure: "", parameters: [], database: currentDatabase, transaction: descriptor)
        await answer(request, prefix: writer.bytes, endsWithProcedure: false)
    }

    private func rpc(_ payload: [UInt8], reset: Bool) async {
        guard let call = await TDSRPCReader.read(payload, collation: server?.settings.collation) else { return close() }
        server?.record(.rpc(call.procedure))
        var writer = TDSWriter()
        if reset { writer.raw(resetSession()) }
        let request: ScriptedTDSServer.Request
        if call.procedure == "sp_executesql", call.parameters.count >= 2 {
            request = ScriptedTDSServer.Request(kind: .executeSQL, sql: call.parameters[0].value ?? "", procedure: "", parameters: Array(call.parameters.dropFirst(2)),
                                               database: currentDatabase, transaction: call.transaction)
        } else {
            request = ScriptedTDSServer.Request(kind: .procedure, sql: "", procedure: call.procedure, parameters: call.parameters, database: currentDatabase,
                                               transaction: call.transaction)
        }
        await answer(request, prefix: writer.bytes, endsWithProcedure: true)
    }

    private func bulkLoad(_ payload: [UInt8]) async {
        let reader = TDSTokenReader(source: { TDSPacket(type: 7, status: .endOfMessage, sessionID: 0, payload: payload) })
        reader.beginMessage()
        var rows: [[String?]] = []
        var columns: [TDSColumn] = []
        do {
            while let token = try await reader.nextToken() {
                switch token {
                case .columnMetadata(let described): columns = described
                case .row(let values):
                    rows.append(zip(values, columns).map { value, column in (try? SQLServerValueCodec.text(of: value, type: column.type, limit: nil))?.text ?? nil })
                default: break
                }
            }
        } catch {
            var writer = TDSWriter()
            writer.raw(message("The incoming tabular data stream (TDS) protocol stream is incorrect.", number: 4002, level: 16, state: 1, isError: true))
            writer.raw(done(status: 0x0002))
            return send(writer.bytes)
        }
        server?.record(.bulkLoad(rows: rows))
        send(done(status: 0x0010, command: 0xF0, count: UInt64(rows.count)))
    }

    private var currentDatabase: String { lock.withLock { database } }

    /// The script’s replies, then the final DONE (or RETURNSTATUS and DONEPROC); an attention stops the rest.
    private func answer(_ request: ScriptedTDSServer.Request, prefix: [UInt8], endsWithProcedure: Bool) async {
        guard let server else { return }
        server.record(request)
        lock.withLock { isResponding = true }
        let replies = await server.settings.respond(request)
        var writer = TDSWriter()
        writer.raw(prefix)
        var stopped = false
        var returnedStatus = false
        for reply in replies {
            if lock.withLock({ attentionPending }) {
                stopped = true
                break
            }
            switch reply {
            case .rows(let columns, let rows):
                writer.raw(resultSet(columns, rows))
            case .count(let count):
                writer.raw(done(status: 0x0011, command: 0xC3, count: UInt64(count), kind: endsWithProcedure ? 0xFF : 0xFD))
            case .message(let text, let number, let line):
                writer.raw(message(text, number: number, level: 0, state: 1, isError: false, line: line))
            case .error(let text, let number, let level, let state, let line):
                writer.raw(message(text, number: number, level: level, state: state, isError: true, line: line))
                writer.raw(done(status: 0x0003, kind: endsWithProcedure ? 0xFF : 0xFD))
            case .useDatabase(let name):
                let old = lock.withLock { () -> String in
                    defer { database = name }
                    return database
                }
                writer.raw(environment(type: 1, new: name, old: old))
                writer.raw(message("Changed database context to '\(name)'.", number: 5701, level: 0, state: 1, isError: false))
            case .beginTransaction:
                let descriptor = lock.withLock { () -> UInt64 in
                    nextTransaction += 1
                    transaction = nextTransaction
                    return transaction
                }
                writer.raw(transactionChange(type: 8, descriptor: descriptor))
            case .commitTransaction, .rollbackTransaction:
                let descriptor = lock.withLock { () -> UInt64 in
                    defer { transaction = 0 }
                    return transaction
                }
                if case .commitTransaction = reply {
                    writer.raw(transactionChange(type: 9, descriptor: descriptor))
                } else {
                    writer.raw(transactionChange(type: 10, descriptor: descriptor))
                }
            case .returnStatus(let status):
                writer.uint8(0x79)
                writer.int32(Int32(status))
                returnedStatus = true
            case .outputParameter(let name, let value, let typeName):
                writer.raw(returnValue(name: name, value: value, typeName: typeName))
            case .delay(let duration):
                // What's written so far goes out first, as a server streams it.
                sendPartial(writer.bytes)
                writer = TDSWriter()
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let interrupted = lock.withLock { () -> Bool in
                        if attentionPending { return true }
                        interruption = continuation
                        return false
                    }
                    if interrupted {
                        continuation.resume()
                        return
                    }
                    queue.asyncAfter(deadline: .now() + duration.inSeconds) { [weak self] in self?.interrupt() }
                }
            case .done:
                writer.raw(done(status: 0x0001, kind: endsWithProcedure ? 0xFF : 0xFD))
            }
        }
        if lock.withLock({ attentionPending }) { stopped = true }
        if stopped {
            // The statement interrupted, then the acknowledgement.
            writer.raw(done(status: 0x0003))
            writer.raw(done(status: 0x0020))
        } else if endsWithProcedure {
            // One status for the procedure: the script's, else 0 (sp_executesql's own).
            if !returnedStatus {
                writer.uint8(0x79)
                writer.int32(0)
            }
            writer.raw(done(status: 0, kind: 0xFE))
        } else {
            writer.raw(done(status: 0))
        }
        lock.withLock {
            isResponding = false
            attentionPending = false
        }
        send(writer.bytes)
    }

    /// RESETCONNECTION: the session as it was after signing in.
    private func resetSession() -> [UInt8] {
        server?.record(.reset)
        let (old, login) = lock.withLock { () -> (String, String) in
            defer {
                database = loginDatabase
                transaction = 0
            }
            return (database, loginDatabase)
        }
        var writer = TDSWriter()
        writer.raw([0xE3, 3, 0, 18, 0, 0])
        // Scalar by scalar: a database whose name differs only in how an accent is written is another one.
        if !ScalarName.same(old, login) { writer.raw(environment(type: 1, new: login, old: old)) }
        return writer.bytes
    }

    // MARK: Tokens

    private func resultSet(_ columns: [ScriptedTDSServer.Column], _ rows: [[String?]]) -> [UInt8] {
        let collation = server?.settings.collation
        let types = columns.map { column -> TDSTypeInfo in
            var type = TDSTypeInfo(sqlTypeName: column.typeName, collation: collation) ?? .nvarchar(100, collation: collation)
            if type.type.hasCollation, type.collation == nil { type.collation = collation }
            return type
        }
        var writer = TDSWriter()
        writer.uint8(0x81)
        writer.uint16(UInt16(columns.count))
        for (column, type) in zip(columns, types) {
            writer.uint32(0)
            writer.uint16(0x0009)
            writer.raw(type.sendable(for: .parameter).typeInfoBytes(defaultCollation: collation))
            writer.bVarchar(column.name)
        }
        for row in rows {
            writer.uint8(0xD1)
            for (index, type) in types.enumerated() {
                let text = index < row.count ? row[index] : nil
                writer.raw((try? SQLServerValueCodec.encode(text, as: type, for: .parameter)) ?? SQLServerValueCodec.encodeNull(as: type))
            }
        }
        writer.raw(done(status: 0x0011, command: 0xC1, count: UInt64(rows.count)))
        return writer.bytes
    }

    private func serverInfo() -> [UInt8] {
        guard let settings = server?.settings else { return [] }
        let columns = ["server_name", "instance_name", "product_version", "product_level", "update_level", "edition", "engine_edition", "collation",
                       "login", "default_database", "host_platform"].map { ScriptedTDSServer.Column($0, $0 == "engine_edition" ? "int" : "nvarchar(256)") }
        return resultSet(columns, [[settings.serverName, nil, settings.productVersion, "RTM", nil, settings.edition, String(settings.engineEdition),
                                    settings.collationName, settings.user, settings.defaultDatabase, settings.hostPlatform]])
    }

    private func databaseList() -> [UInt8] {
        guard let settings = server?.settings else { return [] }
        let columns = [ScriptedTDSServer.Column("name", "nvarchar(128)"), ScriptedTDSServer.Column("owner", "nvarchar(128)"),
                       ScriptedTDSServer.Column("is_system", "int"), ScriptedTDSServer.Column("allows_connections", "int"),
                       ScriptedTDSServer.Column("state", "nvarchar(60)"), ScriptedTDSServer.Column("size_bytes", "bigint")]
        let system: Set<String> = ["master", "tempdb", "model", "msdb"]
        return resultSet(columns, settings.databases.sorted().map { [$0, "sa", system.contains($0) ? "1" : "0", "1", "ONLINE", "8388608"] })
    }

    private func done(status: UInt16, command: UInt16 = 0, count: UInt64 = 0, kind: UInt8 = 0xFD) -> [UInt8] {
        var writer = TDSWriter()
        writer.uint8(kind)
        writer.uint16(status)
        writer.uint16(command)
        writer.uint64(count)
        return writer.bytes
    }

    private func message(_ text: String, number: Int, level: Int, state: Int, isError: Bool, line: Int = 1) -> [UInt8] {
        var body = TDSWriter()
        body.int32(Int32(number))
        body.uint8(UInt8(state))
        body.uint8(UInt8(level))
        body.usVarchar(text)
        body.bVarchar(server?.settings.serverName ?? "")
        body.bVarchar("")
        body.int32(Int32(line))
        var writer = TDSWriter()
        writer.uint8(isError ? 0xAA : 0xAB)
        writer.uint16(UInt16(body.count))
        writer.raw(body.bytes)
        return writer.bytes
    }

    private func environment(type: UInt8, new: String, old: String) -> [UInt8] {
        var body = TDSWriter()
        body.uint8(type)
        body.bVarchar(new)
        body.bVarchar(old)
        var writer = TDSWriter()
        writer.uint8(0xE3)
        writer.uint16(UInt16(body.count))
        writer.raw(body.bytes)
        return writer.bytes
    }

    private func collationChange(_ collation: SQLServerCollation) -> [UInt8] {
        var body = TDSWriter()
        body.uint8(7)
        body.bVarbyte(collation.bytes)
        body.uint8(0)
        var writer = TDSWriter()
        writer.uint8(0xE3)
        writer.uint16(UInt16(body.count))
        writer.raw(body.bytes)
        return writer.bytes
    }

    private func transactionChange(type: UInt8, descriptor: UInt64) -> [UInt8] {
        var body = TDSWriter()
        body.uint8(type)
        var value = TDSWriter()
        value.uint64(descriptor)
        if type == 8 {
            body.bVarbyte(value.bytes)
            body.uint8(0)
        } else {
            body.uint8(0)
            body.bVarbyte(value.bytes)
        }
        var writer = TDSWriter()
        writer.uint8(0xE3)
        writer.uint16(UInt16(body.count))
        writer.raw(body.bytes)
        return writer.bytes
    }

    private func loginAck(version: UInt32, product: String) -> [UInt8] {
        let parts = product.split(separator: ".").compactMap { Int($0) }
        var body = TDSWriter()
        body.uint8(1)
        body.uint32BE(version)
        body.bVarchar("Microsoft SQL Server")
        body.uint8(UInt8(parts.first ?? 16))
        body.uint8(UInt8(parts.count > 1 ? parts[1] : 0))
        let build = parts.count > 2 ? parts[2] : 0
        body.uint8(UInt8(build >> 8 & 0xFF))
        body.uint8(UInt8(build & 0xFF))
        var writer = TDSWriter()
        writer.uint8(0xAD)
        writer.uint16(UInt16(body.count))
        writer.raw(body.bytes)
        return writer.bytes
    }

    private func returnValue(name: String, value: String?, typeName: String) -> [UInt8] {
        let collation = server?.settings.collation
        let type = TDSTypeInfo(sqlTypeName: typeName, collation: collation) ?? .nvarchar(4_000, collation: collation)
        var writer = TDSWriter()
        writer.uint8(0xAC)
        writer.uint16(0)
        writer.bVarchar(name)
        writer.uint8(1)
        writer.uint32(0)
        writer.uint16(0x0001)
        writer.raw(type.sendable(for: .parameter).typeInfoBytes(defaultCollation: collation))
        writer.raw((try? SQLServerValueCodec.encode(value, as: type, for: .parameter)) ?? SQLServerValueCodec.encodeNull(as: type))
        return writer.bytes
    }

    // MARK: Sending

    /// Bytes in packets of the scripted server’s size, the last ending the message.
    private func send(_ payload: [UInt8]) {
        sendPackets(payload, ends: true)
    }

    /// Part of a response, without ending the message.
    private func sendPartial(_ payload: [UInt8]) {
        guard !payload.isEmpty else { return }
        sendPackets(payload, ends: false)
    }

    private func sendPackets(_ payload: [UInt8], ends: Bool) {
        let room = 4_096 - 8
        var offset = 0
        repeat {
            let end = min(offset + room, payload.count)
            let last = end == payload.count
            let length = 8 + end - offset
            var packet: [UInt8] = [0x04, last && ends ? 0x01 : 0x00, UInt8(length >> 8), UInt8(length & 0xFF), UInt8(id >> 8), UInt8(id & 0xFF), 1, 0]
            packet += payload[offset..<end]
            connection.send(content: Data(packet), completion: .contentProcessed { _ in })
            offset = end
        } while offset < payload.count
    }

    /// ALL_HEADERS’ transaction descriptor, and where the request’s body starts.
    static func allHeaders(_ payload: [UInt8]) -> (descriptor: UInt64, bodyStart: Int) {
        guard payload.count >= 4 else { return (0, 0) }
        let total = Int(payload[0]) | Int(payload[1]) << 8 | Int(payload[2]) << 16 | Int(payload[3]) << 24
        var descriptor: UInt64 = 0
        if payload.count >= 18 {
            for index in 0..<8 { descriptor |= UInt64(payload[10 + index]) << UInt64(index * 8) }
        }
        return (descriptor, min(total, payload.count))
    }
}

// MARK: Reading what the client sends

/// The ENCRYPTION option of a PRELOGIN request.
enum TDSPreloginRequestReader {
    static func encryption(_ payload: [UInt8]) throws(TDSProtocolError) -> UInt8 {
        var reader = TDSByteReader(payload)
        while true {
            let token = try reader.uint8()
            if token == 0xFF { break }
            let offset = Int(try reader.uint16BE())
            let length = Int(try reader.uint16BE())
            if token == 0x01, length >= 1, offset < payload.count { return payload[offset] }
        }
        return 0
    }

    /// The INSTOPT option: the instance’s name, empty when there’s none.
    static func instance(_ payload: [UInt8]) -> String {
        var reader = TDSByteReader(payload)
        while let token = try? reader.uint8(), token != 0xFF {
            guard let offset = try? Int(reader.uint16BE()), let length = try? Int(reader.uint16BE()) else { return "" }
            if token == 0x02, offset + length <= payload.count {
                return String(decoding: payload[offset..<offset + length].prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        return ""
    }
}

/// The fields of a LOGIN7 message.
enum TDSLoginReader {
    static func read(_ payload: [UInt8]) -> ScriptedTDSServer.Login? {
        guard payload.count >= 0x5E else { return nil }
        var reader = TDSByteReader(payload)
        func text(at fieldOffset: Int, obfuscated: Bool = false) -> String {
            let offset = Int(payload[fieldOffset]) | Int(payload[fieldOffset + 1]) << 8
            let count = Int(payload[fieldOffset + 2]) | Int(payload[fieldOffset + 3]) << 8
            guard count > 0, offset + count * 2 <= payload.count else { return "" }
            var bytes = Array(payload[offset..<offset + count * 2])
            if obfuscated { bytes = bytes.map { byte in let plain = byte ^ 0xA5; return (plain << 4) | (plain >> 4) } }
            return TDSWireText.utf16(bytes)
        }
        guard (try? reader.skip(4)) != nil, let version = try? reader.uint32(), let packetSize = try? reader.uint32() else { return nil }
        let typeFlags = payload[0x1A]
        var features: [UInt8] = []
        if payload[0x1B] & 0x10 != 0 {
            let extensionOffset = Int(payload[0x38]) | Int(payload[0x39]) << 8
            if extensionOffset + 4 <= payload.count {
                var featureOffset = Int(payload[extensionOffset]) | Int(payload[extensionOffset + 1]) << 8 | Int(payload[extensionOffset + 2]) << 16
                while featureOffset < payload.count, payload[featureOffset] != 0xFF, featureOffset + 5 <= payload.count {
                    features.append(payload[featureOffset])
                    let length = Int(payload[featureOffset + 1]) | Int(payload[featureOffset + 2]) << 8 | Int(payload[featureOffset + 3]) << 16
                    featureOffset += 5 + length
                }
            }
        }
        var login = ScriptedTDSServer.Login(
            user: text(at: 0x28), password: text(at: 0x2C, obfuscated: true), database: text(at: 0x44), applicationName: text(at: 0x30),
            serverName: text(at: 0x34), packetSize: Int(packetSize), tdsVersion: version, readOnlyIntent: typeFlags & 0x20 != 0, features: features
        )
        login.integratedSecurity = payload[0x19] & 0x80 != 0
        let sspiOffset = Int(payload[0x4E]) | Int(payload[0x4F]) << 8
        let sspiLength = Int(payload[0x50]) | Int(payload[0x51]) << 8
        if sspiLength > 0, sspiOffset + sspiLength <= payload.count { login.sspi = Array(payload[sspiOffset..<sspiOffset + sspiLength]) }
        if payload[0x1B] & 0x01 != 0 { login.newPassword = text(at: 0x56, obfuscated: true) }
        if let fedAuth = featureData(payload, id: 0x02), let options = fedAuth.first {
            login.fedAuthLibrary = options >> 1
            login.fedAuthEcho = options & 1 == 1
            if options >> 1 == 1, fedAuth.count >= 5 {
                let length = Int(fedAuth[1]) | Int(fedAuth[2]) << 8 | Int(fedAuth[3]) << 16 | Int(fedAuth[4]) << 24
                login.fedAuthToken = TDSWireText.utf16(fedAuth[5..<min(5 + length, fedAuth.count)])
            }
        }
        return login
    }

    /// A feature extension’s data, by its ID.
    static func featureData(_ payload: [UInt8], id: UInt8) -> [UInt8]? {
        guard payload[0x1B] & 0x10 != 0 else { return nil }
        let extensionOffset = Int(payload[0x38]) | Int(payload[0x39]) << 8
        guard extensionOffset + 4 <= payload.count else { return nil }
        var offset = Int(payload[extensionOffset]) | Int(payload[extensionOffset + 1]) << 8 | Int(payload[extensionOffset + 2]) << 16
        while offset + 5 <= payload.count, payload[offset] != 0xFF {
            let length = Int(payload[offset + 1]) | Int(payload[offset + 2]) << 8 | Int(payload[offset + 3]) << 16
            if payload[offset] == id, offset + 5 + length <= payload.count { return Array(payload[offset + 5..<offset + 5 + length]) }
            offset += 5 + length
        }
        return nil
    }
}

/// A procedure call’s name and parameters.
enum TDSRPCReader {
    struct Call {
        var procedure: String
        var parameters: [ScriptedTDSServer.Parameter]
        var transaction: UInt64
    }

    static func read(_ payload: [UInt8], collation: SQLServerCollation?) async -> Call? {
        let (descriptor, bodyStart) = ScriptedTDSSession.allHeaders(payload)
        let body = Array(payload[bodyStart...])
        let reader = TDSTokenReader(source: { TDSPacket(type: 3, status: .endOfMessage, sessionID: 0, payload: body) })
        reader.beginMessage()
        do {
            let nameLength = try await reader.uint16()
            let procedure: String
            if nameLength == 0xFFFF {
                let id = try await reader.uint16()
                procedure = id == TDSRequests.executeSQLProcedureID ? "sp_executesql" : "procedure \(id)"
            } else {
                procedure = TDSWireText.utf16(try await reader.bytes(Int(nameLength) * 2))
            }
            _ = try await reader.uint16()
            var parameters: [ScriptedTDSServer.Parameter] = []
            while !reader.isMessageComplete {
                let name = TDSWireText.utf16(try await reader.bytes(Int(try await reader.uint8()) * 2))
                let status = try await reader.uint8()
                let type = try await reader.typeInfo()
                let value = try await reader.value(type, keep: nil)
                let text = try? SQLServerValueCodec.text(of: value, type: type, limit: nil).text
                parameters.append(ScriptedTDSServer.Parameter(name: name, value: text ?? nil, typeName: type.sqlTypeName, isOutput: status & 0x01 != 0))
            }
            return Call(procedure: procedure, parameters: parameters, transaction: descriptor)
        } catch {
            return nil
        }
    }
}

extension SQLServerValueCodec {
    /// A NULL of `type`, for a value the scripted server couldn’t write.
    static func encodeNull(as type: TDSTypeInfo) -> Data {
        (try? encode(nil, as: type, for: .parameter)) ?? Data([0])
    }
}

extension SQLServerConnector {
    /// A connector for scripted servers: a read-only check that refuses statements starting with a write verb stands
    /// in for the syntax layer’s, and pools are small and quick to close.
    static func scripted(readOnlyRefusal: (@Sendable (String) -> String?)? = nil) -> SQLServerConnector {
        var connector = SQLServerConnector(appVersion: "9.9.9")
        connector.readOnlyRefusal = readOnlyRefusal ?? SQLServerLive.simpleRefusal
        connector.poolSize = 2
        return connector
    }
}

/// The server’s side of NTLM, for the scripted server: checks an AUTHENTICATE message’s NTLMv2 proof with the account’s
/// password and, when it has one, its MIC over the three messages.
enum ScriptedNTLMCheck {
    static func verify(_ message: [UInt8], negotiate: [UInt8], challenge: [UInt8],
                       account: (user: String, domain: String, password: String)) -> (targetName: String?, hadMIC: Bool, hadChannelBindings: Bool, verified: Bool) {
        guard message.count >= 88, Array(message[0..<8]) == NTLM.signature, NTLM.uint32(message, at: 8) == 3 else { return (nil, false, false, false) }
        let fields = TDSNTLMTests.fields(message)
        let user = TDSWireText.utf16(fields.user)
        let domain = TDSWireText.utf16(fields.domain)
        guard fields.nt.count > 16 + 28, user.caseInsensitiveCompare(account.user) == .orderedSame,
              domain.caseInsensitiveCompare(account.domain) == .orderedSame else { return (nil, false, false, false) }
        let key = NTLM.ntowfv2(password: account.password, user: user, domain: domain)
        let proof = Array(fields.nt.prefix(16))
        let blob = Array(fields.nt.dropFirst(16))
        let pairs = (try? NTLM.avPairs(Array(blob[28...]))) ?? []
        let targetName = pairs.first { $0.id == NTLM.AVPair.targetName }.map { TDSWireText.utf16($0.value) }
        let hadMIC = pairs.first { $0.id == NTLM.AVPair.flags }.map { NTLM.uint32($0.value, at: 0) & 2 != 0 } ?? false
        let hadBindings = pairs.contains { $0.id == NTLM.AVPair.channelBindings }
        let serverChallenge = Array(challenge[24..<32])
        guard NTLM.hmacMD5(key: key, data: serverChallenge + blob) == proof else { return (targetName, hadMIC, hadBindings, false) }
        if hadMIC {
            var zeroed = message
            zeroed.replaceSubrange(72..<88, with: [UInt8](repeating: 0, count: 16))
            let sessionKey = NTLM.hmacMD5(key: key, data: proof)
            guard NTLM.hmacMD5(key: sessionKey, data: negotiate + challenge + zeroed) == Array(message[72..<88]) else {
                return (targetName, hadMIC, hadBindings, false)
            }
        }
        return (targetName, hadMIC, hadBindings, true)
    }
}

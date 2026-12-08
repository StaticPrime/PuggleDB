import CryptoKit
import Foundation
import Network
import os
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

// Shared by the Redshift stand-in front's suites.

/// A client of the stand-in's fronts that speaks the protocol message by message, independent of the Kit's Redshift
/// client, so a test sees exactly what a front sends. It answers each sign-in request (codes 3, 5, 13 and 14) with its
/// own arithmetic, and checks a front's TLS against a CA and the endpoint's name when asked to.
final class RedshiftStandInTestClient: Sendable {
    /// How to check a front's TLS.
    struct Verification: Sendable {
        var anchors: RedshiftStandInTestCertificates
        /// The endpoint's name, sent as SNI and required in the certificate.
        var serverName: String
    }

    /// What a front said during a sign-in that worked.
    struct Greeting: Sendable {
        /// Every request code it sent, in order (0 last).
        var requests: [Int32]
        /// The ParameterStatus messages, in order.
        var parameters: [Parameter]
        var processID: Int32
        var key: [UInt8]
        /// The ReadyForQuery status.
        var status: Character

        /// The value of the last ParameterStatus named `name`.
        func parameter(_ name: String) -> String? {
            parameters.last { $0.name == name }?.value
        }
    }

    struct Parameter: Sendable, Hashable, CustomStringConvertible {
        var name: String
        var value: String
        var description: String { "\(name)=\(value)" }
    }

    /// How a sign-in went: signed in, or refused with an error after the requests the front sent.
    enum SignIn: Sendable {
        case signedIn(Greeting)
        case refused(RedshiftStandInWireNotice, requests: [Int32])

        var greeting: Greeting? {
            if case .signedIn(let greeting) = self { greeting } else { nil }
        }

        var refusal: RedshiftStandInWireNotice? {
            if case .refused(let notice, _) = self { notice } else { nil }
        }

        var requests: [Int32] {
            switch self {
            case .signedIn(let greeting): greeting.requests
            case .refused(_, let requests): requests
            }
        }
    }

    /// What a client sends to sign in.
    struct Credentials: Sendable {
        var user: String?
        var password: String?
        /// An identity provider's token, for code 14.
        var token: String?
        /// Whether the token goes with a trailing NUL that its length counts, as one driver sends it.
        var tokenEndsWithNUL = false
        var database: String?
        /// More startup parameters, in order, after user and database.
        var parameters: [(String, String)] = []

        init(user: String?, password: String? = nil, token: String? = nil, database: String? = "dev", parameters: [(String, String)] = []) {
            self.user = user
            self.password = password
            self.token = token
            self.database = database
            self.parameters = parameters
        }
    }

    let stream: RedshiftStandInStream
    let usesTLS: Bool

    /// How long the client waits for a front at each step (connecting, TLS, each message): long enough for a machine
    /// running every live suite in one process, with dozens of sign-ins at once and a query log thousands of statements
    /// long, and short enough that a front that never answers fails the test well within its suite's time limit.
    static let patience: Double = 30

    private init(stream: RedshiftStandInStream, usesTLS: Bool) {
        self.stream = stream
        self.usesTLS = usesTLS
    }

    /// A connection to a front on 127.0.0.1. With `tls`, it sends an SSLRequest first and checks the front's
    /// certificate; without, it connects plain.
    static func connect(port: Int, tls: Verification? = nil) async throws -> RedshiftStandInTestClient {
        guard let tls else {
            let connection = try await RedshiftStandInNetwork.connect(host: "127.0.0.1", port: port, timeout: patience, label: "RedshiftStandInTestClient")
            return RedshiftStandInTestClient(stream: RedshiftStandInStream(connection), usesTLS: false)
        }
        let queue = DispatchQueue(label: "RedshiftStandInTestClient.tls")
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_tls_server_name(security, tls.serverName)
        let anchors = tls.anchors
        let serverName = tls.serverName
        sec_protocol_options_set_verify_block(security, { _, trustReference, complete in
            let trust = sec_trust_copy_ref(trustReference).takeRetainedValue()
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString))
            SecTrustSetAnchorCertificates(trust, anchors.certificates as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            var error: CFError?
            complete(SecTrustEvaluateWithError(trust, &error))
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        let framer = NWProtocolFramer.Options(definition: PGSSLRequestFramer.definition)
        framer[PGSSLRequestFramer.negotiationKey] = PGTLSNegotiation(tlsOptions: options, isRequired: true)
        parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw RedshiftStandInWireError("no port") }
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: LoopbackConnection.ownLocalPort(parameters))
        try await RedshiftStandInNetwork.start(connection, queue: queue, timeout: patience)
        guard connection.metadata(definition: NWProtocolTLS.definition) != nil else {
            connection.forceCancel()
            throw RedshiftStandInWireError("the front didn’t start TLS")
        }
        return RedshiftStandInTestClient(stream: RedshiftStandInStream(connection), usesTLS: true)
    }

    func close() {
        stream.close()
    }

    func send(_ messages: RedshiftStandInWireMessage...) async throws {
        try await stream.send(messages)
    }

    func send(_ messages: [RedshiftStandInWireMessage]) async throws {
        try await stream.send(messages)
    }

    func read(timeout: Double = patience) async throws -> RedshiftStandInWireMessage {
        try await stream.readMessage(timeout: timeout)
    }

    /// Messages up to and including the next ReadyForQuery, or up to a FATAL error (the front ends the connection
    /// after one).
    func readUntilReady(timeout: Double = patience) async throws -> [RedshiftStandInWireMessage] {
        var messages: [RedshiftStandInWireMessage] = []
        while true {
            let message = try await read(timeout: timeout)
            messages.append(message)
            if message.kind == "Z" { return messages }
            if message.kind == "E", (try? RedshiftStandInWireNotice(body: message.body))?.value("S") == "FATAL" { return messages }
        }
    }

    /// Sends a simple query and reads its messages up to ReadyForQuery.
    func query(_ sql: String) async throws -> [RedshiftStandInWireMessage] {
        try await send(RedshiftStandInWire.query(sql))
        return try await readUntilReady()
    }

    /// Sends an SSLRequest on a plain connection and reads the one-byte answer.
    func sslRequest() async throws -> Character {
        var writer = RedshiftStandInWireWriter()
        writer.int32(RedshiftStandInRequestCode.sslRequest)
        try await stream.send(RedshiftStandInWireMessage(0, writer.bytes))
        return Character(Unicode.Scalar(try await stream.readByte(timeout: Self.patience)))
    }

    /// Sends a startup message for `credentials` (and `client_protocol_version` when `protocolLevel` is set), then
    /// answers what the front asks until it signs the client in or refuses it.
    func signIn(_ credentials: Credentials, protocolLevel: Int? = nil) async throws -> SignIn {
        var parameters: [(String, String)] = []
        if let user = credentials.user { parameters.append(("user", user)) }
        if let database = credentials.database { parameters.append(("database", database)) }
        if let protocolLevel { parameters.append(("client_protocol_version", String(protocolLevel))) }
        parameters += credentials.parameters
        try await stream.send(RedshiftStandInWire.startup(parameters))
        var requests: [Int32] = []
        var statuses: [Parameter] = []
        var processID: Int32 = 0
        var key: [UInt8] = []
        while true {
            let message = try await read()
            switch message.kind {
            case "R":
                var reader = RedshiftStandInWireReader(message.body)
                let code = try reader.int32()
                requests.append(code)
                try await answer(code, reader: &reader, credentials: credentials)
            case "S":
                var reader = RedshiftStandInWireReader(message.body)
                statuses.append(Parameter(name: try reader.string(), value: try reader.string()))
            case "K":
                var reader = RedshiftStandInWireReader(message.body)
                processID = try reader.int32()
                key = reader.rest()
            case "Z":
                return .signedIn(Greeting(requests: requests, parameters: statuses, processID: processID, key: key,
                                          status: Character(Unicode.Scalar(message.body.first ?? 0))))
            case "E":
                return .refused(try RedshiftStandInWireNotice(body: message.body), requests: requests)
            case "N":
                continue
            default:
                throw RedshiftStandInWireError("a sign-in got message \(message.kind)")
            }
        }
    }

    /// Answers one authentication request.
    private func answer(_ code: Int32, reader: inout RedshiftStandInWireReader, credentials: Credentials) async throws {
        let password = credentials.password ?? ""
        let user = credentials.user ?? ""
        switch code {
        case 0:
            return
        case 3:
            try await send(RedshiftStandInWire.password(password))
        case 5:
            let salt = try reader.take(4)
            try await send(RedshiftStandInWire.password(Self.md5Reply(password: password, user: user, salt: salt)))
        case 13:
            let algorithm = try reader.int32()
            guard algorithm == 0 else { throw RedshiftStandInWireError("digest algorithm \(algorithm)") }
            let salt = try reader.take(Int(try reader.int32()))
            let serverNonce = try reader.take(Int(try reader.int32()))
            let clientNonce = (0..<32).map { _ in UInt8.random(in: .min ... .max) }
            let h1 = Array(SHA256.hash(data: Array(password.utf8) + salt))
            let digest = Array(SHA256.hash(data: h1 + serverNonce + clientNonce))
            var writer = RedshiftStandInWireWriter()
            writer.int32(Int32(digest.count))
            writer.raw(digest)
            writer.int32(Int32(clientNonce.count))
            writer.raw(clientNonce)
            try await send(writer.message("d"))
        case 14:
            var writer = RedshiftStandInWireWriter()
            writer.raw(Array((credentials.token ?? "").utf8))
            if credentials.tokenEndsWithNUL { writer.int8(0) }
            try await send(writer.message("i"))
        default:
            throw RedshiftStandInWireError("authentication request \(code)")
        }
    }

    /// "md5" and the hex digits of MD5(hex(MD5(password ‖ user)) ‖ salt), computed here rather than by the stand-in.
    static func md5Reply(password: String, user: String, salt: [UInt8]) -> String {
        let inner = hex(Insecure.MD5.hash(data: Array(password.utf8) + Array(user.utf8)))
        return "md5" + hex(Insecure.MD5.hash(data: Array(inner.utf8) + salt))
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func bytes(hex text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex, let next = text.index(index, offsetBy: 2, limitedBy: text.endIndex) {
            bytes.append(UInt8(text[index..<next], radix: 16) ?? 0)
            index = next
        }
        return bytes
    }
}

/// Reading what fronts send.
extension RedshiftStandInWireMessage {
    /// An ErrorResponse's or NoticeResponse's fields.
    var notice: RedshiftStandInWireNotice? {
        guard kind == "E" || kind == "N" else { return nil }
        return try? RedshiftStandInWireNotice(body: body)
    }

    /// A CommandComplete's tag.
    var tag: String? {
        kind == "C" ? RedshiftStandInWire.string(body: body) : nil
    }

    /// A DataRow's values as text, NULL as nil.
    var values: [String?]? {
        guard kind == "D", let values = try? RedshiftStandInWire.dataRow(body: body) else { return nil }
        return values.map { $0.map { String(decoding: $0, as: UTF8.self) } }
    }
}

/// A RowDescription read as a client at a protocol level reads it: PostgreSQL's seven fields per column, then at level 1
/// and above Redshift's schema, table, column and catalog names and 16-bit flags. Read here, not by the stand-in's own
/// reader, so the tests check the layout.
struct RedshiftStandInTestColumn: Sendable, Hashable {
    var name: String
    var tableOID: UInt32
    var columnNumber: Int16
    var typeOID: UInt32
    var typeSize: Int16
    var typeModifier: Int32
    var format: Int16
    var schemaName: String?
    var tableName: String?
    var columnName: String?
    var catalogName: String?
    var flags: UInt16?

    static func read(_ message: RedshiftStandInWireMessage, level: Int) throws -> [RedshiftStandInTestColumn] {
        guard message.kind == "T" else { throw RedshiftStandInWireError("not a RowDescription: \(message.kind)") }
        var reader = RedshiftStandInWireReader(message.body)
        let count = Int(try reader.int16())
        var columns: [RedshiftStandInTestColumn] = []
        for _ in 0..<count {
            var column = RedshiftStandInTestColumn(name: try reader.string(), tableOID: try reader.uint32(), columnNumber: try reader.int16(),
                                                   typeOID: try reader.uint32(), typeSize: try reader.int16(), typeModifier: try reader.int32(),
                                                   format: try reader.int16())
            if level >= 1 {
                column.schemaName = try reader.string()
                column.tableName = try reader.string()
                column.columnName = try reader.string()
                column.catalogName = try reader.string()
                column.flags = UInt16(bitPattern: try reader.int16())
            }
            columns.append(column)
        }
        guard reader.isAtEnd else { throw RedshiftStandInWireError("the RowDescription runs on after its columns") }
        return columns
    }
}

/// Certificates for a verify block.
///
/// `@unchecked Sendable`: `SecCertificate`s are immutable Core Foundation objects that may be used from any thread, kept
/// in a `let` array.
final class RedshiftStandInTestCertificates: @unchecked Sendable {
    let certificates: [SecCertificate]

    init(pem: String) {
        var certificates: [SecCertificate] = []
        var body = ""
        var isInside = false
        for line in pem.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("-----BEGIN CERTIFICATE-----") {
                isInside = true
                body = ""
            } else if line.hasPrefix("-----END CERTIFICATE-----") {
                isInside = false
                if let data = Data(base64Encoded: body), let certificate = SecCertificateCreateWithData(nil, data as CFData) {
                    certificates.append(certificate)
                }
            } else if isInside {
                body += line.trimmingCharacters(in: .whitespaces)
            }
        }
        self.certificates = certificates
    }
}

/// A stand-in started in the test's process in front of a scripted PostgreSQL server (`setsUpServer: false`), without
/// TLS: the server answers the stand-in's own queries with nothing unless a test scripts them.
struct RedshiftStandInFrontHarness: Sendable {
    let standIn: RedshiftStandIn
    let server: ScriptedPostgresServer

    var configuration: RedshiftStandInConfiguration { standIn.configuration }
    /// puggledb-test's endpoint.
    var cluster: String { configuration.host(ofCluster: "puggledb-test") }
    /// puggledb-paused's endpoint.
    var pausedCluster: String { configuration.host(ofCluster: "puggledb-paused") }
    /// puggledb-wg's endpoint.
    var workgroup: String { configuration.host(ofWorkgroup: "puggledb-wg") }

    /// Runs `body` with a stand-in in front of a scripted server, and stops both afterwards. With `rewrite`, the fronts do
    /// what it says with each client's text in place of what the stand-in's SQL does.
    static func with(server settings: (inout ScriptedPostgresServer.Settings) -> Void = { _ in },
                     _ configure: (inout RedshiftStandInConfiguration) -> Void = { _ in },
                     rewrite: (@Sendable (String, RedshiftStandInSQLSession) -> RedshiftStandInRewrite)? = nil,
                     _ body: (RedshiftStandInFrontHarness) async throws -> Void) async throws {
        let server = try await ScriptedPostgresServer.start(settings)
        defer { server.stop() }
        var configuration = RedshiftStandInConfiguration(backend: .init(host: "127.0.0.1", port: Int(server.port), user: "postgres", password: "scripted"),
                                                         identity: nil, requiresTLS: false)
        configure(&configuration)
        let standIn = try await RedshiftStandIn.start(configuration: configuration, setsUpServer: false,
                                                      rewrite: rewrite ?? { RedshiftStandInSQL().rewrite($0, session: $1) })
        let harness = RedshiftStandInFrontHarness(standIn: standIn, server: server)
        do {
            try await body(harness)
        } catch {
            await standIn.stop()
            throw error
        }
        await standIn.stop()
    }

    /// A plain connection to an endpoint's front (puggledb-test's unless named).
    func client(_ endpoint: String? = nil) async throws -> RedshiftStandInTestClient {
        let host = endpoint ?? cluster
        let port = try #require(standIn.port(of: host), "The stand-in has no front for \(host).")
        return try await RedshiftStandInTestClient.connect(port: port)
    }

    /// A client signed in to an endpoint (puggledb-test's unless named) as `user`, with the greeting it got.
    func signedIn(_ credentials: RedshiftStandInTestClient.Credentials = .init(user: "puggle", password: "Puggle-Test-1"), protocolLevel: Int? = nil,
                  endpoint: String? = nil) async throws -> (client: RedshiftStandInTestClient, greeting: RedshiftStandInTestClient.Greeting) {
        let client = try await self.client(endpoint)
        let outcome = try await client.signIn(credentials, protocolLevel: protocolLevel)
        guard let greeting = outcome.greeting else {
            client.close()
            Issue.record("The sign-in was refused: \(outcome.refusal?.value("M") ?? "")")
            throw RedshiftStandInWireError("refused")
        }
        return (client, greeting)
    }

    /// Waits up to `seconds` for an event, and says whether it came.
    func waitFor(seconds: Double = 5, _ predicate: @Sendable (RedshiftStandInEvent) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await standIn.state.recordedEvents.contains(where: predicate) { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await standIn.state.recordedEvents.contains(where: predicate)
    }

    /// Waits up to `seconds` for the scripted server to receive an event.
    func waitForServer(seconds: Double = 5, _ predicate: (ScriptedPostgresServer.Event) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if server.events.contains(where: predicate) { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return server.events.contains(where: predicate)
    }
}

/// Answers for the scripted server, as the server the stand-in sets up gives them: the stand-in's type lookup, with
/// made-up OIDs for its types, and the errors its refusals raise.
enum RedshiftStandInScriptedTypes {
    static let superOID: UInt32 = 70_001
    static let varbyteOID: UInt32 = 70_002
    static let geometryOID: UInt32 = 70_003

    /// The context PostgreSQL gives what `pg_standin.refuse` raises.
    static let refusalContext = "PL/pgSQL function pg_standin.refuse(text,text,text,text,text[]) line 7 at RAISE"

    /// The stand-in's lookup of its types' OIDs, or a refusal's SQL, answered; nil for any other statement.
    static func reply(_ sql: String) -> ScriptedPostgresServer.Reply? {
        if let refusal = refusal(sql) { return refusal }
        guard sql.contains("FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n") else { return nil }
        return .text(["typname", "oid"], [["super", String(superOID)], ["varbyte", String(varbyteOID)], ["geometry", String(geometryOID)]])
    }

    /// A refusal's SQL (`RedshiftStandInRefusal.backendSQL`) answered as `pg_standin.refuse` raises it: an INFO notice for
    /// each of its notices, then its error, all naming the routine. The texts mustn't hold `$s$`, which quotes them.
    static func refusal(_ sql: String) -> ScriptedPostgresServer.Reply? {
        guard sql.hasPrefix("SELECT pg_standin.refuse(") else { return nil }
        // The quoted texts alternate with what's between them; a comma outside ARRAY[…] starts the next argument:
        // the code, the message, the detail, the hint, then the notices.
        var arguments: [Int: [String]] = [:]
        var argument = 0
        var depth = 0
        for (index, part) in sql.components(separatedBy: "$s$").enumerated() {
            guard index % 2 == 0 else {
                arguments[argument, default: []].append(part)
                continue
            }
            for character in part {
                switch character {
                case "[": depth += 1
                case "]": depth -= 1
                case "," where depth == 0: argument += 1
                default: break
                }
            }
        }
        let error = PGNotice(severity: "ERROR", code: arguments[0]?.first ?? "XX000", message: arguments[1]?.first ?? "", detail: arguments[2]?.first,
                             hint: arguments[3]?.first, context: refusalContext)
        let notices = (arguments[4] ?? []).map { PGNotice(severity: "INFO", code: "00000", message: $0, context: refusalContext) }
        return notices.isEmpty ? .error(error) : .notices(notices, then: .error(error))
    }
}

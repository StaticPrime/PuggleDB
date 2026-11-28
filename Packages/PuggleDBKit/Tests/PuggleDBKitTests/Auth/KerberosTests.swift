import Foundation
import GSS
import Testing
@testable import PuggleDBKit

/// GSSAPI (Kerberos): the SASL conversation and its security layer step with a scripted Kerberos context, whole
/// sign-ins against a scripted server, the system's GSS calls as far as they go without a Kerberos server, and host
/// name canonicalization.
@Suite("GSSAPI (Kerberos)", .timeLimit(.minutes(1)))
struct KerberosTests {
    static let user = "alice@EXAMPLE.COM"
    static let offer: [UInt8] = [0x01, 0x00, 0x10, 0x00]

    // MARK: The conversation

    @Test("Tokens until the context is complete, then the 4-byte offer unwrapped and the reply wrapped: no layer, size 0, the principal")
    func conversation() throws {
        let context = ScriptedKerberosContext()
        let conversation = KerberosConversation(context: context, authorizationID: Self.user)
        #expect(try conversation.start() == Array("client-token".utf8))
        #expect(!context.isComplete)
        #expect(try conversation.respond(to: Array("server-token".utf8)) == [])
        #expect(context.isComplete && !conversation.isFinished)
        let reply = try conversation.respond(to: ScriptedKerberosContext.wrap(Self.offer))
        #expect(reply == ScriptedKerberosContext.wrap([0x01, 0x00, 0x00, 0x00] + Array(Self.user.utf8)))
        #expect(conversation.isFinished)
        #expect(throws: KerberosConversation.Failure.unexpectedMessage) { try conversation.respond(to: []) }
    }

    @Test("An offer without \"no security layer\", or one that isn't 4 bytes, is refused: catches a layer PuggleDB would then ignore")
    func badOffers() throws {
        for offer: [UInt8] in [[0x06, 0x00, 0x10, 0x00], [0x00, 0x00, 0x00, 0x00]] {
            let conversation = KerberosConversation(context: ScriptedKerberosContext(), authorizationID: Self.user)
            _ = try conversation.start()
            _ = try conversation.respond(to: Array("server-token".utf8))
            #expect(throws: KerberosConversation.Failure.securityLayerRequired) { try conversation.respond(to: ScriptedKerberosContext.wrap(offer)) }
        }
        let conversation = KerberosConversation(context: ScriptedKerberosContext(), authorizationID: Self.user)
        _ = try conversation.start()
        _ = try conversation.respond(to: Array("server-token".utf8))
        #expect(throws: KerberosConversation.Failure.malformedSecurityLayer) { try conversation.respond(to: ScriptedKerberosContext.wrap([0x01, 0x00, 0x10])) }
    }

    // MARK: Signing in

    @Test("A whole sign-in: saslStart GSSAPI with autoAuthorize in $external, the service mongodb/host, and Test Connection names the principal")
    func signIn() async throws {
        let server = ScriptedGSSAPIServer()
        let kerberos = ScriptedKerberos()
        let steps = AuthTestSupport.StepLog()
        let request = try AuthTestSupport.request("mongodb://alice%40EXAMPLE.COM@db.example.com/?authMechanism=GSSAPI")
        _ = try await server.connector(kerberos: kerberos).test(request) { steps.record($0) }
        #expect(steps.last(.authenticating)?.detail == "Signed in as alice@EXAMPLE.COM with Kerberos.")
        let start = try #require(await server.state.commands(named: "saslStart").first)
        #expect(start.keys == ["saslStart", "mechanism", "payload", "autoAuthorize", "$db"])
        #expect(start["mechanism"] == .string("GSSAPI"))
        #expect(start["$db"] == .string("$external"))
        #expect(await server.state.authorizationIDs == [Self.user])
        #expect(kerberos.requests.first?.user == Self.user)
        #expect(kerberos.requests.first?.service == KerberosServicePrincipal(service: "mongodb", host: "db.example.com", realm: nil))
    }

    @Test("SERVICE_NAME, SERVICE_REALM and a canonical host name make the service principal; SERVICE_HOST replaces the host as given")
    func servicePrincipal() async throws {
        let canonicalizer = ScriptedCanonicalizer(names: ["db.example.com": "mongo-7.internal.example.com"])
        var settings = KerberosSettings([
            "SERVICE_NAME": "mongo-prod", "SERVICE_REALM": "SERVICES.EXAMPLE.COM", "CANONICALIZE_HOST_NAME": "forward",
        ])
        #expect(await settings.servicePrincipal(forHost: "db.example.com", canonicalizer: canonicalizer)
            == KerberosServicePrincipal(service: "mongo-prod", host: "mongo-7.internal.example.com", realm: "SERVICES.EXAMPLE.COM"))
        #expect(await canonicalizer.modes == [.forward])
        settings.serviceHost = "replica.example.com"
        #expect(await settings.servicePrincipal(forHost: "db.example.com", canonicalizer: canonicalizer).host == "replica.example.com")
        #expect(KerberosSettings([:]) == KerberosSettings(serviceName: "mongodb", serviceRealm: nil, canonicalization: .none, serviceHost: nil))
        #expect(KerberosSettings(["CANONICALIZE_HOST_NAME": "true"]).canonicalization == .forwardAndReverse)
        #expect(KerberosSettings(["CANONICALIZE_HOST_NAME": "false"]).canonicalization == .none)
        #expect(KerberosServicePrincipal(service: "mongodb", host: "db.example.com", realm: "EXAMPLE.COM").description == "mongodb/db.example.com@EXAMPLE.COM")
    }

    @Test("A server that says done before proving who it is fails the sign-in: catches skipping mutual authentication")
    func doneTooEarly() async throws {
        let server = ScriptedGSSAPIServer { $0.finishesAfterFirstToken = true }
        let request = try AuthTestSupport.request("mongodb://alice%40EXAMPLE.COM@localhost/?authMechanism=GSSAPI")
        await #expect(throws: DatabaseError.connection(
            message: "localhost:27017 ended the Kerberos sign-in before proving it’s mongodb/localhost, so PuggleDB stopped signing in."
        )) {
            _ = try await server.connector(kerberos: ScriptedKerberos()).connect(request)
        }
    }

    @Test("Without a ticket, the sign-in says how to get one and sends nothing")
    func noTicket() async throws {
        let server = ScriptedGSSAPIServer()
        let kerberos = ScriptedKerberos(failure: KerberosError(operation: .credentials, major: KerberosError.noCredentials, minor: 0, detail: ""))
        let request = try AuthTestSupport.request("mongodb://alice%40EXAMPLE.COM@localhost/?authMechanism=GSSAPI")
        await #expect(throws: DatabaseError.configuration(message: "No Kerberos ticket for alice@EXAMPLE.COM: sign in with Ticket Viewer or kinit first.")) {
            _ = try await server.connector(kerberos: kerberos).connect(request)
        }
        #expect(await server.state.commands(named: "saslStart").isEmpty)
    }

    @Test("A profile without a user principal is refused before connecting, with a sentence that shows the form")
    func missingPrincipal() async throws {
        let server = ScriptedGSSAPIServer()
        let request = try AuthTestSupport.request("mongodb://localhost/") { $0.auth.mechanism = .gssapi }
        await #expect(throws: DatabaseError.configuration(message: "Enter the Kerberos user principal, like alice@EXAMPLE.COM.")) {
            _ = try await server.connector(kerberos: ScriptedKerberos()).connect(request)
        }
    }

    @Test("A security layer the server requires reads as a sentence")
    func requiredLayer() async throws {
        let server = ScriptedGSSAPIServer { $0.offer = [0x04, 0x00, 0x10, 0x00] }
        let request = try AuthTestSupport.request("mongodb://alice%40EXAMPLE.COM@localhost/?authMechanism=GSSAPI")
        await #expect(throws: DatabaseError.configuration(
            message: "localhost:27017 requires a Kerberos security layer, which PuggleDB doesn’t use: TLS protects the connection instead."
        )) {
            _ = try await server.connector(kerberos: ScriptedKerberos()).connect(request)
        }
    }

    // MARK: Error sentences

    struct ErrorCase: Sendable, CustomTestStringConvertible {
        var name: String
        var error: KerberosError
        var message: String
        var testDescription: String { name }
    }

    static let service = KerberosServicePrincipal(service: "mongodb", host: "db.example.com", realm: nil)

    static let errorCases: [ErrorCase] = [
        ErrorCase(
            name: "no credentials", error: KerberosError(operation: .credentials, major: KerberosError.noCredentials, minor: 0, detail: ""),
            message: "No Kerberos ticket for alice@EXAMPLE.COM: sign in with Ticket Viewer or kinit first."
        ),
        ErrorCase(
            name: "no credential cache", error: KerberosError(operation: .context, major: 13 << 16, minor: KerberosError.credentialCacheNotFound, detail: "x"),
            message: "No Kerberos ticket for alice@EXAMPLE.COM: sign in with Ticket Viewer or kinit first."
        ),
        ErrorCase(
            name: "expired", error: KerberosError(operation: .context, major: KerberosError.credentialsExpired, minor: 0, detail: ""),
            message: "The Kerberos ticket for alice@EXAMPLE.COM has expired: sign in again with Ticket Viewer or kinit."
        ),
        ErrorCase(
            name: "unknown service", error: KerberosError(operation: .context, major: 13 << 16, minor: KerberosError.principalUnknown, detail: "x"),
            message: "Kerberos doesn’t know the service mongodb/db.example.com. Check the service name and host, or set CANONICALIZE_HOST_NAME."
        ),
        ErrorCase(
            name: "unreachable", error: KerberosError(operation: .context, major: 13 << 16, minor: KerberosError.kdcUnreachable, detail: "x"),
            message: "Couldn’t reach a Kerberos server for alice@EXAMPLE.COM’s realm. Check the network, and the realm in the user principal."
        ),
        ErrorCase(
            name: "clock skew", error: KerberosError(operation: .context, major: 13 << 16, minor: KerberosError.clockSkew, detail: "x"),
            message: "This Mac’s clock is too far from the Kerberos server’s. Set the date and time automatically, then try again."
        ),
        ErrorCase(
            name: "server not proved", error: KerberosError(operation: .context, major: KerberosError.badSignature, minor: 0, detail: "x"),
            message: "The server couldn’t prove it’s mongodb/db.example.com, so PuggleDB stopped signing in."
        ),
        ErrorCase(
            name: "bad user name", error: KerberosError(operation: .userName, major: KerberosError.badName, minor: 0, detail: "x"),
            message: "“alice@EXAMPLE.COM” isn’t a Kerberos principal. Write it as user@REALM."
        ),
        ErrorCase(
            name: "anything else", error: KerberosError(operation: .context, major: 13 << 16, minor: 5, detail: "Miscellaneous failure"),
            message: "Kerberos couldn’t sign in alice@EXAMPLE.COM to mongodb/db.example.com: Miscellaneous failure."
        ),
    ]

    @Test("GSS statuses become sentences that say what to do", arguments: errorCases)
    func errorSentences(_ testCase: ErrorCase) {
        #expect(testCase.error.message(user: Self.user, service: Self.service) == testCase.message)
    }

    // MARK: The system's GSS

    @Test("GSS imports a host-based service name and a principal with a realm as given")
    func importsNames() throws {
        var hostBased: gss_name_t? = try SystemKerberosContext.importName(
            "mongodb@db.example.com", type: GSSObjectIdentifier.hostBasedService.pointer, operation: .serviceName
        )
        var principal: gss_name_t? = try SystemKerberosContext.importName(
            "mongodb/db.example.com@EXAMPLE.COM", type: GSSObjectIdentifier.kerberosPrincipalName.pointer, operation: .serviceName
        )
        defer {
            var minor: OM_uint32 = 0
            gss_release_name(&minor, &hostBased)
            gss_release_name(&minor, &principal)
        }
        #expect(hostBased.flatMap(SystemKerberosContext.displayName) == "mongodb@db.example.com")
        #expect(principal.flatMap(SystemKerberosContext.displayName) == "mongodb/db.example.com@EXAMPLE.COM")
    }

    @Test("With no ticket for the principal, the system's GSS reports no credentials, which reads as how to get one")
    func systemWithoutTicket() throws {
        let user = "nobody-\(UInt32.random(in: 0 ... .max))@PUGGLEDB.INVALID"
        let error = try #require(throws: KerberosError.self) {
            _ = try SystemKerberos().context(user: user, service: KerberosServicePrincipal(service: "mongodb", host: "db.puggledb.invalid", realm: nil))
        }
        #expect(error.operation == .credentials)
        #expect(error.routineError == KerberosError.noCredentials)
        #expect(error.message(user: user, service: Self.service) == "No Kerberos ticket for \(user): sign in with Ticket Viewer or kinit first.")
    }

    // MARK: Host names

    @Test("Canonicalization: none keeps the host, forward and forwardAndReverse resolve localhost, a lookup that fails keeps the host")
    func canonicalization() async {
        let resolver = SystemHostCanonicalizer()
        #expect(await resolver.canonicalize("Not.A.Host", mode: .none) == "Not.A.Host")
        #expect(await resolver.canonicalize("LocalHost", mode: .forward) == "localhost")
        #expect(await resolver.canonicalize("localhost", mode: .forwardAndReverse) == "localhost")
        #expect(await resolver.canonicalize("no-such-host.puggledb.invalid", mode: .forwardAndReverse) == "no-such-host.puggledb.invalid")
        #expect(HostNameCanonicalization(propertyValue: "forwardAndReverse") == .forwardAndReverse)
        #expect(HostNameCanonicalization(propertyValue: "FORWARD") == .forward)
        #expect(HostNameCanonicalization(propertyValue: "sometimes") == nil)
    }
}

// MARK: - Scripted Kerberos

/// Kerberos scripted for tests: a context sends "client-token", completes on "server-token" (mutual authentication),
/// and wraps by prefixing "wrapped:".
final class ScriptedKerberos: KerberosClient {
    let failure: KerberosError?
    private let log = LockedValue<[(user: String, service: KerberosServicePrincipal)]>([])

    init(failure: KerberosError? = nil) {
        self.failure = failure
    }

    var requests: [(user: String, service: KerberosServicePrincipal)] { log.value }

    func context(user: String, service: KerberosServicePrincipal) throws(KerberosError) -> any KerberosContext {
        log.withLock { $0.append((user, service)) }
        if let failure { throw failure }
        return ScriptedKerberosContext()
    }
}

final class ScriptedKerberosContext: KerberosContext, @unchecked Sendable {
    private(set) var isComplete = false

    static func wrap(_ message: [UInt8]) -> [UInt8] {
        Array("wrapped:".utf8) + message
    }

    func step(_ serverToken: [UInt8]?) throws(KerberosError) -> [UInt8] {
        guard let serverToken else { return Array("client-token".utf8) }
        guard serverToken == Array("server-token".utf8) else {
            throw KerberosError(operation: .context, major: KerberosError.defectiveToken, minor: 0, detail: "an unexpected token")
        }
        isComplete = true
        return []
    }

    func unwrap(_ message: [UInt8]) throws(KerberosError) -> [UInt8] {
        let prefix = Array("wrapped:".utf8)
        guard message.starts(with: prefix) else { throw KerberosError(operation: .message, major: KerberosError.badSignature, minor: 0, detail: "") }
        return Array(message.dropFirst(prefix.count))
    }

    func wrap(_ message: [UInt8]) throws(KerberosError) -> [UInt8] {
        Self.wrap(message)
    }
}

/// Canonical names given by the test, recording the modes it was asked for.
actor ScriptedCanonicalizer: HostCanonicalizing {
    let names: [String: String]
    private(set) var modes: [HostNameCanonicalization] = []

    init(names: [String: String]) {
        self.names = names
    }

    func canonicalize(_ host: String, mode: HostNameCanonicalization) -> String {
        modes.append(mode)
        return mode == .none ? host : names[host] ?? host
    }
}

/// A MongoDB server that signs in with GSSAPI against `ScriptedKerberos`: it answers the client's token, then offers
/// its security layers wrapped, and checks the client's wrapped choice and principal.
struct ScriptedGSSAPIServer: MongoCommandHandler {
    let state: State

    init(_ configure: (inout State.Settings) -> Void = { _ in }) {
        var settings = State.Settings()
        configure(&settings)
        state = State(settings: settings)
    }

    func handle(_ command: BSONDocument) async -> BSONDocument {
        await state.handle(command)
    }

    func connector(kerberos: ScriptedKerberos) -> MongoClientConnector {
        var services = SignInServices()
        services.kerberos = kerberos
        services.hostCanonicalizer = ScriptedCanonicalizer(names: [:])
        var connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: self), dnsResolver: StaticDNSResolver(), appVersion: "9.9.9")
        connector.signInServices = services
        return connector
    }

    actor State {
        struct Settings: Sendable {
            var offer: [UInt8] = [0x01, 0x00, 0x10, 0x00]
            /// Says done right after the client's first token, before proving itself.
            var finishesAfterFirstToken = false
        }

        let settings: Settings
        private(set) var commands: [BSONDocument] = []
        private(set) var authorizationIDs: [String] = []
        private var stages: [Int32: Int] = [:]
        private var nextConversation: Int32 = 1

        init(settings: Settings) {
            self.settings = settings
        }

        func commands(named name: String) -> [BSONDocument] {
            commands.filter { $0.keys.first == name }
        }

        func handle(_ command: BSONDocument) -> BSONDocument {
            commands.append(command)
            switch command.keys.first ?? "" {
            case "hello", "isMaster":
                return InMemoryTransportFactory.standaloneHelloReply()
            case "saslStart":
                guard command["mechanism"] == .string("GSSAPI"), AuthTestSupport.bytes(command["payload"]) == Array("client-token".utf8) else {
                    return AuthTestSupport.failure(18, "AuthenticationFailed", "Authentication failed.")
                }
                let id = nextConversation
                nextConversation += 1
                stages[id] = 1
                return Self.reply(id, done: settings.finishesAfterFirstToken, payload: Array("server-token".utf8))
            case "saslContinue":
                guard case .int32(let id)? = command["conversationId"], let stage = stages[id] else {
                    return AuthTestSupport.failure(17, "ProtocolError", "no conversation")
                }
                let payload = AuthTestSupport.bytes(command["payload"])
                if stage == 1 {
                    guard payload.isEmpty else { return AuthTestSupport.failure(18, "AuthenticationFailed", "Authentication failed.") }
                    stages[id] = 2
                    return Self.reply(id, done: false, payload: ScriptedKerberosContext.wrap(settings.offer))
                }
                let prefix = ScriptedKerberosContext.wrap([0x01, 0x00, 0x00, 0x00])
                guard payload.starts(with: prefix) else { return AuthTestSupport.failure(18, "AuthenticationFailed", "Authentication failed.") }
                authorizationIDs.append(String(decoding: payload.dropFirst(prefix.count), as: UTF8.self))
                stages[id] = nil
                return Self.reply(id, done: true, payload: [])
            case "buildInfo":
                return ["version": .string("8.0.4"), "ok": .double(1)]
            case "listDatabases":
                return ["databases": .array([]), "totalSize": .int64(0), "ok": .double(1)]
            default:
                return ["ok": .double(1)]
            }
        }

        private static func reply(_ id: Int32, done: Bool, payload: [UInt8]) -> BSONDocument {
            ["conversationId": .int32(id), "done": .bool(done), "payload": AuthTestSupport.binary(payload), "ok": .double(1)]
        }
    }
}

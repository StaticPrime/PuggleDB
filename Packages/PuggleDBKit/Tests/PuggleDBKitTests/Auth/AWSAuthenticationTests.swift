import Foundation
import Testing
@testable import PuggleDBKit

/// MONGODB-AWS: the authentication spec's example conversation byte for byte, its region and host rules, and whole
/// sign-ins against a scripted server that checks the signature with the secret access key it knows.
@Suite("MONGODB-AWS", .timeLimit(.minutes(1)))
struct AWSAuthenticationTests {
    // The spec's example messages, as the saslStart and saslContinue payloads it shows.
    static let exampleClientFirst = [UInt8](Data(base64Encoded: "NAAAAAVyACAAAAAAWj0lSjp8M0BMKGU+QVAzRSpWfk0hJigqO1V+b0FaVz4QcABuAAAAAA==")!)
    static let exampleServerFirst = [UInt8](Data(
        base64Encoded: "ZgAAAAVzAEAAAAAAWj0lSjp8M0BMKGU+QVAzRSpWfk0hJigqO1V+b0FaVz5Rj7x9UOBHJLvPgvgPS9sSzZUWgAPTy8HBbI1cG1WJ9gJoABIAAABzdHMuYW1hem9uYXdzLmNvbQAA"
    )!)
    static let exampleClientFinal = [UInt8](Data(
        base64Encoded: "LQEAAAJhAAkBAABBV1M0LUhNQUMtU0hBMjU2IENyZWRlbnRpYWw9QUtJQUlDR1ZMS09LWlZZM1gzREEvMjAxOTExMTIvdXMtZWFzdC0xL3N0cy9hd3M0X3JlcXVlc3QsIFNpZ25lZEhlYWRlcnM9Y29udGVudC1sZW5ndGg7Y29udGVudC10eXBlO2hvc3Q7eC1hbXotZGF0ZTt4LW1vbmdvZGItZ3MyLWNiLWZsYWc7eC1tb25nb2RiLXNlcnZlci1ub25jZSwgU2lnbmF0dXJlPThhMTI0NGZjODYyZTI5YjZiZjc0OTFmMmYwNDE5NDY2ZGNjOTFmZWU1MTJhYTViM2ZmZjQ1NDY3NDEwMjJiMmUAAmQAEQAAADIwMTkxMTEyVDIxMDEyMloAAA=="
    )!)
    /// The client nonce inside the example's first message.
    static let exampleNonce = Array(exampleClientFirst[12..<44])
    static let exampleDate = Date(timeIntervalSince1970: 1_573_592_482) // 2019-11-12T21:01:22Z

    // MARK: The spec's conversation

    @Test("The client-first message is the spec's example byte for byte: { r: 32-byte nonce, p: 110 }")
    func clientFirst() {
        #expect(Self.exampleNonce.count == 32)
        #expect(AWSConversation(clientNonce: Self.exampleNonce).clientFirstMessage == Self.exampleClientFirst)
    }

    @Test("The spec's server-first message gives its 64-byte nonce and STS host")
    func serverFirst() throws {
        let (nonce, host) = try AWSConversation(clientNonce: Self.exampleNonce).readServerFirst(Self.exampleServerFirst)
        #expect(nonce.count == 64)
        #expect(Array(nonce.prefix(32)) == Self.exampleNonce)
        #expect(host == "sts.amazonaws.com")
    }

    @Test("The client-final message matches the spec's example byte for byte, but for the signature its secret key would give")
    func clientFinal() throws {
        let conversation = AWSConversation(clientNonce: Self.exampleNonce)
        let credentials = AWSCredentials(accessKeyID: "AKIAICGVLKOKZVY3X3DA", secretAccessKey: "not-the-spec's-secret")
        let final = try BSONDocument(bsonBytes: conversation.clientFinalMessage(serverFirst: Self.exampleServerFirst, credentials: credentials, date: Self.exampleDate))
        let example = try BSONDocument(bsonBytes: Self.exampleClientFinal)
        #expect(final.keys == ["a", "d"])
        #expect(final["d"] == example["d"])
        let ours = try #require(final["a"]?.stringValue)
        let theirs = try #require(example["a"]?.stringValue)
        let cut = try #require(theirs.range(of: "Signature="))
        #expect(ours.hasPrefix(String(theirs[..<cut.upperBound])))
        #expect(ours.count == theirs.count)
        var replaced = final
        replaced["a"] = example["a"]
        #expect(try replaced.bsonBytes() == Self.exampleClientFinal)
    }

    @Test("A session token goes in t and is signed as X-Amz-Security-Token; without one, neither appears: catches unsigned temporary credentials")
    func sessionToken() throws {
        let conversation = AWSConversation(clientNonce: Self.exampleNonce)
        let temporary = AWSCredentials(accessKeyID: "ASIAEXAMPLE", secretAccessKey: "secret", sessionToken: "tango-session")
        let final = try BSONDocument(bsonBytes: conversation.clientFinalMessage(serverFirst: Self.exampleServerFirst, credentials: temporary, date: Self.exampleDate))
        #expect(final.keys == ["a", "d", "t"])
        #expect(final["t"] == .string("tango-session"))
        #expect(final["a"]?.stringValue?.contains(
            "SignedHeaders=content-length;content-type;host;x-amz-date;x-amz-security-token;x-mongodb-gs2-cb-flag;x-mongodb-server-nonce,"
        ) == true)
        let request = AWSConversation.signedRequest(host: "sts.amazonaws.com", serverNonce: Array(repeating: 1, count: 64), sessionToken: nil, date: Self.exampleDate)
        #expect(request.headers.map(\.name) == ["Content-Type", "Content-Length", "Host", "X-Amz-Date", "X-MongoDB-Server-Nonce", "X-MongoDB-GS2-CB-Flag"])
        #expect(request.headers.first { $0.name == "Content-Length" }?.value == "43")
        #expect(request.headers.first { $0.name == "X-MongoDB-GS2-CB-Flag" }?.value == "n")
        #expect(String(decoding: request.body, as: UTF8.self) == "Action=GetCallerIdentity&Version=2011-06-15")
    }

    struct NonceCase: Sendable, CustomTestStringConvertible {
        var name: String
        var nonce: [UInt8]
        var testDescription: String { name }
    }

    static let badNonces: [NonceCase] = [
        NonceCase(name: "another nonce", nonce: Array(repeating: 9, count: 64)),
        NonceCase(name: "the client's nonce only", nonce: exampleNonce),
        NonceCase(name: "48 bytes", nonce: exampleNonce + Array(repeating: 9, count: 16)),
        NonceCase(name: "65 bytes", nonce: exampleNonce + Array(repeating: 9, count: 33)),
    ]

    @Test("A server nonce that isn't 64 bytes starting with the client's is refused: catches signing a request another sign-in could replay",
          arguments: badNonces)
    func badNonce(_ testCase: NonceCase) throws {
        let message: BSONDocument = ["s": AuthTestSupport.binary(testCase.nonce), "h": .string("sts.amazonaws.com")]
        let serverFirst = try message.bsonBytes()
        #expect(throws: AWSConversation.Failure.nonceMismatch) {
            try AWSConversation(clientNonce: Self.exampleNonce).readServerFirst(serverFirst)
        }
    }

    struct RegionCase: Sendable, CustomTestStringConvertible {
        var host: String
        var region: String?
        var testDescription: String { host.isEmpty ? "(empty)" : String(host.prefix(40)) }
    }

    /// The spec's Region Calculation table.
    static let regions: [RegionCase] = [
        RegionCase(host: "sts.amazonaws.com", region: "us-east-1"),
        RegionCase(host: "sts.us-west-2.amazonaws.com", region: "us-west-2"),
        RegionCase(host: "sts.us-west-2.amazonaws.com.ch", region: "us-west-2"),
        RegionCase(host: "example.com", region: "com"),
        RegionCase(host: "localhost", region: "us-east-1"),
        RegionCase(host: "sts..com", region: nil),
        RegionCase(host: ".amazonaws.com", region: nil),
        RegionCase(host: "sts.amazonaws.", region: nil),
        RegionCase(host: "", region: nil),
        RegionCase(host: String(repeating: "a", count: 256), region: nil),
        RegionCase(host: "sts.amazon aws.com", region: nil),
    ]

    @Test("The region comes from the STS host as the spec's table has it, and invalid hosts are refused", arguments: regions)
    func region(_ testCase: RegionCase) throws {
        if let region = testCase.region {
            #expect(try AWSConversation.region(forHost: testCase.host) == region)
        } else {
            #expect(throws: AWSConversation.Failure.invalidHost) { try AWSConversation.region(forHost: testCase.host) }
            let message: BSONDocument = ["s": AuthTestSupport.binary(Self.exampleNonce + Self.exampleNonce), "h": .string(testCase.host)]
            let serverFirst = try message.bsonBytes()
            #expect(throws: AWSConversation.Failure.invalidHost) { try AWSConversation(clientNonce: Self.exampleNonce).readServerFirst(serverFirst) }
        }
        #expect(AWSConversation.isValidHost(String(repeating: "a", count: 255)))
    }

    @Test("Client nonces are 32 random bytes, different each time")
    func nonces() {
        let nonces = (0..<20).map { _ in AWSConversation.randomNonce() }
        #expect(nonces.allSatisfy { $0.count == 32 })
        #expect(Set(nonces).count == 20)
    }

    // MARK: Signing in

    @Test("A whole sign-in: the server checks the signature, and Test Connection shows the IAM ARN it names")
    func signIn() async throws {
        let server = ScriptedAWSServer()
        let steps = AuthTestSupport.StepLog()
        let request = try AuthTestSupport.request("mongodb://\(ScriptedAWSServer.accessKeyID)@localhost/?authMechanism=MONGODB-AWS", password: ScriptedAWSServer.secret)
        _ = try await server.connector().test(request) { steps.record($0) }
        #expect(steps.last(.authenticating)?.detail == "Signed in with AWS IAM (arn:aws:iam::123456789012:user/alice).")
        let start = try #require(await server.state.commands(named: "saslStart").first)
        #expect(start.keys == ["saslStart", "mechanism", "payload", "$db"])
        #expect(start["mechanism"] == .string("MONGODB-AWS"))
        #expect(start["$db"] == .string("$external"))
        #expect(await server.state.signIns == 1)
    }

    @Test("Temporary credentials sign in with the session token from the keychain, sent and signed")
    func temporaryCredentials() async throws {
        let server = ScriptedAWSServer { $0.sessionToken = "tango-session-token" }
        let request = try AuthTestSupport.request(
            "mongodb://\(ScriptedAWSServer.accessKeyID)@localhost/?authMechanism=MONGODB-AWS", password: ScriptedAWSServer.secret,
            awsSessionToken: "tango-session-token"
        )
        let session = try await server.connector().connect(request)
        #expect(await server.state.signIns == 1)
        await session.disconnect()
    }

    @Test("A wrong secret access key reads as AWS refusing the credentials, and no message shows the secret or the token")
    func wrongSecret() async throws {
        let server = ScriptedAWSServer()
        let request = try AuthTestSupport.request(
            "mongodb://\(ScriptedAWSServer.accessKeyID)@localhost/?authMechanism=MONGODB-AWS", password: "zebraquartzsecret",
            awsSessionToken: "yankeetangotoken"
        )
        let error = try await #require(throws: DatabaseError.self) { _ = try await server.connector().connect(request) }
        #expect(error.isAuthenticationFailure)
        let message = error.errorDescription ?? ""
        #expect(message.contains("AWS didn’t accept the credentials"))
        #expect(!message.contains("zebraquartz") && !message.contains("yankeetango"))
    }

    @Test("A server nonce that doesn't extend the client's ends the sign-in before anything is signed: catches a replayed signature")
    func tamperedNonce() async throws {
        let server = ScriptedAWSServer { $0.tampersNonce = true }
        let request = try AuthTestSupport.request("mongodb://\(ScriptedAWSServer.accessKeyID)@localhost/?authMechanism=MONGODB-AWS", password: ScriptedAWSServer.secret)
        await #expect(throws: DatabaseError.connection(message: "localhost:27017 answered the AWS sign-in with the wrong nonce, so PuggleDB stopped signing in.")) {
            _ = try await server.connector().connect(request)
        }
        #expect(await server.state.commands(named: "saslContinue").isEmpty)
    }

    @Test("An STS host with an empty label ends the sign-in with a sentence, before anything is signed")
    func invalidHost() async throws {
        let server = ScriptedAWSServer { $0.stsHost = "sts..amazonaws.com" }
        let request = try AuthTestSupport.request("mongodb://\(ScriptedAWSServer.accessKeyID)@localhost/?authMechanism=MONGODB-AWS", password: ScriptedAWSServer.secret)
        await #expect(throws: DatabaseError.connection(message: "localhost:27017 named an AWS STS host that isn’t valid, so PuggleDB stopped signing in.")) {
            _ = try await server.connector().connect(request)
        }
        #expect(await server.state.commands(named: "saslContinue").isEmpty)
    }

    @Test("Without an ARN from the server, Test Connection shows the access key ID's first four characters only")
    func detailWithoutARN() async throws {
        let server = ScriptedAWSServer { $0.reportsARN = false }
        let steps = AuthTestSupport.StepLog()
        let request = try AuthTestSupport.request("mongodb://\(ScriptedAWSServer.accessKeyID)@localhost/?authMechanism=MONGODB-AWS", password: ScriptedAWSServer.secret)
        _ = try await server.connector().test(request) { steps.record($0) }
        #expect(steps.last(.authenticating)?.detail == "Signed in with AWS IAM (AKIA…).")
        #expect(steps.last(.authenticating).map { !$0.detail.contains(ScriptedAWSServer.accessKeyID) } == true)
    }

    struct CredentialCase: Sendable, CustomTestStringConvertible {
        var name: String
        var uri: String
        var password: String?
        var token: String?
        var message: String
        var testDescription: String { name }
    }

    static let credentialCases: [CredentialCase] = [
        CredentialCase(
            name: "access key ID without a secret", uri: "mongodb://AKIAIOSFODNN7EXAMPLE@localhost/?authMechanism=MONGODB-AWS", password: nil, token: nil,
            message: "Enter the secret access key that goes with the access key ID (AKIA…)."
        ),
        CredentialCase(
            name: "secret without an access key ID", uri: "mongodb://localhost/?authMechanism=MONGODB-AWS", password: "zebra-secret", token: nil,
            message: "Enter the AWS access key ID that goes with the secret access key."
        ),
        CredentialCase(
            name: "nothing, with nothing in the environment", uri: "mongodb://localhost/?authMechanism=MONGODB-AWS", password: nil, token: nil,
            message: "Enter the AWS access key ID and secret access key."
        ),
        CredentialCase(
            name: "a session token alone", uri: "mongodb://localhost/?authMechanism=MONGODB-AWS", password: nil, token: "tango",
            message: "Enter the AWS access key ID that goes with the secret access key."
        ),
    ]

    @Test("Missing credentials are a sentence before anything is sent, which never shows a secret", arguments: credentialCases)
    func missingCredentials(_ testCase: CredentialCase) async throws {
        let server = ScriptedAWSServer()
        var services = SignInServices()
        services.environment = { [:] }
        let request = try AuthTestSupport.request(testCase.uri, password: testCase.password, awsSessionToken: testCase.token)
        await #expect(throws: DatabaseError.configuration(message: testCase.message)) {
            _ = try await server.connector(services: services).connect(request)
        }
        #expect(await server.state.commands(named: "saslStart").isEmpty)
    }

    @Test("A connection that leaves all three empty signs in with the environment's AWS credentials, read at sign-in")
    func environmentCredentials() async throws {
        let server = ScriptedAWSServer { $0.sessionToken = "env-token" }
        var services = SignInServices()
        services.environment = {
            ["AWS_ACCESS_KEY_ID": ScriptedAWSServer.accessKeyID, "AWS_SECRET_ACCESS_KEY": ScriptedAWSServer.secret, "AWS_SESSION_TOKEN": "env-token"]
        }
        let session = try await server.connector(services: services).connect(try AuthTestSupport.request("mongodb://localhost/?authMechanism=MONGODB-AWS"))
        #expect(await server.state.signIns == 1)
        await session.disconnect()
    }

    @Test("Printing credentials shows only the access key ID's first characters: catches a secret in a log")
    func credentialsDescription() {
        let credentials = AWSCredentials(accessKeyID: "AKIAIOSFODNN7EXAMPLE", secretAccessKey: "zebra/secret+key", sessionToken: "tango-token")
        for text in [String(describing: credentials), String(reflecting: credentials), String(describing: AWSCredentialSource.connection(credentials))] {
            #expect(!text.contains("zebra") && !text.contains("tango") && !text.contains("IOSFODNN7"))
        }
        var dumped = ""
        dump(credentials, to: &dumped)
        #expect(!dumped.contains("zebra") && !dumped.contains("tango"))
    }
}

/// A MongoDB server that signs in with MONGODB-AWS: it sends a nonce extending the client's and an STS host, then checks
/// the client's signature with the secret access key it knows, as STS would.
struct ScriptedAWSServer: MongoCommandHandler {
    static let accessKeyID = "AKIAIOSFODNN7EXAMPLE"
    static let secret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

    let state: State

    init(_ configure: (inout State.Settings) -> Void = { _ in }) {
        var settings = State.Settings()
        configure(&settings)
        state = State(settings: settings)
    }

    func handle(_ command: BSONDocument) async -> BSONDocument {
        await state.handle(command)
    }

    func connector(services: SignInServices = SignInServices()) -> MongoClientConnector {
        var connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: self), dnsResolver: StaticDNSResolver(), appVersion: "9.9.9")
        connector.signInServices = services
        return connector
    }

    actor State {
        struct Settings: Sendable {
            var stsHost = "sts.amazonaws.com"
            var sessionToken: String?
            var tampersNonce = false
            var reportsARN = true
        }

        let settings: Settings
        private(set) var commands: [BSONDocument] = []
        private(set) var signIns = 0
        private var conversations: [Int32: [UInt8]] = [:]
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
                return start(command)
            case "saslContinue":
                return finish(command)
            case "connectionStatus":
                let users: [BSONValue] = settings.reportsARN
                    ? [.document(["user": .string("arn:aws:iam::123456789012:user/alice"), "db": .string("$external")])] : []
                return ["authInfo": .document(["authenticatedUsers": .array(users), "authenticatedUserRoles": .array([])]), "ok": .double(1)]
            case "buildInfo":
                return ["version": .string("8.0.4"), "ok": .double(1)]
            case "listDatabases":
                return ["databases": .array([]), "totalSize": .int64(0), "ok": .double(1)]
            default:
                return ["ok": .double(1)]
            }
        }

        private func start(_ command: BSONDocument) -> BSONDocument {
            guard command["mechanism"] == .string("MONGODB-AWS"), let first = try? BSONDocument(bsonBytes: AuthTestSupport.bytes(command["payload"])),
                  first["p"] == .int32(110), case let clientNonce = AuthTestSupport.bytes(first["r"]), clientNonce.count == 32
            else { return AuthTestSupport.failure(2, "BadValue", "bad client-first message") }
            var serverNonce = clientNonce + (0..<32).map { _ in UInt8.random(in: 0...255) }
            if settings.tampersNonce { serverNonce[0] ^= 0xFF }
            let id = nextConversation
            nextConversation += 1
            conversations[id] = serverNonce
            let payload: BSONDocument = ["s": AuthTestSupport.binary(serverNonce), "h": .string(settings.stsHost)]
            return ["conversationId": .int32(id), "done": .bool(false), "payload": AuthTestSupport.binary((try? payload.bsonBytes()) ?? []), "ok": .double(1)]
        }

        private func finish(_ command: BSONDocument) -> BSONDocument {
            guard case .int32(let id)? = command["conversationId"], let serverNonce = conversations.removeValue(forKey: id),
                  let final = try? BSONDocument(bsonBytes: AuthTestSupport.bytes(command["payload"])),
                  let authorization = final["a"]?.stringValue, let dateText = final["d"]?.stringValue, let date = Self.date(dateText)
            else { return AuthTestSupport.failure(17, "ProtocolError", "bad client-final message") }
            let token = final["t"]?.stringValue
            guard token == settings.sessionToken, let region = try? AWSConversation.region(forHost: settings.stsHost) else {
                return AuthTestSupport.failure(18, "AuthenticationFailed", "Authentication failed.")
            }
            let request = AWSConversation.signedRequest(host: settings.stsHost, serverNonce: serverNonce, sessionToken: token, date: date)
            let scope = AWSSignatureV4.Scope(date: date, region: region, service: "sts")
            let expected = AWSSignatureV4.authorization(for: request, accessKeyID: ScriptedAWSServer.accessKeyID, secretAccessKey: ScriptedAWSServer.secret, scope: scope)
            guard authorization == expected else { return AuthTestSupport.failure(18, "AuthenticationFailed", "Authentication failed.") }
            signIns += 1
            return ["conversationId": .int32(id), "done": .bool(true), "payload": AuthTestSupport.binary([]), "ok": .double(1)]
        }

        private static func date(_ text: String) -> Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            return formatter.date(from: text)
        }
    }
}

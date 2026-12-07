import Foundation
import Testing
@testable import PuggleDBKit

/// Redshift's own messages and the client's pieces that need no server: the SHA-256 digest exchange, the identity
/// provider token, the sign-in exchange's answers, the startup parameters, the SSL modes, the result reader and the
/// sign-in errors.
@Suite("Amazon Redshift wire and sign-in pieces")
struct RedshiftWireTests {
    private static let place = "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439"

    // MARK: The SHA-256 digest exchange

    @Test("The SHA-256 digest is SHA-256(SHA-256(password ‖ salt) ‖ server nonce ‖ client nonce), as computed apart from the client: catches a digest of the wrong pieces or order")
    func digestVector() {
        let digest = RedshiftPasswordDigest.digest(password: "Puggle-Sha-1", salt: Array(0..<32), serverNonce: Array("server-nonce-0001".utf8),
                                                   clientNonce: Array("1765100000000".utf8))
        #expect(digest.map { String(format: "%02x", $0) }.joined() == "b718d8fee7c144a31331138c98b119b72672e622cd69a8745f9324aaeb195431")
    }

    @Test("The client's nonce is the Unix time in milliseconds as decimal digits: catches seconds, or a fraction")
    func clientNonce() {
        #expect(String(decoding: RedshiftPasswordDigest.clientNonce(at: Date(timeIntervalSince1970: 1_765_100_000.123_9)), as: UTF8.self) == "1765100000123")
    }

    @Test("Request 13 is read as its algorithm, salt and server nonce, a body that can't be read as an unknown request, and request 14 as a token request: catches a misread length")
    func decodesRequests() throws {
        func request(_ code: Int32, _ build: (inout PGMessageWriter) -> Void) throws -> PGAuthenticationRequest? {
            var writer = PGMessageWriter(UInt8(ascii: "R"))
            writer.int32(code)
            build(&writer)
            var decoder = PGMessageDecoder()
            decoder.append(writer.finished())
            guard case .authentication(let request) = try decoder.next() else { return nil }
            return request
        }
        let digest = try request(13) { writer in
            writer.int32(0)
            writer.int32(3)
            writer.raw([1, 2, 3])
            writer.int32(2)
            writer.raw([9, 9])
        }
        #expect(digest == .digestPassword(algorithm: 0, salt: [1, 2, 3], serverNonce: [9, 9]))
        let cut = try request(13) { writer in
            writer.int32(0)
            writer.int32(40)
            writer.raw([1, 2])
        }
        #expect(cut == .unknown(13))
        #expect(try request(14) { _ in } == .identityProviderToken)
    }

    @Test("The digest answer is `d` with the digest and the nonce, each after its length and without a NUL; the token answer is `i` with the token and a NUL")
    func answers() {
        let digest = PGFrontend.digestPassword(digest: [0xAA, 0xBB], clientNonce: Array("17".utf8))
        #expect(digest == [UInt8(ascii: "d"), 0, 0, 0, 16, 0, 0, 0, 2, 0xAA, 0xBB, 0, 0, 0, 2, UInt8(ascii: "1"), UInt8(ascii: "7")])
        let token = PGFrontend.identityProviderToken("ab")
        #expect(token == [UInt8(ascii: "i"), 0, 0, 0, 7, UInt8(ascii: "a"), UInt8(ascii: "b"), 0])
    }

    @Test("PostgreSQL's own sign-in still refuses requests 13 and 14 as methods it doesn't know: catches Redshift's sign-ins leaking into PostgreSQL connections")
    func postgresRefusesRedshiftRequests() async {
        let exchange = PGSignInExchange(credentials: PGSignInExchange.Credentials(method: .password, user: "alice", password: "secret"), usesTLS: true,
                                        serverCertificate: nil)
        let place = "db.example.com:5432"
        await #expect(throws: DatabaseError.configuration(message: "db.example.com:5432 asks for a sign-in method PuggleDB doesn’t know (13).")) {
            try await exchange.respond(to: .digestPassword(algorithm: 0, salt: [], serverNonce: []), place: place)
        }
        await #expect(throws: DatabaseError.configuration(message: "db.example.com:5432 asks for a sign-in method PuggleDB doesn’t know (14).")) {
            try await exchange.respond(to: .identityProviderToken, place: place)
        }
    }

    // MARK: The sign-in exchange

    private static let password = RedshiftCredential.password(RedshiftPasswordCredential(user: "puggle", password: "Puggle-Sha-1"))
    private static let token = RedshiftCredential.identityProviderToken(RedshiftIdentityProviderToken(token: "tok-123", identityProviderType: "AzureAD",
                                                                                                     providerName: "puggle_entra"))

    @Test("A password answers MD5, the SHA-256 digest and a cleartext request as each asks, and says how it signed in")
    func passwordAnswers() throws {
        let nonce = Array("1765100000000".utf8)
        let md5 = RedshiftSignInExchange(credential: Self.password, usesTLS: false, clientNonce: { nonce })
        #expect(try md5.respond(to: .md5Password(salt: [9, 8, 7, 6]), place: Self.place) == PGFrontend.password(PGMD5.response(user: "puggle", password: "Puggle-Sha-1", salt: [9, 8, 7, 6])))
        _ = try md5.respond(to: .ok, place: Self.place)
        #expect(md5.method == .md5)
        let sha = RedshiftSignInExchange(credential: Self.password, usesTLS: false, clientNonce: { nonce })
        let answer = try sha.respond(to: .digestPassword(algorithm: 0, salt: Array(0..<32), serverNonce: Array("server-nonce-0001".utf8)), place: Self.place)
        #expect(answer == PGFrontend.digestPassword(digest: RedshiftPasswordDigest.digest(password: "Puggle-Sha-1", salt: Array(0..<32),
                                                                                           serverNonce: Array("server-nonce-0001".utf8), clientNonce: nonce),
                                                    clientNonce: nonce))
        #expect(sha.method == .sha256Digest)
        let clear = RedshiftSignInExchange(credential: Self.password, usesTLS: true)
        #expect(try clear.respond(to: .cleartextPassword, place: Self.place) == PGFrontend.password("Puggle-Sha-1"))
        #expect(clear.method == .cleartextPassword)
    }

    @Test("A digest with an algorithm other than SHA-256, a token asked of a password, a password asked of a token, a token without TLS and an empty password are each refused with a sentence, before anything is sent")
    func refusals() {
        let password = RedshiftSignInExchange(credential: Self.password, usesTLS: true)
        #expect(throws: DatabaseError.configuration(message: "\(Self.place) asked for the password hashed with an algorithm PuggleDB doesn’t know (1). Only SHA-256 (0) is supported.")) {
            try password.respond(to: .digestPassword(algorithm: 1, salt: [1], serverNonce: [2]), place: Self.place)
        }
        #expect(throws: DatabaseError.self) { try password.respond(to: .identityProviderToken, place: Self.place) }
        let token = RedshiftSignInExchange(credential: Self.token, usesTLS: true)
        #expect(throws: DatabaseError.self) { try token.respond(to: .md5Password(salt: [1, 2, 3, 4]), place: Self.place) }
        let plain = RedshiftSignInExchange(credential: Self.token, usesTLS: false)
        #expect(throws: DatabaseError.configuration(message: "PuggleDB sends an identity provider’s token only over TLS, and this connection has none. Choose the SSL mode require, verify-ca or verify-full.")) {
            try plain.respond(to: .identityProviderToken, place: Self.place)
        }
        let empty = RedshiftSignInExchange(credential: .password(RedshiftPasswordCredential(user: "puggle", password: "")), usesTLS: true)
        #expect(throws: DatabaseError.configuration(message: "Amazon Redshift asked for the password for puggle. Enter it in the connection’s settings.")) {
            try empty.respond(to: .cleartextPassword, place: Self.place)
        }
    }

    @Test("A token answers request 14 over TLS; the startup names the profile's user only when there is one, then what the token is")
    func tokenAnswer() throws {
        let exchange = RedshiftSignInExchange(credential: Self.token, usesTLS: true)
        #expect(try exchange.respond(to: .identityProviderToken, place: Self.place) == PGFrontend.identityProviderToken("tok-123"))
        #expect(exchange.method == .identityProviderToken)
        #expect(RedshiftSignInExchange.startupUser(for: Self.token, profileUser: " ") == "")
        #expect(RedshiftSignInExchange.startupUser(for: Self.token, profileUser: "alice") == "alice")
        #expect(RedshiftSignInExchange.startupUser(for: Self.password, profileUser: "alice") == "puggle")
    }

    // MARK: Startup and SSL modes

    private static func factory(_ profile: RedshiftProfile, credentials: any RedshiftCredentialProvider = RedshiftTestCredentials([]))
        throws -> RedshiftConnectionFactory {
        RedshiftConnectionFactory(profile: profile, host: "127.0.0.1", port: 5439, tls: try RedshiftTLSPlan(profile: profile, secrets: ConnectionSecrets()),
                                  streams: RedshiftStreamOpener(), credentials: credentials, applicationName: "PuggleDB test", connectTimeout: nil)
    }

    @Test("The startup sends the user, database, application name, UTF-8, ISO dates and every float digit, and for a token what the token is, without a user when the profile has none: catches a protocol version Redshift would answer in its extended form")
    func startupParameters() throws {
        let profile = RedshiftProfile(host: "127.0.0.1", user: "")
        let factory = try Self.factory(profile)
        let password = factory.startupParameters(database: "dev", credential: Self.password)
        #expect(password.map(\.0) == ["user", "database", "application_name", "client_encoding", "DateStyle", "extra_float_digits"])
        #expect(password.map(\.1) == ["puggle", "dev", "PuggleDB test", "UTF8", "ISO", "2"])
        let token = factory.startupParameters(database: "dev", credential: Self.token)
        #expect(token.map(\.0) == ["database", "application_name", "client_encoding", "DateStyle", "extra_float_digits", "idp_type", "provider_name"])
        #expect(!token.contains { $0.0 == "client_protocol_version" })
    }

    @Test("The session's settings are the query group as a literal (backslashes doubled) and the statement timeout in milliseconds; none without them")
    func setupSQL() throws {
        var profile = RedshiftProfile(host: "127.0.0.1", user: "puggle")
        #expect(try Self.factory(profile).setupSQL == nil)
        profile.queryGroup = " it's\\reports "
        profile.statementTimeoutSeconds = 90
        #expect(try Self.factory(profile).setupSQL == "SET query_group TO 'it''s\\\\reports'; SET statement_timeout TO 90000")
    }

    @Test("Each SSL mode's first attempt and fallback: disable and allow start plain, prefer tries TLS that isn't required, require and verify-* require it; a token sign-in needs TLS; no ALPN is offered")
    func sslModes() throws {
        for mode in PostgresSSLMode.allCases {
            let plan = try RedshiftTLSPlan(profile: RedshiftProfile(sslMode: mode), secrets: ConnectionSecrets())
            switch mode {
            case .disable:
                #expect(plan.first == nil && plan.required == nil)
            case .allow:
                #expect(plan.first == nil && plan.required?.isRequired == true)
            case .prefer:
                #expect(plan.first?.isRequired == false)
            case .require, .verifyCA, .verifyFull:
                #expect(plan.first?.isRequired == true)
            }
            #expect(plan.first?.applicationProtocols.isEmpty ?? true, "\(mode)")
            #expect(!plan.signInNeedsTLS)
        }
        let token = try RedshiftTLSPlan(profile: RedshiftProfile(authentication: .identityProviderToken(RedshiftTokenSettings())), secrets: ConnectionSecrets())
        #expect(token.signInNeedsTLS)
        let identityCenter = RedshiftAuthentication.browserSSO(RedshiftSSOSettings(kind: .identityCenter))
        #expect(RedshiftTLSPlan.signInSendsToken(identityCenter))
        #expect(!RedshiftTLSPlan.signInSendsToken(.browserSSO(RedshiftSSOSettings(kind: .saml))))
    }

    @Test("The login timeout is none for 0 and at least 2 seconds otherwise; keepalives are off when the profile turns them off")
    func timeouts() {
        var profile = RedshiftProfile()
        profile.loginTimeoutSeconds = 0
        #expect(RedshiftConnectionFactory.connectTimeout(profile) == nil)
        profile.loginTimeoutSeconds = 1
        #expect(RedshiftConnectionFactory.connectTimeout(profile) == .seconds(2))
        profile.usesKeepalives = false
        #expect(RedshiftStreamOpener.keepalive(of: profile) == 0)
        profile.usesKeepalives = true
        profile.keepaliveIdleSeconds = 45
        #expect(RedshiftStreamOpener.keepalive(of: profile) == 45)
    }

    // MARK: Results

    @Test("Command tags count rows in words; tags without a count give nothing")
    func tags() {
        #expect(RedshiftResultReader.count(inTag: "INSERT 0 3")! == (3, "3 rows inserted"))
        #expect(RedshiftResultReader.count(inTag: "UPDATE 1")! == (1, "1 row updated"))
        #expect(RedshiftResultReader.count(inTag: "DELETE 0")! == (0, "0 rows deleted"))
        #expect(RedshiftResultReader.count(inTag: "SELECT 12")! == (12, "12 rows"))
        #expect(RedshiftResultReader.count(inTag: "CREATE TABLE") == nil)
        #expect(RedshiftResultReader.count(inTag: "COPY") == nil)
    }

    @Test("Long values are cut at the limit in characters, VARBYTE's hex at the limit in bytes, and numbers, dates and intervals never")
    func cutting() {
        #expect(RedshiftResultReader.cut("abcdef", category: .text, limit: 4) == ("abcd", true))
        #expect(RedshiftResultReader.cut("abc", category: .text, limit: 4) == ("abc", false))
        #expect(RedshiftResultReader.cut("0011223344", category: .binary, limit: 2) == ("0011", true))
        #expect(RedshiftResultReader.cut("123456789.123", category: .decimal, limit: 4) == ("123456789.123", false))
        #expect(RedshiftResultReader.cut("1 year 2 mons", category: .interval, limit: 4) == ("1 year 2 mons", false))
    }

    @Test("Redshift's release is read from version()'s text; a setting is on as Redshift shows it")
    func facts() {
        let banner = "PostgreSQL 8.0.2 on i686-pc-linux-gnu, compiled by GCC gcc (GCC) 3.4.2 20041017 (Red Hat 3.4.2-6.fc3), Redshift 1.0.77467"
        #expect(RedshiftServerFacts.version(from: banner) == "1.0.77467")
        #expect(RedshiftServerFacts.version(from: "PostgreSQL 17.2") == "")
        #expect(RedshiftServerFacts.isOn("on") && RedshiftServerFacts.isOn(" TRUE "))
        #expect(!RedshiftServerFacts.isOn("off") && !RedshiftServerFacts.isOn(nil))
        #expect(RedshiftClientSession.describe(version: "1.0.77467", deployment: .serverless) == "Amazon Redshift Serverless 1.0.77467")
        #expect(RedshiftClientSession.describe(version: "", deployment: .provisioned) == "Amazon Redshift")
    }

    // MARK: Refused sign-ins

    @Test("Refused sign-ins in Redshift's words: a wrong password, IAM's temporary users, a token, a missing database, a cluster not taking connections, a full one, and only-encrypted connections")
    func signInErrors() {
        func describe(_ code: String, _ message: String, user: String = "puggle", credential: RedshiftCredential = Self.password,
                      deployment: RedshiftDeployment = .provisioned) -> String? {
            RedshiftSignInErrors.describe(PGNotice(severity: "FATAL", code: code, message: message), user: user, credential: credential, database: "sales",
                                          place: Self.place, deployment: deployment).errorDescription
        }
        #expect(describe("28000", "password authentication failed for user \"puggle\"")
            == "Amazon Redshift refused the password for puggle: it’s wrong, or puggle can’t sign in with a password.")
        for user in ["IAM:puggle", "IAMA:puggle", "IAMR:analyst"] {
            #expect(describe("28000", "password authentication failed for user \"\(user)\"", user: user)
                == "Amazon Redshift refused the temporary credentials for \(user): password authentication failed for user \"\(user)\".")
            #expect(RedshiftSignInErrors.isTemporaryUser(user))
        }
        #expect(describe("28000", "Invalid token", user: "", credential: Self.token) == "Amazon Redshift refused the identity provider’s token: Invalid token.")
        #expect(describe("3D000", "database \"sales\" does not exist") == "There’s no database sales on \(Self.place). Check the database name.")
        #expect(describe("57P03", "the database system is starting up")
            == "\(Self.place) isn’t taking connections right now (the database system is starting up): the cluster may be resuming, rebooting or resizing. Try again in a moment.")
        #expect(describe("57P03", "the database system is starting up", deployment: .serverless)?.contains("the workgroup may still be starting") == true)
        #expect(describe("53300", "too many connections")?.hasPrefix("\(Self.place) has no room for another connection") == true)
        let encrypted = PGNotice(severity: "FATAL", code: "28000", message: "no pg_hba.conf entry for host \"::ffff:10.0.0.1\", user \"puggle\", database \"dev\", SSL off")
        #expect(RedshiftSignInErrors.requiresTLS(encrypted) && !RedshiftSignInErrors.refusesCredential(encrypted))
        #expect(RedshiftSignInErrors.isFull(PGNotice(severity: "FATAL", code: "53300", message: "too many connections")))
    }
}

/// Hands out the credentials a test chooses: the first until Redshift refuses it, then the next. Counts what it's asked.
actor RedshiftTestCredentials: RedshiftCredentialProvider {
    private var credentials: [RedshiftCredential]
    /// What `endpoint()` gives, as a sign-in with an IAM role's credentials would look it up; nil for none.
    private let foundEndpoint: (host: String, port: Int)?
    private(set) var asked = 0
    private(set) var refusals = 0
    /// How many times the endpoint was asked for, and how many credentials had been asked for by then.
    private(set) var endpointAsks: [Int] = []

    init(_ credentials: [RedshiftCredential], endpoint: (host: String, port: Int)? = nil) {
        self.credentials = credentials
        foundEndpoint = endpoint
    }

    func endpoint() async throws -> (host: String, port: Int)? {
        endpointAsks.append(asked)
        return foundEndpoint
    }

    func credential(for database: String) async throws -> RedshiftCredential {
        asked += 1
        guard let first = credentials.first else {
            throw DatabaseError.configuration(message: "The test gave no credential.")
        }
        return first
    }

    func credentialRefused() async {
        refusals += 1
        if credentials.count > 1 { credentials.removeFirst() }
    }

    /// A password credential.
    static func password(_ password: String, user: String = "puggle") -> RedshiftCredential {
        .password(RedshiftPasswordCredential(user: user, password: password))
    }
}

import CryptoKit
import Darwin
import Foundation
import Testing
@testable import PuggleDBKit

/// MONGODB-OIDC's browser sign-in against a mock identity provider on 127.0.0.1 and a scripted deployment that checks
/// the tokens it issued: discovery, PKCE, the redirect, the code exchange, the two-step conversation, caching across
/// connections, expiry with the refresh token or the browser again, and every refusal along the way.
@Suite("MONGODB-OIDC", .timeLimit(.minutes(1)))
struct OIDCTests {
    // MARK: The spec's messages

    @Test("The JWT and principal payloads and the IdpInfo reply match the spec's examples byte for byte")
    func specPayloads() throws {
        #expect(Data(OIDCMessages.jwtStep(OIDCToken("abcd1234"))).base64EncodedString() == "FwAAAAJqd3QACQAAAGFiY2QxMjM0AAA=")
        #expect(Data(OIDCMessages.principalStep(username: "myidp")).base64EncodedString() == "EgAAAAJuAAYAAABteWlkcAAA")
        #expect(OIDCMessages.principalStep(username: "") == [5, 0, 0, 0, 0])
        let idpInfo = [UInt8](Data(
            base64Encoded: "WQAAAAJpc3N1ZXIADwAAAGh0dHBzOi8vaXNzdWVyAAJjbGllbnRJZAAFAAAAYWJjZAAEcmVxdWVzdFNjb3BlcwAXAAAAAjAAAgAAAGEAAjEAAgAAAGIAAAA="
        )!)
        #expect(try OIDCProviderInfo(idpInfo: idpInfo) == OIDCProviderInfo(issuer: URL(string: "https://issuer")!, clientID: "abcd", scopes: ["a", "b"]))
    }

    @Test("IdpInfo without a client ID reads as such, and without an issuer address is refused")
    func providerInfo() throws {
        let noClient: BSONDocument = ["issuer": .string("https://login.example.com")]
        #expect(try OIDCProviderInfo(idpInfo: noClient.bsonBytes()).clientID == nil)
        let noIssuer: BSONDocument = ["clientId": .string("abcd")]
        #expect(throws: OIDCAuthenticationError.self) { try OIDCProviderInfo(idpInfo: noIssuer.bsonBytes()) }
    }

    struct HostCase: Sendable, CustomTestStringConvertible {
        var host: String
        var patterns: [String]
        var allowed: Bool
        var testDescription: String { "\(host) in \(patterns)" }
    }

    static let hostCases: [HostCase] = [
        HostCase(host: "cluster0.abcde.mongodb.net", patterns: Authentication.defaultAllowedHosts, allowed: true),
        HostCase(host: "a.b.mongodb.net", patterns: Authentication.defaultAllowedHosts, allowed: true),
        HostCase(host: "CLUSTER0.MONGODB.NET.", patterns: Authentication.defaultAllowedHosts, allowed: true),
        HostCase(host: "mongodb.net", patterns: Authentication.defaultAllowedHosts, allowed: false),
        HostCase(host: "evilmongodb.net", patterns: Authentication.defaultAllowedHosts, allowed: false),
        HostCase(host: "mongodb.net.evil.com", patterns: Authentication.defaultAllowedHosts, allowed: false),
        HostCase(host: "db.mongo.com", patterns: Authentication.defaultAllowedHosts, allowed: true),
        HostCase(host: "localhost", patterns: Authentication.defaultAllowedHosts, allowed: true),
        HostCase(host: "127.0.0.1", patterns: Authentication.defaultAllowedHosts, allowed: true),
        HostCase(host: "::1", patterns: Authentication.defaultAllowedHosts, allowed: true),
        HostCase(host: "127.0.0.2", patterns: Authentication.defaultAllowedHosts, allowed: false),
        HostCase(host: "db.example.com", patterns: Authentication.defaultAllowedHosts, allowed: false),
        HostCase(host: "db.example.com", patterns: ["*.example.com"], allowed: true),
        HostCase(host: "example.com", patterns: ["*.example.com"], allowed: false),
        HostCase(host: "db.example.com", patterns: ["db.example.com"], allowed: true),
        HostCase(host: "other.example.com", patterns: ["db.example.com"], allowed: false),
        HostCase(host: "db.example.com", patterns: ["*."], allowed: false),
    ]

    @Test("ALLOWED_HOSTS: exact names, and *. for any subdomain below the domain only: catches a token sent to a look-alike host",
          arguments: hostCases)
    func allowedHosts(_ testCase: HostCase) {
        #expect(OIDCAllowedHosts.allows(testCase.host, patterns: testCase.patterns) == testCase.allowed)
    }

    @Test("ALLOWED_HOSTS is read as a comma-separated list; unset or empty means the spec's defaults")
    func allowedHostsProperty() {
        #expect(OIDCAllowedHosts.patterns(from: " *.example.com, db.internal ,") == ["*.example.com", "db.internal"])
        #expect(OIDCAllowedHosts.patterns(from: nil) == Authentication.defaultAllowedHosts)
        #expect(OIDCAllowedHosts.patterns(from: " ") == Authentication.defaultAllowedHosts)
        #expect(Authentication.defaultAllowedHosts.contains("*.mongo.com"))
    }

    @Test("PKCE's S256 challenge matches RFC 7636's example, and verifiers and states are 43 URL-safe characters")
    func pkce() {
        #expect(OIDCBrowserFlow.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let verifiers = (0..<10).map { _ in OIDCBrowserFlow.randomURLSafeString() }
        #expect(Set(verifiers).count == 10)
        #expect(verifiers.allSatisfy { $0.count == 43 && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } })
    }

    @Test("The sign-in page's address carries the code flow's parameters after any query of the provider's own")
    func authorizationURL() throws {
        let url = OIDCBrowserFlow.authorizationURL(
            URL(string: "https://login.example.com/authorize?p=signin")!, clientID: "client 1", redirectURI: "http://localhost:27097/redirect",
            scopes: ["openid", "read:db"], state: "state-1", challenge: "challenge-1"
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.queryItems?.map(\.name) == [
            "p", "response_type", "client_id", "redirect_uri", "scope", "state", "code_challenge", "code_challenge_method",
        ])
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(items["client_id"] == "client 1")
        #expect(items["redirect_uri"] == "http://localhost:27097/redirect")
        #expect(items["scope"] == "openid read:db")
        #expect(items["code_challenge_method"] == "S256")
        #expect(OIDCBrowserFlow.defaultRedirectPort == 27097)
        #expect(OIDCBrowserFlow.defaultTimeout == .seconds(300))
    }

    // MARK: Signing in

    @Test("A whole sign-in: the person is asked, discovery, the browser, the redirect, PKCE checked, then the access token ends the two-step conversation")
    func signIn() async throws {
        let setup = try await Setup.start()
        let steps = AuthTestSupport.StepLog()
        _ = try await setup.connector.test(try setup.request()) { steps.record($0) }
        #expect(steps.last(.authenticating)?.detail == "Signed in with your identity provider (\(setup.provider.issuer)).")
        #expect(setup.browser.confirmations.count == 1)
        #expect(setup.browser.confirmations.first?.connection == "Orders")
        #expect(setup.browser.confirmations.first?.provider.clientID == "puggle-test-client")
        #expect(setup.browser.opened.count == 1)
        #expect(setup.browser.shownPages.first?.contains("Signed in to PuggleDB. You can close this window.") == true)
        #expect(await setup.provider.authorizations == 1)
        #expect(await setup.provider.codeExchanges == 1)
        let query = try #require(await setup.provider.authorizationQueries.first)
        #expect(query["response_type"] == "code")
        #expect(query["code_challenge_method"] == "S256")
        #expect(query["scope"] == "openid read:db offline_access")
        #expect(query["redirect_uri"]?.hasPrefix("http://localhost:") == true)
        #expect(query["redirect_uri"]?.hasSuffix("/redirect") == true)
        #expect(await setup.deployment.principalNames == ["alice"])
        #expect(await setup.deployment.twoStepSignIns == 1)
        let start = try #require(await setup.deployment.commands(named: "saslStart").first)
        #expect(start.keys == ["saslStart", "mechanism", "payload", "$db"])
        #expect(start["$db"] == .string("$external"))
    }

    @Test("A second connect reuses the token: no question, no browser, and the hello signs in speculatively")
    func caching() async throws {
        let setup = try await Setup.start()
        let request = try setup.request()
        let first = try await setup.connector.connect(request)
        await first.disconnect()
        let second = try await setup.connector.connect(request)
        _ = try await second.runCommand(["ping": .int32(1)], on: "admin")
        await second.disconnect()
        #expect(setup.browser.confirmations.count == 1)
        #expect(setup.browser.opened.count == 1)
        #expect(await setup.deployment.speculativeSignIns >= 1)
        #expect(await setup.provider.authorizations == 1)
    }

    @Test("Connections opened together sign the person in once: catches a browser window per pooled connection")
    func concurrentSignIns() async throws {
        let setup = try await Setup.start()
        let request = try setup.request()
        let connector = setup.connector
        async let first = connector.connect(request)
        async let second = connector.connect(request)
        let sessions = try await [first, second]
        #expect(setup.browser.opened.count == 1)
        #expect(setup.browser.confirmations.count == 1)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask { _ = try await sessions[0].runCommand(["ping": .int32(1)], on: "admin") }
            }
            try await group.waitForAll()
        }
        #expect(setup.browser.opened.count == 1)
        for session in sessions { await session.disconnect() }
    }

    @Test("When the token expires (ReauthenticationRequired) the refresh token gets a new one, and the command runs again")
    func expiryRefreshes() async throws {
        let setup = try await Setup.start()
        let session = try await setup.connector.connect(try setup.request())
        _ = try await session.runCommand(["ping": .int32(1)], on: "admin")
        await setup.deployment.expireAll()
        let reply = try await session.runCommand(["ping": .int32(1)], on: "admin")
        #expect(reply.isOK)
        #expect(await setup.deployment.reauthenticationRequests == 1)
        #expect(await setup.provider.refreshes == 1)
        #expect(await setup.deployment.oneStepSignIns == 1)
        #expect(setup.browser.opened.count == 1)
        #expect(setup.browser.confirmations.count == 1)
        await session.disconnect()
    }

    @Test("Without a refresh token, an expired token sends the person to the browser again, without asking again")
    func expiryWithoutRefreshToken() async throws {
        let setup = try await Setup.start(issuesRefreshTokens: false)
        let session = try await setup.connector.connect(try setup.request())
        await setup.deployment.expireAll()
        _ = try await session.runCommand(["ping": .int32(1)], on: "admin")
        #expect(setup.browser.opened.count == 2)
        #expect(setup.browser.confirmations.count == 1)
        #expect(await setup.provider.refreshes == 0)
        #expect(await setup.deployment.twoStepSignIns == 2)
        await session.disconnect()
    }

    @Test("A refresh token the provider no longer takes falls back to the browser")
    func revokedRefreshToken() async throws {
        let setup = try await Setup.start()
        let session = try await setup.connector.connect(try setup.request())
        await setup.provider.revokeRefreshTokens()
        await setup.deployment.expireAll()
        _ = try await session.runCommand(["ping": .int32(1)], on: "admin")
        #expect(setup.browser.opened.count == 2)
        await session.disconnect()
    }

    @Test("A refresh token the provider refused is dropped once the browser signs in again without one: catches trying it at every expiry")
    func refusedRefreshTokenDropped() async throws {
        let setup = try await Setup.start()
        let session = try await setup.connector.connect(try setup.request())
        await setup.provider.revokeRefreshTokens()
        await setup.provider.setIssuesRefreshTokens(false)
        await setup.deployment.expireAll()
        _ = try await session.runCommand(["ping": .int32(1)], on: "admin")
        await setup.deployment.expireAll()
        _ = try await session.runCommand(["ping": .int32(1)], on: "admin")
        #expect(await setup.provider.refreshAttempts == 1)
        #expect(setup.browser.opened.count == 3)
        await session.disconnect()
    }

    @Test("Expired tokens on several pooled connections are refreshed once: catches a refresh, or a browser window, per connection")
    func poolReauthenticatesOnce() async throws {
        let setup = try await Setup.start()
        let session = try await setup.connector.connect(try setup.request())
        try await Self.pingTogether(session, times: 4)
        #expect(await setup.deployment.signedInConnections > 1)
        await setup.deployment.expireAll()
        try await Self.pingTogether(session, times: 4)
        #expect(await setup.deployment.reauthenticationRequests > 1)
        #expect(await setup.provider.refreshes == 1)
        #expect(setup.browser.opened.count == 1)
        await session.disconnect()
    }

    private static func pingTogether(_ session: any MongoSession, times: Int) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<times {
                group.addTask { _ = try await session.runCommand(["ping": .int32(1)], on: "admin") }
            }
            try await group.waitForAll()
        }
    }

    @Test("A fresh token the server refuses is reported and not kept: catches the next connection trying it again")
    func refusedToken() async throws {
        let setup = try await Setup.start(issuesRefreshTokens: false)
        await setup.deployment.setRejectsTokens(true)
        let error = try await #require(throws: DatabaseError.self) { _ = try await setup.connector.connect(try setup.request()) }
        #expect(error.isAuthenticationFailure)
        #expect(error.errorDescription?.contains("the server didn’t accept the identity provider’s token") == true)
        let key = OIDCSessions.CacheKey(connection: setup.profileID, endpoint: .hosts([HostAddress(host: "localhost")]), principal: "alice")
        #expect(await setup.connector.signInServices.oidcSessions.cache(for: key).accessToken == nil)
    }

    @Test("Saying no ends the attempt as cancelled, before the identity provider is contacted")
    func declined() async throws {
        let setup = try await Setup.start(browser: ScriptedBrowser(agrees: false))
        await #expect(throws: CancellationError.self) { _ = try await setup.connector.connect(try setup.request()) }
        #expect(setup.browser.confirmations.count == 1)
        #expect(setup.browser.opened.isEmpty)
        #expect(await setup.provider.discoveries == 0)
    }

    @Test("A host outside ALLOWED_HOSTS fails with how to allow it, before anything is sent or anyone asked; the property allows it")
    func hostNotAllowed() async throws {
        let setup = try await Setup.start()
        let refused = try setup.request(host: "db.example.com")
        let error = try await #require(throws: DatabaseError.self) { _ = try await setup.connector.connect(refused) }
        #expect(error.errorDescription?.contains("db.example.com isn’t one") == true)
        #expect(error.errorDescription?.contains("ALLOWED_HOSTS") == true)
        #expect(await setup.deployment.commands(named: "saslStart").isEmpty)
        #expect(setup.browser.confirmations.isEmpty)
        let allowed = try setup.request(host: "db.example.com") { $0.auth.properties[Authentication.Property.allowedHosts] = "*.example.com" }
        let session = try await setup.connector.connect(allowed)
        await session.disconnect()
    }

    @Test("A deployment whose IdpInfo has no client ID isn't set up for browser sign-in, and says so")
    func noClientID() async throws {
        let setup = try await Setup.start()
        await setup.deployment.setClientID(nil)
        await #expect(throws: DatabaseError.configuration(
            message: "This deployment isn’t set up for signing in with a browser: its identity provider settings have no client ID. Ask its administrator to add one."
        )) {
            _ = try await setup.connector.connect(try setup.request())
        }
        #expect(setup.browser.confirmations.isEmpty)
    }

    @Test("Discovery whose issuer differs from the server's is refused before the browser opens")
    func issuerMismatch() async throws {
        let setup = try await Setup.start(claimedIssuer: "https://impostor.example.com")
        let error = try await #require(throws: DatabaseError.self) { _ = try await setup.connector.connect(try setup.request()) }
        #expect(error.errorDescription == "The identity provider at \(setup.provider.issuer) says it’s https://impostor.example.com, so PuggleDB stopped signing in.")
        #expect(setup.browser.opened.isEmpty)
    }

    @Test("The provider sending the browser back with an error ends the sign-in with its description")
    func providerRefuses() async throws {
        let setup = try await Setup.start(deniesSignIn: true)
        await #expect(throws: DatabaseError.connection(message: "The identity provider didn’t sign you in: The person said no.")) {
            _ = try await setup.connector.connect(try setup.request())
        }
        #expect(setup.browser.shownPages.first?.contains("PuggleDB couldn’t sign in") == true)
    }

    @Test("A redirect port another app holds fails with a sentence naming it")
    func portInUse() async throws {
        let holder = try await TestHTTPServer.start { _ in .notFound }
        defer { holder.stop() }
        let setup = try await Setup.start(redirectPort: holder.port)
        await #expect(throws: DatabaseError.connection(
            message: "PuggleDB couldn’t wait for the browser on localhost port \(holder.port): another app is using it. Quit that app or finish its sign-in, then try again."
        )) {
            _ = try await setup.connector.connect(try setup.request())
        }
    }

    @Test("A sign-in nobody finishes times out with a sentence")
    func timeout() async throws {
        let setup = try await Setup.start(browser: ScriptedBrowser(finishesSignIn: false), timeout: .seconds(1))
        await #expect(throws: DatabaseError.connection(message: "The sign-in didn’t finish within 1 second. Try again, and finish signing in in the browser.")) {
            _ = try await setup.connector.connect(try setup.request())
        }
    }

    @Test("ENVIRONMENT, and a connector without a browser, are refused before connecting")
    func unsupportedSetups() async throws {
        let setup = try await Setup.start()
        let environment = try setup.request { $0.auth.properties[Authentication.Property.environment] = "azure" }
        let error = try await #require(throws: DatabaseError.self) { _ = try await setup.connector.connect(environment) }
        #expect(error.errorDescription?.hasPrefix("ENVIRONMENT:azure is for apps running on a cloud’s own machines.") == true)
        let noBrowser = NumberedTransportFactory(setup.deployment).connector(oidcSignIn: nil)
        await #expect(throws: DatabaseError.configuration(message: "Signing in with an identity provider needs a browser, which isn’t available here.")) {
            _ = try await noBrowser.connect(try setup.request())
        }
    }

    // MARK: Pieces

    @Test("The redirect listener answers a wrong state with an error page and keeps waiting for the right one")
    func redirectListener() async throws {
        let listener = OIDCRedirectListener(port: 0, state: "the-state")
        defer { listener.stop() }
        let port = try await listener.start()
        let session = URLSession(configuration: .ephemeral)
        let (_, wrong) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/redirect?code=stolen&state=other")!)
        #expect((wrong as? HTTPURLResponse)?.statusCode == 400)
        let (_, missing) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/favicon.ico")!)
        #expect((missing as? HTTPURLResponse)?.statusCode == 404)
        let (page, right) = try await session.data(from: URL(string: "http://localhost:\(port)/redirect?code=good&state=the-state")!)
        #expect((right as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: page, as: UTF8.self).contains("Signed in to PuggleDB. You can close this window."))
        #expect(try await listener.redirect(timeout: .seconds(5)) == OIDCRedirectListener.Redirect(code: "good", error: nil, errorDescription: nil))
    }

    @Test("Speculative sign-in carries the cached token only to an allowed host, as a one-step saslStart in $external")
    func speculative() async throws {
        let cache = OIDCTokenCache()
        let provider = OIDCProviderInfo(issuer: URL(string: "https://login.example.com")!, clientID: "abcd", scopes: [])
        _ = try await cache.signedIn(with: provider, using: StaticFlow(token: "cached-token"))
        let authenticator = Authenticator(
            mechanism: .oidc, username: "", password: "", source: "$external",
            oidc: OIDCSignInContext(cache: cache, flow: StaticFlow(token: "other"), allowedHosts: Authentication.defaultAllowedHosts)
        )
        #expect(await authenticator.speculativeAuthentication(for: ServerAddress(host: "db.example.org", port: 27017)) == nil)
        let speculative = try #require(await authenticator.speculativeAuthentication(for: ServerAddress(host: "localhost", port: 27017)))
        #expect(speculative.command.keys == ["saslStart", "mechanism", "payload", "db"])
        #expect(speculative.command["db"] == .string("$external"))
        #expect(AuthTestSupport.bytes(speculative.command["payload"]) == OIDCMessages.jwtStep(OIDCToken("cached-token")))
        let empty = Authenticator(
            mechanism: .oidc, username: "", password: "", source: "$external",
            oidc: OIDCSignInContext(cache: OIDCTokenCache(), flow: StaticFlow(token: "x"), allowedHosts: Authentication.defaultAllowedHosts)
        )
        #expect(await empty.speculativeAuthentication(for: ServerAddress(host: "localhost", port: 27017)) == nil)
    }

    @Test("Invalidating drops only the token it names: catches a connection throwing away a newer token another one got")
    func invalidation() async throws {
        let cache = OIDCTokenCache()
        let provider = OIDCProviderInfo(issuer: URL(string: "https://login.example.com")!, clientID: "abcd", scopes: [])
        _ = try await cache.signedIn(with: provider, using: StaticFlow(token: "newer"))
        await cache.invalidate(OIDCToken("older"))
        #expect(await cache.accessToken == OIDCToken("newer"))
        await cache.invalidate(OIDCToken("newer"))
        #expect(await cache.accessToken == nil)
    }

    @Test("Tokens print as ****: catches a token in a log or a description")
    func tokensDontPrint() {
        let token = OIDCToken("eyJzecret.zebra.quartz")
        var dumped = ""
        dump(token, to: &dumped)
        for text in [String(describing: token), String(reflecting: token), dumped, String(describing: OIDCTokens(accessToken: token, refreshToken: token))] {
            #expect(!text.contains("zebra"), "\(text)")
        }
    }
}

// MARK: - Test parts

/// A deployment, an identity provider and a browser, wired together.
private struct Setup {
    let deployment: OIDCDeploymentServer
    let provider: MockIdentityProvider
    let browser: ScriptedBrowser
    let connector: MongoClientConnector
    let profileID = ConnectionProfile.ID(UUID())

    static func start(
        browser: ScriptedBrowser = ScriptedBrowser(),
        issuesRefreshTokens: Bool = true,
        deniesSignIn: Bool = false,
        claimedIssuer: String? = nil,
        redirectPort: UInt16 = 0,
        timeout: Duration = .seconds(20)
    ) async throws -> Setup {
        let deployment = OIDCDeploymentServer()
        let provider = try await MockIdentityProvider.start(
            deployment: deployment, issuesRefreshTokens: issuesRefreshTokens, deniesSignIn: deniesSignIn, claimedIssuer: claimedIssuer
        )
        await deployment.setIssuer(provider.issuer)
        var services = SignInServices()
        services.oidcRedirectPort = redirectPort
        services.oidcTimeout = timeout
        let connector = NumberedTransportFactory(deployment).connector(oidcSignIn: browser, services: services)
        return Setup(deployment: deployment, provider: provider, browser: browser, connector: connector)
    }

    /// The same connection each time (so its tokens are shared), signing in as alice.
    func request(host: String = "localhost", configure: (inout ConnectionProfile) -> Void = { _ in }) throws -> ConnectionRequest {
        try AuthTestSupport.request("mongodb://alice@\(host)/?authMechanism=MONGODB-OIDC") { profile in
            profile.id = profileID
            configure(&profile)
        }
    }
}

/// A human flow that hands out a fixed token.
private struct StaticFlow: OIDCHumanFlow {
    let token: String

    func tokens(for provider: OIDCProviderInfo, refreshToken: OIDCToken?) async throws -> OIDCTokens {
        OIDCTokens(accessToken: OIDCToken(token), refreshToken: nil)
    }
}

/// An OpenID Connect identity provider on 127.0.0.1: discovery, an authorization endpoint that signs the person in at
/// once and sends the browser back with a code, and a token endpoint that checks the PKCE verifier against the
/// challenge and tells the deployment which access tokens it issued.
actor MockIdentityProvider {
    static let clientID = "puggle-test-client"

    let deployment: OIDCDeploymentServer
    private(set) var issuesRefreshTokens: Bool
    let deniesSignIn: Bool
    let claimedIssuer: String?
    nonisolated let issuer: String
    private var http: TestHTTPServer?
    private(set) var discoveries = 0
    private(set) var authorizations = 0
    private(set) var codeExchanges = 0
    private(set) var refreshes = 0
    /// Refresh grants asked for, refused ones included.
    private(set) var refreshAttempts = 0
    private(set) var authorizationQueries: [[String: String]] = []
    private var codes: [String: (challenge: String, redirectURI: String)] = [:]
    private var refreshTokens: Set<String> = []
    private var issued = 0

    private init(deployment: OIDCDeploymentServer, issuer: String, issuesRefreshTokens: Bool, deniesSignIn: Bool, claimedIssuer: String?) {
        self.deployment = deployment
        self.issuer = issuer
        self.issuesRefreshTokens = issuesRefreshTokens
        self.deniesSignIn = deniesSignIn
        self.claimedIssuer = claimedIssuer
    }

    static func start(deployment: OIDCDeploymentServer, issuesRefreshTokens: Bool, deniesSignIn: Bool, claimedIssuer: String?) async throws -> MockIdentityProvider {
        let box = LockedValue<MockIdentityProvider?>(nil)
        let http = try await TestHTTPServer.start { request in
            guard let provider = box.value else { return .notFound }
            return await provider.respond(request)
        }
        let provider = MockIdentityProvider(
            deployment: deployment, issuer: http.baseURL, issuesRefreshTokens: issuesRefreshTokens, deniesSignIn: deniesSignIn, claimedIssuer: claimedIssuer
        )
        await provider.attach(http)
        box.set(provider)
        return provider
    }

    private func attach(_ http: TestHTTPServer) {
        self.http = http
    }

    func revokeRefreshTokens() {
        refreshTokens = []
    }

    func setIssuesRefreshTokens(_ issues: Bool) {
        issuesRefreshTokens = issues
    }

    func respond(_ request: TestHTTPServer.Request) async -> TestHTTPServer.Response {
        switch (request.method, request.path) {
        case ("GET", "/.well-known/openid-configuration"):
            discoveries += 1
            return .json(Self.json([
                "issuer": claimedIssuer ?? issuer,
                "authorization_endpoint": issuer + "/authorize",
                "token_endpoint": issuer + "/token",
                "scopes_supported": ["openid", "offline_access", "read:db"],
                "code_challenge_methods_supported": ["S256"],
            ]))
        case ("GET", "/authorize"):
            return authorize(request.query)
        case ("POST", "/token"):
            return await token(request.form)
        default:
            return .notFound
        }
    }

    private func authorize(_ query: [String: String]) -> TestHTTPServer.Response {
        authorizations += 1
        authorizationQueries.append(query)
        guard query["response_type"] == "code", query["client_id"] == Self.clientID, query["code_challenge_method"] == "S256",
              let challenge = query["code_challenge"], let redirectURI = query["redirect_uri"], let state = query["state"],
              query["scope"]?.split(separator: " ").contains("openid") == true,
              var components = URLComponents(string: redirectURI)
        else { return TestHTTPServer.Response(status: 400) }
        if deniesSignIn {
            components.queryItems = [
                URLQueryItem(name: "error", value: "access_denied"), URLQueryItem(name: "error_description", value: "The person said no."),
                URLQueryItem(name: "state", value: state),
            ]
        } else {
            let code = "code-\(UUID().uuidString)"
            codes[code] = (challenge, redirectURI)
            components.queryItems = [URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: state)]
        }
        return .redirect(to: components.url?.absoluteString ?? redirectURI)
    }

    private func token(_ form: [String: String]) async -> TestHTTPServer.Response {
        guard form["client_id"] == Self.clientID else { return Self.error("invalid_client") }
        switch form["grant_type"] {
        case "authorization_code":
            guard let code = form["code"], let issued = codes.removeValue(forKey: code), form["redirect_uri"] == issued.redirectURI,
                  let verifier = form["code_verifier"], OIDCBrowserFlow.challenge(for: verifier) == issued.challenge
            else { return Self.error("invalid_grant") }
            codeExchanges += 1
            return await issueTokens()
        case "refresh_token":
            refreshAttempts += 1
            guard let refresh = form["refresh_token"], refreshTokens.contains(refresh) else { return Self.error("invalid_grant") }
            refreshes += 1
            return await issueTokens()
        default:
            return Self.error("unsupported_grant_type")
        }
    }

    private func issueTokens() async -> TestHTTPServer.Response {
        issued += 1
        let access = "access-\(issued)-\(UUID().uuidString)"
        await deployment.accept(access)
        var body: [String: Any] = ["access_token": access, "token_type": "Bearer", "expires_in": 3600]
        if issuesRefreshTokens {
            let refresh = "refresh-\(issued)-\(UUID().uuidString)"
            refreshTokens.insert(refresh)
            body["refresh_token"] = refresh
        }
        return .json(Self.json(body))
    }

    private static func error(_ code: String) -> TestHTTPServer.Response {
        .json(json(["error": code, "error_description": "The request was refused (\(code))."]), status: 400)
    }

    private static func json(_ object: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
    }
}

/// A deployment that signs in with MONGODB-OIDC: it names the identity provider in the principal step, takes the access
/// tokens the provider issued, signs in speculatively from `hello`, and answers commands on a connection whose token
/// expired with ReauthenticationRequired.
actor OIDCDeploymentServer: ConnectionAwareHandler {
    private var issuer = ""
    private var clientID: String? = MockIdentityProvider.clientID
    private var accepted: Set<String> = []
    private var expired: Set<String> = []
    private var signedIn: [Int: String] = [:]
    private var conversations: [Int32: Int] = [:]
    private var nextConversation: Int32 = 1
    private var log: [BSONDocument] = []
    private(set) var principalNames: [String?] = []
    private(set) var speculativeSignIns = 0
    private(set) var oneStepSignIns = 0
    private(set) var twoStepSignIns = 0
    private(set) var reauthenticationRequests = 0

    func setIssuer(_ issuer: String) {
        self.issuer = issuer
    }

    func setClientID(_ clientID: String?) {
        self.clientID = clientID
    }

    private var rejectsTokens = false

    func setRejectsTokens(_ rejects: Bool) {
        rejectsTokens = rejects
    }

    func accept(_ token: String) {
        if !rejectsTokens { accepted.insert(token) }
    }

    /// Connections signed in so far.
    var signedInConnections: Int { signedIn.count }

    /// Every token so far stops working: connections signed in with one get ReauthenticationRequired.
    func expireAll() {
        expired.formUnion(accepted)
    }

    func commands(named name: String) -> [BSONDocument] {
        log.filter { $0.keys.first == name }
    }

    nonisolated func handle(_ command: BSONDocument, connection: Int) async -> BSONDocument {
        // A ping takes a moment, so pings sent together need connections of their own.
        if command.keys.first == "ping" { try? await Task.sleep(for: .milliseconds(30)) }
        return await respond(command, connection: connection)
    }

    private func isValid(_ token: String) -> Bool {
        accepted.contains(token) && !expired.contains(token)
    }

    private func respond(_ command: BSONDocument, connection: Int) -> BSONDocument {
        log.append(command)
        switch command.keys.first ?? "" {
        case "hello", "isMaster":
            var reply = InMemoryTransportFactory.standaloneHelloReply()
            if let speculative = command["speculativeAuthenticate"]?.documentValue,
               let token = Self.jwt(speculative["payload"]), isValid(token) {
                signedIn[connection] = token
                speculativeSignIns += 1
                reply["speculativeAuthenticate"] = .document(["conversationId": .int32(1), "done": .bool(true), "payload": AuthTestSupport.binary([])])
            }
            return reply
        case "saslStart":
            guard command["mechanism"] == .string("MONGODB-OIDC"), let payload = try? BSONDocument(bsonBytes: AuthTestSupport.bytes(command["payload"])) else {
                return AuthTestSupport.failure(2, "BadValue", "bad saslStart")
            }
            if let token = payload["jwt"]?.stringValue {
                guard isValid(token) else { return AuthTestSupport.failure(18, "AuthenticationFailed", "Authentication failed.") }
                signedIn[connection] = token
                oneStepSignIns += 1
                return ["conversationId": .int32(1), "done": .bool(true), "payload": AuthTestSupport.binary([]), "ok": .double(1)]
            }
            principalNames.append(payload["n"]?.stringValue)
            let id = nextConversation
            nextConversation += 1
            conversations[id] = connection
            var idpInfo: BSONDocument = ["issuer": .string(issuer)]
            if let clientID { idpInfo.append("clientId", .string(clientID)) }
            idpInfo.append("requestScopes", .array([.string("read:db")]))
            return ["conversationId": .int32(id), "done": .bool(false), "payload": AuthTestSupport.binary((try? idpInfo.bsonBytes()) ?? []), "ok": .double(1)]
        case "saslContinue":
            guard case .int32(let id)? = command["conversationId"], conversations.removeValue(forKey: id) == connection,
                  let token = Self.jwt(command["payload"]), isValid(token)
            else { return AuthTestSupport.failure(18, "AuthenticationFailed", "Authentication failed.") }
            signedIn[connection] = token
            twoStepSignIns += 1
            return ["conversationId": .int32(id), "done": .bool(true), "payload": AuthTestSupport.binary([]), "ok": .double(1)]
        default:
            guard let token = signedIn[connection] else { return AuthTestSupport.failure(13, "Unauthorized", "command requires authentication") }
            if expired.contains(token) {
                reauthenticationRequests += 1
                return AuthTestSupport.failure(391, "ReauthenticationRequired", "the access token has expired")
            }
            switch command.keys.first ?? "" {
            case "buildInfo": return ["version": .string("8.0.4"), "ok": .double(1)]
            case "listDatabases": return ["databases": .array([]), "totalSize": .int64(0), "ok": .double(1)]
            default: return ["ok": .double(1)]
            }
        }
    }

    private static func jwt(_ payload: BSONValue?) -> String? {
        (try? BSONDocument(bsonBytes: AuthTestSupport.bytes(payload)))?["jwt"]?.stringValue
    }
}

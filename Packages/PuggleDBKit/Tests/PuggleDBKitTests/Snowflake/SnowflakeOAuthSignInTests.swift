import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

private typealias Server = SnowflakeScriptedServer
private typealias Browser = SnowflakeFakeBrowser

@Suite("Snowflake OAuth sign-in, scripted", .serialized, .timeLimit(.minutes(1)))
struct SnowflakeOAuthSignInTests {
    static let tokenPath = "/oauth/token-request"

    /// A browser that signs in at once: it follows the authorization address back to its redirect with code `code` and
    /// the address's state (or with `error`), and notes the addresses it was sent to.
    static func browser(code: String = "code-1", error: String? = nil, seen: LockedValue<[URL]>) -> @Sendable (URL) async throws -> Void {
        { url in
            seen.withLock { $0.append(url) }
            let redirect = try #require(Browser.item("redirect_uri", of: url))
            var back = try #require(URLComponents(string: redirect))
            if back.path.isEmpty { back.path = "/" }
            back.queryItems = (error.map { [URLQueryItem(name: "error", value: $0)] } ?? [URLQueryItem(name: "code", value: code)])
                + [URLQueryItem(name: "state", value: Browser.item("state", of: url))]
            _ = try await Browser.send("GET", try #require(back.url))
        }
    }

    /// Signs in with access tokens in `good`, refusing others with 390303.
    fileprivate static func login(_ server: Server, good: Set<String>) {
        server.on(Server.loginPath) { request in
            let data = Server.loginData(request)
            guard data["AUTHENTICATOR"] as? String == "OAUTH", let token = data["TOKEN"] as? String else {
                return Server.failure("390100", "Incorrect username or password was specified.")
            }
            return good.contains(token) ? Server.login() : Server.failure("390303", "Invalid OAuth access token.")
        }
    }

    @Test("Snowflake OAuth's built-in client signs in in the browser with PKCE, the role's scope and a refresh token, which is kept")
    func snowflakeOAuth() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        Self.login(server, good: ["access-1"])
        server.on(Self.tokenPath) { request in
            request.form["grant_type"] == "authorization_code" && request.form["code"] == "code-1"
                ? Server.reply(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 600, "token_type": "Bearer", "username": "ALICE"])
                : Server.reply(["error": "invalid_grant", "error_description": "The code is wrong."], status: 400)
        }
        let seen = LockedValue<[URL]>([])
        let person = SnowflakeFakePerson(browse: Self.browser(seen: seen))
        var profile = server.profile(authentication: .oauth(SnowflakeOAuthSettings()))
        profile.role = "analyst"
        let session = try await SnowflakeConnector(interaction: person).open(profile, secrets: ConnectionSecrets())
        await session.disconnect()

        let authorize = try #require(seen.value.first)
        #expect(authorize.path == "/oauth/authorize")
        #expect(Browser.item("response_type", of: authorize) == "code")
        #expect(Browser.item("client_id", of: authorize) == "LOCAL_APPLICATION")
        #expect(Browser.item("scope", of: authorize) == "session:role:ANALYST refresh_token")
        #expect(Browser.item("code_challenge_method", of: authorize) == "S256")
        let redirect = try #require(Browser.item("redirect_uri", of: authorize))
        #expect(redirect.hasPrefix("http://127.0.0.1:"))
        let exchange = try #require(server.requests(to: Self.tokenPath).first)
        #expect(exchange.headers["authorization"] == "Basic " + Data("LOCAL_APPLICATION:LOCAL_APPLICATION".utf8).base64EncodedString())
        #expect(exchange.form["redirect_uri"] == redirect)
        let verifier = try #require(exchange.form["code_verifier"])
        #expect(SnowflakeKeyPair.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) == Browser.item("code_challenge", of: authorize))
        #expect(person.keeps.value == ["oauthRefreshToken=refresh-1"])
        #expect(person.waits.value == [.browser(authorize), nil])

        // The connection's next session signs in with the access token while it's good, without the browser.
        let quiet = SnowflakeFakePerson(browse: Self.browser(seen: seen))
        let second = try await SnowflakeConnector(interaction: quiet).open(profile, secrets: ConnectionSecrets(oauthRefreshToken: "refresh-1"))
        await second.disconnect()
        #expect(quiet.opened.value.isEmpty)
        #expect(server.requests(to: Self.tokenPath).count == 1)
    }

    @Test("An expired access token is renewed with the kept refresh token; a refresh token the server refuses is forgotten and the browser used")
    func refreshing() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        Self.login(server, good: ["access-2", "access-3"])
        server.on(Self.tokenPath) { request in
            switch (request.form["grant_type"], request.form["refresh_token"], request.form["code"]) {
            case ("refresh_token", "refresh-1", _): Server.reply(["access_token": "access-2", "refresh_token": "refresh-2", "expires_in": 600])
            case ("refresh_token", _, _): Server.reply(["error": "invalid_grant", "error_description": "The refresh token expired."], status: 400)
            case ("authorization_code", _, "code-1"): Server.reply(["access_token": "access-3", "expires_in": 600])
            default: Server.reply(["error": "invalid_request"], status: 400)
            }
        }
        let settings = SnowflakeOAuthSettings(clientID: "PUGGLE_CLIENT")
        let seen = LockedValue<[URL]>([])
        let person = SnowflakeFakePerson(browse: Self.browser(seen: seen))
        let profile = server.profile(authentication: .oauth(settings))
        let session = try await SnowflakeConnector(interaction: person).open(profile, secrets: ConnectionSecrets(clientSecret: "s3cret", oauthRefreshToken: "refresh-1"))
        await session.disconnect()
        #expect(person.opened.value.isEmpty)
        #expect(person.keeps.value == ["oauthRefreshToken=refresh-2"])
        let refresh = try #require(server.requests(to: Self.tokenPath).first)
        #expect(refresh.headers["authorization"] == "Basic " + Data("PUGGLE_CLIENT:s3cret".utf8).base64EncodedString())
        #expect(refresh.form["scope"] == "refresh_token")

        var stale = profile
        stale.id = SnowflakeProfile.ID(UUID())
        let asked = SnowflakeFakePerson(browse: Self.browser(seen: seen))
        let again = try await SnowflakeConnector(interaction: asked).open(stale, secrets: ConnectionSecrets(clientSecret: "s3cret", oauthRefreshToken: "refresh-old"))
        await again.disconnect()
        #expect(asked.keeps.value == ["oauthRefreshToken=nil"])
        #expect(asked.opened.value.count == 1)
        #expect(Browser.item("client_id", of: try #require(asked.opened.value.first)) == "PUGGLE_CLIENT")
    }

    @Test("External OAuth uses the identity provider's endpoints, scope and redirect; a public client sends its ID in the form")
    func externalOAuth() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        Self.login(server, good: ["idp-access"])
        server.on("/idp/token") { request in
            request.form["client_id"] == "puggle-app" && request.headers["authorization"] == nil
                ? Server.reply(["access_token": "idp-access", "expires_in": "3599"]) : Server.reply(["error": "invalid_client"], status: 401)
        }
        let port = try SSHTunnelListener.freePort()
        let settings = SnowflakeOAuthSettings(provider: .external, clientID: "puggle-app", authorizationURL: server.baseURL + "/idp/authorize?tenant=t1",
                                              tokenURL: server.baseURL + "/idp/token", scope: "session:role-any",
                                              redirectURI: "http://127.0.0.1:\(port)/callback")
        let seen = LockedValue<[URL]>([])
        let person = SnowflakeFakePerson(browse: Self.browser(seen: seen))
        let session = try await SnowflakeConnector(interaction: person).open(server.profile(authentication: .oauth(settings)), secrets: ConnectionSecrets())
        await session.disconnect()
        let authorize = try #require(seen.value.first)
        #expect(authorize.path == "/idp/authorize")
        #expect(Browser.item("tenant", of: authorize) == "t1")
        #expect(Browser.item("scope", of: authorize) == "session:role-any")
        #expect(Browser.item("redirect_uri", of: authorize) == "http://127.0.0.1:\(port)/callback")
        #expect(person.keeps.value.isEmpty)
        #expect(server.requests(to: "/idp/token").first?.form["redirect_uri"] == "http://127.0.0.1:\(port)/callback")
    }

    @Test("A declined sign-in, a refused client and settings that can't work are said in sentences")
    func failures() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        Self.login(server, good: ["access-1"])
        server.on(Self.tokenPath) { _ in Server.reply(["error": "invalid_client", "message": "This is an invalid client."], status: 400) }
        let seen = LockedValue<[URL]>([])
        let profile = server.profile(authentication: .oauth(SnowflakeOAuthSettings()))
        let declined = await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector(interaction: SnowflakeFakePerson(browse: Self.browser(error: "access_denied", seen: seen))).open(profile, secrets: ConnectionSecrets())
        }
        #expect(declined?.serverMessage.message == "The OAuth sign-in was declined in the browser.")
        let refused = await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector(interaction: SnowflakeFakePerson(browse: Self.browser(seen: seen))).open(profile, secrets: ConnectionSecrets())
        }
        #expect(refused?.serverMessage.message.hasPrefix("Snowflake refused its built-in OAuth client for local applications") == true)
        #expect(refused?.serverMessage.detail?.contains("This is an invalid client.") == true)

        let external = server.profile(authentication: .oauth(SnowflakeOAuthSettings(provider: .external, clientID: "app")))
        let missing = await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector(interaction: SnowflakeFakePerson()).open(external, secrets: ConnectionSecrets())
        }
        #expect(missing?.reason == .configuration)
        let elsewhere = server.profile(authentication: .oauth(SnowflakeOAuthSettings(redirectURI: "https://example.com/back")))
        let badRedirect = await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector(interaction: SnowflakeFakePerson()).open(elsewhere, secrets: ConnectionSecrets())
        }
        #expect(badRedirect?.reason == .configuration)
        #expect(SnowflakeOAuthClient.roleScope("\"Data Team\"") == "session:role-encoded:Data%20Team")
        #expect(SnowflakeOAuthClient.roleScope("") == nil)
    }
}

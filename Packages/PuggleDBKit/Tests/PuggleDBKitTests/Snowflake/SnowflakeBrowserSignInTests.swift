import Foundation
import Testing
@testable import PuggleDBKit

private typealias Server = SnowflakeScriptedServer
private typealias Browser = SnowflakeFakeBrowser

@Suite("Snowflake single sign-on, scripted", .serialized, .timeLimit(.minutes(1)))
struct SnowflakeBrowserSignInTests {
    static let authenticatorPath = "/session/authenticator-request"

    /// A server whose single sign-on sends the browser to `/sso?port=<listener>` with proof key "proof-1", and signs in
    /// with token "sso-token" and that key (giving ID token "id-1"), or with ID token "id-good".
    fileprivate static func server() async throws -> Server {
        let server = try await Server.start()
        let base = server.baseURL
        server.on(authenticatorPath) { request in
            let data = Server.loginData(request)
            guard data["AUTHENTICATOR"] as? String == "EXTERNALBROWSER", let port = data["BROWSER_MODE_REDIRECT_PORT"] as? String else {
                return Server.failure("390190", "There was an error related to the SAML Identity Provider account parameter.")
            }
            return Server.success(["ssoUrl": base + "/sso?port=" + port, "proofKey": "proof-1"])
        }
        server.on(Server.loginPath) { request in
            let data = Server.loginData(request)
            switch (data["AUTHENTICATOR"] as? String, data["TOKEN"] as? String) {
            case ("EXTERNALBROWSER", "sso-token"):
                return data["PROOF_KEY"] as? String == "proof-1" ? Server.login(extra: ["idToken": "id-1"]) : Server.failure("390100", "Bad proof key.")
            case ("ID_TOKEN", "id-good"), ("ID_TOKEN", "id-1"): return Server.login()
            case ("ID_TOKEN", _): return Server.failure("390195", "The provided ID Token is invalid.")
            default: return Server.failure("390100", "Incorrect username or password was specified.")
            }
        }
        return server
    }

    /// The listener's address from the address Snowflake sent the browser to.
    static func listener(_ url: URL, _ path: String = "/") throws -> URL {
        let port = try #require(Browser.item("port", of: url))
        return try #require(URL(string: "http://127.0.0.1:\(port)\(path)"))
    }

    @Test("The browser goes where Snowflake says and comes back with the token; the sign-in sends it with the proof key and keeps the ID token")
    func browserGet() async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let answers = LockedValue<[Browser.Answer]>([])
        let person = SnowflakeFakePerson { url in
            let answer = try await Browser.send("GET", try Self.listener(url, "/?token=sso-token&confirm=true"))
            answers.withLock { $0.append(answer) }
        }
        let profile = server.profile(authentication: .browserSSO)
        let session = try await SnowflakeConnector(interaction: person).open(profile, secrets: ConnectionSecrets())
        await session.disconnect()
        let opened = try #require(person.opened.value.first)
        #expect(opened.path == "/sso")
        #expect(person.waits.value == [.browser(opened), nil])
        #expect(person.keeps.value == ["idToken=id-1"])
        #expect(answers.value.first?.status == 200)
        #expect(answers.value.first?.body.contains("You’re signed in to Snowflake. You can close this window") == true)
        let request = Server.loginData(try #require(server.requests(to: Self.authenticatorPath).first))
        #expect(request["LOGIN_NAME"] as? String == "alice")
        #expect(request["ACCOUNT_NAME"] as? String == "PUGGLE")
        #expect(request["CLIENT_APP_ID"] as? String == "PuggleDB")
        let login = try #require(server.requests(to: Server.loginPath).last)
        #expect((Server.loginData(login)["SESSION_PARAMETERS"] as? [String: Any])?["CLIENT_STORE_TEMPORARY_CREDENTIAL"] as? Bool == true)

        // The connection's next sign-in uses the ID token, without the browser.
        let again = SnowflakeFakePerson()
        let second = try await SnowflakeConnector(interaction: again).open(profile, secrets: ConnectionSecrets())
        await second.disconnect()
        #expect(again.opened.value.isEmpty)
        #expect(Server.loginData(try #require(server.requests(to: Server.loginPath).last))["TOKEN"] as? String == "id-1")
    }

    @Test("A kept ID token Snowflake refuses is forgotten, and the browser signs in")
    func refusedIDToken() async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let person = SnowflakeFakePerson { url in _ = try await Browser.send("GET", try Self.listener(url, "/?token=sso-token")) }
        let session = try await SnowflakeConnector(interaction: person).open(server.profile(authentication: .browserSSO),
                                                                              secrets: ConnectionSecrets(idToken: "id-expired"))
        await session.disconnect()
        #expect(person.keeps.value == ["idToken=nil", "idToken=id-1"])
        #expect(person.opened.value.count == 1)
        let silent = SnowflakeFakePerson()
        let kept = try await SnowflakeConnector(interaction: silent).open(server.profile(authentication: .browserSSO),
                                                                           secrets: ConnectionSecrets(idToken: "id-good"))
        await kept.disconnect()
        #expect(silent.opened.value.isEmpty)
        #expect(silent.keeps.value.isEmpty)
    }

    @Test("The account's page may POST the token after asking; other pages are refused, and a person who says no keeps no ID token")
    func browserPost() async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let account = server.baseURL
        let answers = LockedValue<[String: Browser.Answer]>([:])
        let person = SnowflakeFakePerson { url in
            let listener = try Self.listener(url)
            func record(_ name: String, _ answer: Browser.Answer) { answers.withLock { $0[name] = answer } }
            record("elsewhere", try await Browser.send("POST", listener, headers: ["Origin": "https://evil.example.com", "Content-Type": "application/json"],
                                                       body: #"{"token":"stolen"}"#))
            record("foreignGet", try await Browser.send("GET", try Self.listener(url, "/?token=stolen"), headers: ["Origin": "https://evil.example.com"]))
            record("badPreflight", try await Browser.send("OPTIONS", listener, headers: ["Origin": "https://evil.example.com", "Access-Control-Request-Method": "POST"]))
            record("preflight", try await Browser.send("OPTIONS", listener, headers: [
                "Origin": account, "Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "content-type",
            ]))
            record("posted", try await Browser.send("POST", listener, headers: ["Origin": account, "Content-Type": "application/json"],
                                                    body: #"{"token":"sso-token","consent":false}"#))
        }
        let session = try await SnowflakeConnector(interaction: person).open(server.profile(authentication: .browserSSO), secrets: ConnectionSecrets())
        await session.disconnect()
        try await Task.sleep(for: .milliseconds(100))
        let seen = answers.value
        #expect(seen["elsewhere"]?.status == 403)
        #expect(seen["foreignGet"]?.status == 403)
        #expect(seen["badPreflight"]?.status == 403)
        #expect(seen["preflight"]?.status == 200)
        #expect(seen["preflight"]?.headers["access-control-allow-origin"] == account)
        #expect(seen["preflight"]?.headers["access-control-allow-methods"] == "POST")
        #expect(seen["posted"]?.status == 200)
        #expect(seen["posted"]?.headers["access-control-allow-origin"] == account)
        #expect(seen["posted"]?.body == #"{"consent":false}"#)
        #expect(person.keeps.value.isEmpty)
        #expect(Server.loginData(try #require(server.requests(to: Server.loginPath).last))["TOKEN"] as? String == "sso-token")
    }

    @Test("A browser that never comes back ends the sign-in with a sentence; Cancel stops it; without anyone at the Mac it can't start")
    func waitingEnds() async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let profile = server.profile(authentication: .browserSSO)
        let http = try SnowflakeHTTPClient(profile: profile, secrets: ConnectionSecrets())
        defer { http.invalidate() }
        let person = SnowflakeFakePerson()
        var configured = SnowflakeSignIn(profile: profile, secrets: ConnectionSecrets(), interaction: person)
        configured.browserTimeout = .milliseconds(300)
        let signIn = configured
        let error = await #expect(throws: SnowflakeError.self) {
            try await signIn.signIn(over: http, start: SnowflakeSessionContext())
        }
        #expect(error?.serverMessage.message.hasPrefix("The sign-in in the browser didn’t finish within") == true)
        #expect(person.waits.value.last == .some(nil))

        let cancelled = SnowflakeFakePerson()
        let waiting = SnowflakeSignIn(profile: profile, secrets: ConnectionSecrets(), interaction: cancelled)
        let task = Task { try await waiting.signIn(over: http, start: SnowflakeSessionContext()) }
        for _ in 0..<200 where cancelled.opened.value.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(cancelled.waits.value.count == 2)
        #expect(cancelled.waits.value.last == .some(nil))

        let alone = await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector().open(profile, secrets: ConnectionSecrets())
        }
        #expect(alone?.serverMessage.message.contains("needs someone at the Mac") == true)
    }
}

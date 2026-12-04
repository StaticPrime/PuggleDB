import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server’s sign-ins against the scripted server: NTLM (checked by the server), Kerberos legs, Microsoft Entra ID’s
/// FEDAUTH with every flow PuggleDB runs (with Entra ID’s endpoints answered by the test, never the network), and
/// expired passwords changed while signing in.
@Suite("SQL Server sign-in", .timeLimit(.minutes(1)))
struct SQLServerSignInScriptedTests {
    // MARK: NTLM

    @Test("NTLM signs in with an NTLMv2 response and MIC the server checks, naming the service by its canonical name and port, and Test Connection says how: catches a response computed with the wrong key or blob")
    func ntlm() async throws {
        let server = try await ScriptedTDSServer.start { $0.windowsAccount = ("alice", "PUGS", "Pug-Win-1") }
        defer { server.stop() }
        let connector = SQLServerConnector.scriptedSignIn(names: ["127.0.0.1": "sql.pugs.test"])
        let profile = server.profile { $0.authentication = .windows(user: "alice", domain: "PUGS") }
        let steps = ClientStepLog()
        _ = try await connector.test(profile, secrets: ConnectionSecrets(password: "Pug-Win-1")) { steps.record($0) }
        let check = try #require(server.ntlmChecks.first)
        #expect(check.verified && check.hadMIC && !check.hadChannelBindings)
        #expect(check.targetName == "MSSQLSvc/sql.pugs.test:\(server.port)")
        let login = try #require(server.logins.first)
        #expect(login.integratedSecurity && login.user.isEmpty && login.password.isEmpty && login.sspi.starts(with: NTLM.signature))
        #expect(steps.outcome(.authenticating)?.detail == "Signed in as PUGS\\alice with NTLM.")
    }

    @Test("A wrong Windows password is refused with a sentence about the Windows sign-in, a DOMAIN\\user name is split, and a missing password stops before connecting: catches the account sent as a SQL login")
    func ntlmRefusals() async throws {
        let server = try await ScriptedTDSServer.start { $0.windowsAccount = ("alice", "PUGS", "Pug-Win-1") }
        defer { server.stop() }
        let connector = SQLServerConnector.scriptedSignIn()
        let profile = server.profile { $0.authentication = .windows(user: "PUGS\\alice", domain: "") }
        do {
            _ = try await connector.connect(profile, secrets: ConnectionSecrets(password: "wrong"))
            Issue.record("A wrong password signed in.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("refused the Windows sign-in for PUGS\\alice") == true)
        }
        #expect(server.ntlmChecks.first?.verified == false)
        let before = server.logins.count
        await #expect(throws: DatabaseError.configuration(message: "Enter the Windows account’s password.")) {
            _ = try await connector.connect(profile, secrets: ConnectionSecrets())
        }
        #expect(server.logins.count == before)
    }

    @Test("A DOMAIN\\user name whose user name starts with a combining mark still splits at the backslash: catches the backslash and the mark read as one character, sending the whole name as the user with no domain")
    func ntlmSplitsBeforeAMark() throws {
        let connector = SQLServerConnector.scriptedSignIn()
        let profile = SQLServerProfile(host: "127.0.0.1", authentication: .windows(user: "PUGS\\\u{301}alice", domain: ""))
        guard case .ntlm(let credentials) = try connector.signInMethod(profile, secrets: ConnectionSecrets(password: "Pug-Win-1")) else {
            Issue.record("A Windows account didn’t sign in with NTLM.")
            return
        }
        #expect(credentials.domain == "PUGS")
        #expect(credentials.user.unicodeScalars.elementsEqual("\u{301}alice".unicodeScalars))
    }

    // MARK: Kerberos

    @Test("Kerberos sends the first token for MSSQLSvc/<canonical name>:<port>@<the principal’s realm> and answers the server’s token until LOGINACK: catches a host-based name without the port, or a leg left unanswered")
    func kerberosLegs() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.kerberos = .init(expectedToken: { TDSScriptedKerberos.firstToken(for: "MSSQLSvc/sql.pugs.test:\($0)@CORP.TEST") },
                                      replyToken: Array("KRB-CONTINUE".utf8), expectedAnswer: Array("KRB-FINISH".utf8))
        }
        defer { server.stop() }
        var kerberos = TDSScriptedKerberos()
        kerberos.answer = { $0 == Array("KRB-CONTINUE".utf8) ? Array("KRB-FINISH".utf8) : nil }
        let connector = SQLServerConnector.scriptedSignIn(kerberos: kerberos, names: ["127.0.0.1": "sql.pugs.test"])
        let session = try await connector.connect(server.profile { $0.authentication = .kerberos(principal: "alice@CORP.TEST") }, secrets: ConnectionSecrets())
        await session.disconnect()
        #expect(kerberos.log.value.first?.principal == "alice@CORP.TEST")
        #expect(kerberos.log.value.first?.servicePrincipal == "MSSQLSvc/sql.pugs.test:\(server.port)@CORP.TEST")
        #expect(server.events.contains(.sspi(Array("KRB-FINISH".utf8))))
        #expect(kerberos.serverTokens.value == [Array("KRB-CONTINUE".utf8)])
    }

    @Test("Kerberos takes LOGINACK without waiting to send anything for the server’s last token, uses the default ticket’s realm, and a ServerSPN keyword wins: catches mutual authentication awaited before LOGINACK")
    func kerberosLastToken() async throws {
        let server = try await ScriptedTDSServer.start { settings in
            settings.kerberos = .init(expectedToken: { TDSScriptedKerberos.firstToken(for: "MSSQLSvc/custom.pugs.test:\($0)") }, replyToken: Array("AP-REP".utf8),
                                      expectedAnswer: nil)
        }
        defer { server.stop() }
        let kerberos = TDSScriptedKerberos()
        let connector = SQLServerConnector.scriptedSignIn(kerberos: kerberos)
        let session = try await connector.connect(server.profile { profile in
            profile.authentication = .kerberos(principal: nil)
            profile.extraParameters = ["Server SPN": "MSSQLSvc/custom.pugs.test:\(server.port)"]
        }, secrets: ConnectionSecrets())
        await session.disconnect()
        #expect(kerberos.log.value.first?.principal == nil && kerberos.serverTokens.value == [Array("AP-REP".utf8)])
        #expect(!server.events.contains { if case .sspi = $0 { true } else { false } })

        let defaultRealm = try await ScriptedTDSServer.start { settings in
            settings.kerberos = .init(expectedToken: { TDSScriptedKerberos.firstToken(for: "MSSQLSvc/127.0.0.1:\($0)@PUGS.TEST") }, replyToken: nil, expectedAnswer: nil)
        }
        defer { defaultRealm.stop() }
        let other = try await connector.connect(defaultRealm.profile { $0.authentication = .kerberos(principal: nil) }, secrets: ConnectionSecrets())
        await other.disconnect()
    }

    // MARK: Microsoft Entra ID

    @Test("A pasted access token goes in LOGIN7’s FEDAUTH with the echo PRELOGIN asked for, with nothing asked of the server or Entra ID first: catches a token sent as UTF-8 or a missing echo")
    func pastedToken() async throws {
        let server = try await ScriptedTDSServer.start { $0.entra = .init(acceptedTokens: ["eyJ.pasted"]) }
        defer { server.stop() }
        let http = ScriptedEntraHTTP { _, _ in (500, "{}") }
        let connector = SQLServerConnector.scriptedSignIn(http: http)
        let profile = server.profile { $0.authentication = .entraAccessToken }
        await #expect(throws: DatabaseError.self) { _ = try await connector.connect(profile, secrets: ConnectionSecrets()) }
        #expect(server.logins.isEmpty)
        SQLServerEntraTokens.setPastedToken("  eyJ.pasted\n", for: profile.id)
        defer { SQLServerEntraTokens.forget(profile.id) }
        #expect(SQLServerEntraTokens.hasPastedToken(for: profile.id))
        let session = try await connector.connect(profile, secrets: ConnectionSecrets())
        await session.disconnect()
        let login = try #require(server.logins.first)
        #expect(login.fedAuthLibrary == 1 && login.fedAuthEcho && login.fedAuthToken == "eyJ.pasted" && login.user.isEmpty && !login.integratedSecurity)
        #expect(!server.events.contains(.fedAuthInfo) && http.all.isEmpty)
    }

    @Test("A refused access token says to paste a new one: catches the server’s generic login failure")
    func refusedPastedToken() async throws {
        let server = try await ScriptedTDSServer.start { $0.entra = .init(acceptedTokens: ["eyJ.good"]) }
        defer { server.stop() }
        let profile = server.profile { $0.authentication = .entraAccessToken }
        SQLServerEntraTokens.setPastedToken("eyJ.stale", for: profile.id)
        defer { SQLServerEntraTokens.forget(profile.id) }
        do {
            _ = try await SQLServerConnector.scriptedSignIn().connect(profile, secrets: ConnectionSecrets())
            Issue.record("A refused token signed in.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("refused the Microsoft Entra ID access token") == true)
            #expect(error.errorDescription?.contains("Paste a new token.") == true)
        }
    }

    @Test("The browser sign-in asks the server where to sign in once, opens Entra ID’s page with PKCE after asking, takes the code at a localhost redirect, exchanges it, and reuses the token for the next connections: catches a verifier that doesn’t match its challenge or a sign-in for every connection")
    func interactive() async throws {
        let server = try await ScriptedTDSServer.start { $0.entra = .init(stsURL: "https://login.microsoftonline.com/pugs-tenant/", acceptedTokens: ["eyJ.interactive"]) }
        defer { server.stop() }
        let opened = LockedValue<[URL]>([])
        let hooks = SQLServerSignInHooks(openBrowser: { url in
            opened.withLock { $0.append(url) }
            return await Self.followRedirect(url, code: "pug-code")
        }, entraClientID: "pug-client")
        let http = ScriptedEntraHTTP { url, form in
            url.path.hasSuffix("/oauth2/v2.0/token") && form["code"] == "pug-code"
                ? ScriptedEntraHTTP.tokens(access: "eyJ.interactive", refresh: "refresh-1") : (400, "{\"error\": \"invalid_grant\"}")
        }
        let connector = SQLServerConnector.scriptedSignIn(hooks: hooks, http: http)
        let profile = server.profile(database: "shop") { $0.authentication = .entraInteractive(loginHint: "alice@pugs.test") }
        let steps = ClientStepLog()
        let session = try await connector.test(profile, secrets: ConnectionSecrets()) { steps.record($0) }
        #expect(session.databases.contains("shop"))
        let url = try #require(opened.value.first)
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(url.host == "login.microsoftonline.com" && url.path == "/pugs-tenant/oauth2/v2.0/authorize")
        #expect(query["client_id"] == "pug-client" && query["response_type"] == "code" && query["code_challenge_method"] == "S256")
        #expect(query["scope"] == "https://database.windows.net//.default offline_access" && query["login_hint"] == "alice@pugs.test")
        #expect(query["redirect_uri"]?.hasPrefix("http://localhost:") == true)
        let exchange = try #require(http.all.first)
        #expect(exchange.url.absoluteString == "https://login.microsoftonline.com/pugs-tenant/oauth2/v2.0/token")
        #expect(exchange.form["grant_type"] == "authorization_code" && exchange.form["redirect_uri"] == query["redirect_uri"])
        let verifier = try #require(exchange.form["code_verifier"])
        #expect(OIDCBrowserFlow.base64URL(Array(SHA256.hash(data: Array(verifier.utf8)))) == query["code_challenge"])
        #expect(server.logins.last?.fedAuthToken == "eyJ.interactive")
        #expect(steps.outcome(.authenticating)?.detail == "Signed in as alice@pugs.test with Microsoft Entra ID in the browser.")
        // Another session for the same connection: no new question, browser or token request.
        let again = try await connector.connect(profile, secrets: ConnectionSecrets())
        await again.disconnect()
        #expect(opened.value.count == 1 && http.all.count == 1)
        #expect(server.events.filter { $0 == .fedAuthInfo }.count == 1)
    }

    @Test("A token about to expire is renewed with the refresh token, without the browser: catches a person asked to sign in again every hour")
    func refreshesToken() async throws {
        let server = try await ScriptedTDSServer.start { $0.entra = .init(acceptedTokens: ["eyJ.first", "eyJ.second"]) }
        defer { server.stop() }
        let opened = LockedValue(0)
        let hooks = SQLServerSignInHooks(openBrowser: { url in
            opened.withLock { $0 += 1 }
            return await Self.followRedirect(url, code: "code-1")
        }, entraClientID: "pug-client")
        let http = ScriptedEntraHTTP { _, form in
            switch form["grant_type"] {
            case "authorization_code": ScriptedEntraHTTP.tokens(access: "eyJ.first", refresh: "refresh-1", expiresIn: 60)
            case "refresh_token" where form["refresh_token"] == "refresh-1": ScriptedEntraHTTP.tokens(access: "eyJ.second")
            default: (400, "{\"error\": \"invalid_grant\"}")
            }
        }
        let connector = SQLServerConnector.scriptedSignIn(hooks: hooks, http: http)
        let profile = server.profile { $0.authentication = .entraInteractive(loginHint: nil) }
        let first = try await connector.connect(profile, secrets: ConnectionSecrets())
        await first.disconnect()
        let second = try await connector.connect(profile, secrets: ConnectionSecrets())
        await second.disconnect()
        #expect(opened.value == 1 && server.logins.compactMap(\.fedAuthToken) == ["eyJ.first", "eyJ.second"])
        #expect(http.all.map { $0.form["grant_type"] } == ["authorization_code", "refresh_token"])
    }

    @Test("Declining the browser ends the sign-in, and without PuggleDB’s client ID the browser and device code sign-ins say it isn’t set up, before anything is sent: catches a sign-in that goes on regardless")
    func declinedAndNotSetUp() async throws {
        let server = try await ScriptedTDSServer.start { $0.entra = .init(acceptedTokens: ["x"]) }
        defer { server.stop() }
        let declining = SQLServerConnector.scriptedSignIn(hooks: SQLServerSignInHooks(openBrowser: { _ in false }, entraClientID: "pug-client"))
        await #expect(throws: DatabaseError.configuration(message: "Signing in with Microsoft Entra ID was cancelled.")) {
            _ = try await declining.connect(server.profile { $0.authentication = .entraInteractive(loginHint: nil) }, secrets: ConnectionSecrets())
        }
        let before = server.events.count
        for authentication in [SQLServerAuthentication.entraInteractive(loginHint: nil), .entraDeviceCode] {
            await #expect(throws: DatabaseError.configuration(message: SQLServerEntraTokens.notSetUpMessage)) {
                _ = try await SQLServerConnector.scriptedSignIn().connect(server.profile { $0.authentication = authentication }, secrets: ConnectionSecrets())
            }
        }
        #expect(server.events.count == before)
    }

    @Test("The device code sign-in shows Entra ID’s message, URL and code, polls through authorization_pending, and signs in with the token: catches a poll that gives up on the first pending answer")
    func deviceCode() async throws {
        let server = try await ScriptedTDSServer.start { $0.entra = .init(acceptedTokens: ["eyJ.device"]) }
        defer { server.stop() }
        let shown = LockedValue<[(String, URL, String)]>([])
        let polls = LockedValue(0)
        let hooks = SQLServerSignInHooks(showDeviceCode: { message, url, code in shown.withLock { $0.append((message, url, code)) } }, entraClientID: "pug-client")
        let http = ScriptedEntraHTTP { url, form in
            if url.path.hasSuffix("/devicecode") {
                return (200, "{\"device_code\": \"dev-1\", \"user_code\": \"PUG-123\", \"verification_uri\": \"https://microsoft.com/devicelogin\", \"expires_in\": 900, \"interval\": 1, \"message\": \"Enter PUG-123 at https://microsoft.com/devicelogin.\"}")
            }
            guard form["device_code"] == "dev-1" else { return (400, "{\"error\": \"bad_verification_code\"}") }
            let count = polls.withLock { value -> Int in
                value += 1
                return value
            }
            return count == 1 ? (400, "{\"error\": \"authorization_pending\"}") : ScriptedEntraHTTP.tokens(access: "eyJ.device")
        }
        let connector = SQLServerConnector.scriptedSignIn(hooks: hooks, http: http)
        let session = try await connector.connect(server.profile { $0.authentication = .entraDeviceCode }, secrets: ConnectionSecrets())
        await session.disconnect()
        let display = try #require(shown.value.first)
        #expect(display.0 == "Enter PUG-123 at https://microsoft.com/devicelogin." && display.1.absoluteString == "https://microsoft.com/devicelogin" && display.2 == "PUG-123")
        #expect(polls.value == 2 && server.logins.last?.fedAuthToken == "eyJ.device")
        #expect(http.all.first?.form["scope"] == "https://database.windows.net//.default offline_access")
    }

    @Test("A service principal signs in with client credentials at its own tenant, with its secret from the keychain’s secrets, and a missing secret stops before connecting: catches the secret sent to the server or the server’s tenant used instead")
    func servicePrincipal() async throws {
        let server = try await ScriptedTDSServer.start { $0.entra = .init(stsURL: "https://login.microsoftonline.com/server-tenant", acceptedTokens: ["eyJ.app"]) }
        defer { server.stop() }
        let http = ScriptedEntraHTTP { _, form in
            form["client_secret"] == "app-secret" ? ScriptedEntraHTTP.tokens(access: "eyJ.app") : (401, "{\"error\": \"invalid_client\", \"error_description\": \"AADSTS7000215: Invalid client secret provided.\"}")
        }
        let connector = SQLServerConnector.scriptedSignIn(http: http)
        let profile = server.profile { $0.authentication = .entraServicePrincipal(clientID: "app-id", tenantID: "app-tenant") }
        await #expect(throws: DatabaseError.configuration(message: "Enter the service principal’s client secret.")) {
            _ = try await connector.connect(profile, secrets: ConnectionSecrets())
        }
        do {
            _ = try await connector.connect(profile, secrets: ConnectionSecrets(clientSecret: "wrong"))
            Issue.record("A wrong secret signed in.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("Invalid client secret provided") == true)
        }
        let session = try await connector.connect(profile, secrets: ConnectionSecrets(clientSecret: "app-secret"))
        await session.disconnect()
        let post = try #require(http.all.last)
        #expect(post.url.absoluteString == "https://login.microsoftonline.com/app-tenant/oauth2/v2.0/token")
        #expect(post.form["grant_type"] == "client_credentials" && post.form["client_id"] == "app-id" && post.form["scope"] == "https://database.windows.net//.default")
        #expect(server.logins.last?.fedAuthToken == "eyJ.app" && server.logins.allSatisfy { $0.password.isEmpty })
    }

    @Test("A server naming a sign-in address that isn’t Microsoft Entra ID’s is refused before any form is posted: catches a client secret sent to whatever host a server names")
    func refusesForeignAuthority() async throws {
        let server = try await ScriptedTDSServer.start { $0.entra = .init(stsURL: "https://login.evil.test/tenant", acceptedTokens: ["x"]) }
        defer { server.stop() }
        let http = ScriptedEntraHTTP { _, _ in ScriptedEntraHTTP.tokens(access: "x") }
        let connector = SQLServerConnector.scriptedSignIn(http: http)
        do {
            _ = try await connector.connect(server.profile { $0.authentication = .entraServicePrincipal(clientID: "app", tenantID: "") },
                                            secrets: ConnectionSecrets(clientSecret: "secret"))
            Issue.record("A foreign authority was used.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("login.evil.test, which isn’t Microsoft Entra ID") == true)
        }
        #expect(http.all.isEmpty)
    }

    @Test("FEDAUTH’s bytes match MS-TDS: the token feature, the workflow feature, the token message and FEDAUTHINFO, and the tenant comes from the authority’s first path segment: catches the options byte written as the ABNF reads")
    func fedAuthWire() throws {
        let token = TDSFedAuth.tokenFeature("eyJ0", echo: true)
        #expect(token.id == 0x02 && token.data == [0x03, 0x08, 0x00, 0x00, 0x00, 0x65, 0x00, 0x79, 0x00, 0x4A, 0x00, 0x30, 0x00])
        #expect(TDSFedAuth.workflowFeature(echo: true).data == [0x05, 0x03] && TDSFedAuth.workflowFeature(echo: false).data == [0x04, 0x03])
        #expect(TDSFedAuth.tokenMessage("eyJ0") == [0x0C, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x65, 0x00, 0x79, 0x00, 0x4A, 0x00, 0x30, 0x00])
        let sts = TDSWireText.utf16Bytes("https://login.microsoftonline.com/72f988bf/")
        let spn = TDSWireText.utf16Bytes("https://database.windows.net/")
        var body: [UInt8] = [2, 0, 0, 0]
        body += [0x01] + Self.le32(sts.count) + Self.le32(22)
        body += [0x02] + Self.le32(spn.count) + Self.le32(22 + sts.count)
        body += sts + spn
        let info = try TDSFedAuth.info(body)
        #expect(info == TDSFedAuth.Info(stsURL: "https://login.microsoftonline.com/72f988bf/", spn: "https://database.windows.net/"))
        var outside = body
        outside[9] = 0xFF
        #expect(throws: TDSProtocolError.self) { try TDSFedAuth.info(outside) }

        let entra = TDSEntraSignIn(flow: .deviceCode, connection: SQLServerProfile.ID(UUID()), hooks: SQLServerSignInHooks())
        #expect(try entra.authority(from: info, place: "x").absoluteString == "https://login.microsoftonline.com/72f988bf")
        let legacy = TDSFedAuth.Info(stsURL: "https://login.windows.net/72f988bf/oauth2/authorize", spn: "https://database.usgovcloudapi.net/")
        #expect(try entra.authority(from: legacy, place: "x").absoluteString == "https://login.microsoftonline.com/72f988bf")
        #expect(throws: DatabaseError.self) { try entra.authority(from: TDSFedAuth.Info(stsURL: "http://login.microsoftonline.com/t", spn: ""), place: "x") }
        #expect(TDSEntraSignIn.scope(for: "https://database.windows.net/") == "https://database.windows.net//.default")
        #expect(TDSEntraSignIn.scope(for: "https://database.windows.net/.default") == "https://database.windows.net/.default")
    }

    // MARK: Passwords

    @Test("An expired password throws SQLServerPasswordChangeRequired, and connecting with a new one changes it at sign-in, after which the session’s connections use it: catches the change asked for on every connection or the old password kept")
    func changesExpiredPassword() async throws {
        let server = try await ScriptedTDSServer.start { $0.passwordExpired = true }
        defer { server.stop() }
        let connector = SQLServerConnector.scriptedSignIn()
        do {
            _ = try await connector.connect(server.profile(), secrets: server.secrets)
            Issue.record("An expired password signed in.")
        } catch let error as SQLServerPasswordChangeRequired {
            #expect(error.hasExpired && error.user == "sa" && error.server == "127.0.0.1:\(server.port)")
            #expect(error.errorDescription == "The password for sa on 127.0.0.1:\(server.port) has expired. Choose a new password to sign in.")
        }
        let session = try await connector.connect(server.profile(), secrets: server.secrets, changingPasswordTo: "New-Pug-Pass-2")
        let changing = try #require(server.logins.last)
        #expect(changing.password == "Pug-Pass-1" && changing.newPassword == "New-Pug-Pass-2")
        let connection = try await session.openConnection(database: nil)
        await connection.close()
        await session.disconnect()
        let later = try #require(server.logins.last)
        #expect(later.password == "New-Pug-Pass-2" && later.newPassword == nil)
    }

    @Test("A new password the server’s policy refuses gets the policy’s sentence, and only a SQL login can change its password: catches the server’s generic error")
    func passwordPolicy() async throws {
        let server = try await ScriptedTDSServer.start { $0.newPasswordError = 18466 }
        defer { server.stop() }
        let connector = SQLServerConnector.scriptedSignIn()
        do {
            _ = try await connector.connect(server.profile(), secrets: server.secrets, changingPasswordTo: "short")
            Issue.record("A refused password was taken.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("isn’t complex enough for the server’s password policy") == true)
        }
        await #expect(throws: DatabaseError.configuration(message: "Only a SQL Server login’s password can be changed while signing in.")) {
            _ = try await connector.connect(server.profile { $0.authentication = .kerberos(principal: nil) }, secrets: server.secrets, changingPasswordTo: "x")
        }
    }

    // MARK: Helpers

    /// Plays the browser: reads the sign-in page’s redirect and state, and comes back to PuggleDB’s listener on 127.0.0.1
    /// with `code`.
    static func followRedirect(_ url: URL, code: String) async -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let redirect = items.first(where: { $0.name == "redirect_uri" })?.value.flatMap(URLComponents.init(string:)), let port = redirect.port,
              let state = items.first(where: { $0.name == "state" })?.value,
              let back = URL(string: "http://127.0.0.1:\(port)/?code=\(code)&state=\(state)") else { return false }
        _ = try? await URLSession.shared.data(from: back)
        return true
    }

    static func le32(_ value: Int) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }
}

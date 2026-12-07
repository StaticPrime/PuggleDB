import Foundation
import Testing
@testable import PuggleDBKit

private typealias Support = RedshiftSignInTestSupport
private typealias Person = RedshiftSignInTestPerson

@Suite("Redshift token sign-ins, scripted", .serialized, .timeLimit(.minutes(1)))
struct RedshiftTokenSignInTests {
    static let issuer = "https://identitycenter.amazonaws.com/ssoins-1234567890abcdef"

    /// IAM Identity Center's OIDC service, scripted: registers client "client-1", gives "idc-access-1" and refresh token
    /// "idc-refresh-1" for code "code-1" with its verifier, and "idc-access-2" for that refresh token.
    static func identityCenter(_ call: ScriptedAWSEndpoint.Call, challenge: LockedValue<String?>) -> TestHTTPServer.Response {
        let body = call.json
        switch call.action {
        case "/client/register":
            let expires = Int(Date().addingTimeInterval(90 * 86_400).timeIntervalSince1970)
            return .json(#"{"clientId": "client-1", "clientSecret": "secret-1", "clientIdIssuedAt": 1796000000, "clientSecretExpiresAt": \#(expires)}"#)
        case "/token":
            guard body?.string("clientId") == "client-1", body?.string("clientSecret") == "secret-1" else {
                return Support.identityCenterError("InvalidClientException", "invalid_client", "Unknown client")
            }
            if body?.string("grantType") == "refresh_token" {
                guard body?.string("refreshToken") == "idc-refresh-1" else {
                    return Support.identityCenterError("InvalidGrantException", "invalid_grant", "Refresh token is expired")
                }
                return .json(#"{"accessToken": "idc-access-2", "expiresIn": 3600, "tokenType": "Bearer"}"#)
            }
            guard body?.string("code") == "code-1", let verifier = body?.string("codeVerifier"), RedshiftPKCE.challenge(for: verifier) == challenge.value else {
                return Support.identityCenterError("InvalidGrantException", "invalid_grant", "Invalid authorization code")
            }
            return .json(#"{"accessToken": "idc-access-1", "refreshToken": "idc-refresh-1", "expiresIn": 3600, "tokenType": "Bearer"}"#)
        default:
            return .notFound
        }
    }

    // MARK: IAM Identity Center

    @Test("IAM Identity Center: PuggleDB registers for redshift:connect at 127.0.0.1, the code comes back with PKCE, and Redshift gets the access token as AwsIdc; the refresh token is kept with its registration and later runs skip the browser: catches a refresh token kept without the client it belongs to")
    func identityCenter() async throws {
        let challenge = LockedValue<String?>(nil)
        let port = try Support.freePort()
        let settings = RedshiftSSOSettings(kind: .identityCenter, issuerURL: Self.issuer, region: "us-east-1", identityNamespace: "AWSIDC", listenPort: port)
        let person = Person(browser: Person.redirecting(code: "code-1") { url in challenge.set(Support.query(of: url)["code_challenge"]) })
        let (calls, base) = try await ScriptedAWSEndpoint.with({ call in Self.identityCenter(call, challenge: challenge) }) { endpoint in
            let signIn = Support.signIn(Support.target(), .singleSignOn(settings), person: person)
            let credential = try await signIn.credentials()
            guard case .identityProviderToken(let token) = credential else { throw CancellationError() }
            #expect(token.token == "idc-access-1")
            #expect(token.startupParameters.map { "\($0.name)=\($0.value)" }
                == ["idp_type=AwsIdc", "token_type=ACCESS_TOKEN", "identity_namespace=AWSIDC", "idc_client_display_name=PuggleDB"])
            #expect(try await signIn.credentials() == credential)

            let kept = try #require(person.kept.first?.token)
            let later = Person()
            let refreshing = Support.signIn(Support.target(), .singleSignOn(settings), person: later, secrets: ConnectionSecrets(oauthRefreshToken: kept))
            guard case .identityProviderToken(let refreshed) = try await refreshing.credentials() else { throw CancellationError() }
            #expect(refreshed.token == "idc-access-2" && later.opened.isEmpty && later.kept.isEmpty)
            return (endpoint.calls, endpoint.url.absoluteString)
        }
        #expect(calls.map(\.action) == ["/client/register", "/token", "/token"] && calls.allSatisfy { !$0.isSigned })
        let register = try #require(calls.first?.json)
        #expect(register.string("clientType") == "public" && register.strings("scopes") == ["redshift:connect"] && register.string("clientName") == "PuggleDB")
        #expect(register.strings("redirectUris") == ["http://127.0.0.1:\(port)"] && register.string("issuerUrl") == Self.issuer)
        #expect(register.strings("grantTypes") == ["authorization_code", "refresh_token"])
        #expect(calls[1].json?.string("grantType") == "authorization_code" && calls[1].json?.string("redirectUri") == "http://127.0.0.1:\(port)")

        let opened = try #require(person.opened.first)
        #expect(opened.absoluteString.hasPrefix(base + "/authorize?"))
        let query = Support.query(of: opened)
        #expect(query["client_id"] == "client-1" && query["scopes"] == "redshift:connect" && query["code_challenge_method"] == "S256")
        #expect(query["redirect_uri"] == "http://127.0.0.1:\(port)" && query["response_type"] == "code")

        let grant = try #require(person.kept.first?.token.flatMap(RedshiftIdentityCenterGrant.init(kept:)))
        #expect(person.kept.count == 1 && person.kept.first?.kind == .oauthRefreshToken)
        #expect(grant.refreshToken == "idc-refresh-1" && grant.registration.clientID == "client-1" && grant.registration.issuerURL == Self.issuer)
    }

    @Test("A refresh token IAM Identity Center refuses is forgotten and the person signs in again; a user who isn't assigned is told so: catches a dead refresh token kept forever")
    func identityCenterRefusals() async throws {
        let challenge = LockedValue<String?>(nil)
        let registration = RedshiftIdentityCenterRegistration(clientID: "client-1", clientSecret: "secret-1", expiresAt: Date().addingTimeInterval(86_400),
                                                              issuerURL: Self.issuer, region: "us-east-1", redirectURI: "http://127.0.0.1:1", refreshes: true)
        let stale = try #require(RedshiftIdentityCenterGrant(refreshToken: "idc-old", registration: registration).keptText)
        try await ScriptedAWSEndpoint.with({ call in Self.identityCenter(call, challenge: challenge) }) { _ in
            let settings = RedshiftSSOSettings(kind: .identityCenter, issuerURL: Self.issuer, region: "us-east-1", listenPort: try Support.freePort())
            let person = Person(browser: Person.redirecting(code: "code-1") { url in challenge.set(Support.query(of: url)["code_challenge"]) })
            let signIn = Support.signIn(Support.target(), .singleSignOn(settings), person: person, secrets: ConnectionSecrets(oauthRefreshToken: stale))
            _ = try await signIn.credentials()
            #expect(person.opened.count == 1 && person.kept.first?.token == nil && person.kept.count == 2)
        }

        try await ScriptedAWSEndpoint.with({ call in
            call.action == "/token" ? Support.identityCenterError("AccessDeniedException", "access_denied", "User is not assigned to the application")
                : Self.identityCenter(call, challenge: challenge)
        }) { _ in
            let settings = RedshiftSSOSettings(kind: .identityCenter, issuerURL: Self.issuer, region: "us-east-1", listenPort: try Support.freePort())
            let signIn = Support.signIn(Support.target(), .singleSignOn(settings), person: Person(browser: Person.redirecting()))
            let error = try await #require(throws: RedshiftSignInError.self) { try await signIn.credentials() }
            #expect(error.message.contains("isn’t assigned"))
            #expect(error.detail == "IAM Identity Center said: User is not assigned to the application (AccessDeniedException)")
        }

        let missing = Support.signIn(Support.target(), .singleSignOn(RedshiftSSOSettings(kind: .identityCenter, issuerURL: "http://example.test/ssoins")),
                                     person: Person())
        let error = try await #require(throws: RedshiftSignInError.self) { try await missing.credentials() }
        #expect(error.reason == .configuration && error.message.contains("https://"))
    }

    // MARK: Microsoft Entra ID

    @Test("Microsoft Entra ID: the tenant's endpoints with openid, offline_access and the API scope, the code posted back, and the access token sent as AzureAD with the provider's name; Redshift refusing it gets a fresh one from the refresh token: catches the browser reopened for a refused token")
    func entra() async throws {
        let forms = LockedValue<[[String: String]]>([])
        let challenge = LockedValue<String?>(nil)
        let idp = try await TestHTTPServer.start { request in
            guard request.path == "/contoso.onmicrosoft.com/oauth2/v2.0/token" else { return .notFound }
            let form = request.form
            forms.withLock { $0.append(form) }
            if form["grant_type"] == "refresh_token" {
                return .json(#"{"token_type": "Bearer", "access_token": "entra-access-2", "refresh_token": "entra-refresh-2", "expires_in": "3599"}"#)
            }
            guard let verifier = form["code_verifier"], RedshiftPKCE.challenge(for: verifier) == challenge.value else {
                return .json(#"{"error": "invalid_grant", "error_description": "AADSTS501481: The Code_Verifier does not match."}"#, status: 400)
            }
            return .json(#"{"token_type": "Bearer", "access_token": "entra-access-1", "refresh_token": "entra-refresh-1", "expires_in": 3599}"#)
        }
        defer { idp.stop() }
        let port = try Support.freePort()
        let settings = RedshiftTokenSettings(source: .browser, providerName: "entra_idp", tenantID: "contoso.onmicrosoft.com", clientID: "app-1",
                                             scope: "api://app-1/jdbc_login", authority: idp.baseURL, listenPort: port)
        let person = Person(browser: Person.redirecting(code: "entra-code") { url in challenge.set(Support.query(of: url)["code_challenge"]) })
        let signIn = Support.signIn(Support.target(), .identityProviderToken(settings), person: person, secrets: ConnectionSecrets(clientSecret: "s3cret"))
        guard case .identityProviderToken(let token) = try await signIn.credentials() else { throw CancellationError() }
        #expect(token.token == "entra-access-1" && token.startupParameters.map(\.name) == ["idp_type", "provider_name"])
        #expect(token.identityProviderType == "AzureAD" && token.providerName == "entra_idp")
        signIn.refused()
        guard case .identityProviderToken(let fresh) = try await signIn.credentials() else { throw CancellationError() }
        #expect(fresh.token == "entra-access-2" && person.opened.count == 1)
        #expect(person.keptRefreshTokens.map { $0?.token } == ["entra-refresh-1", "entra-refresh-2"])
        #expect(person.keptRefreshTokens.allSatisfy { $0?.tokenURL == idp.baseURL + "/contoso.onmicrosoft.com/oauth2/v2.0/token" })

        let opened = try #require(person.opened.first)
        #expect(opened.absoluteString.hasPrefix(idp.baseURL + "/contoso.onmicrosoft.com/oauth2/v2.0/authorize?"))
        let query = Support.query(of: opened)
        #expect(query["scope"] == "openid offline_access api://app-1/jdbc_login" && query["response_mode"] == "form_post")
        #expect(query["redirect_uri"] == "http://localhost:\(port)/redshift/" && query["client_id"] == "app-1" && query["nonce"] == nil)
        #expect(forms.value.map { $0["grant_type"] } == ["authorization_code", "refresh_token"])
        #expect(forms.value.first?["code"] == "entra-code" && forms.value.allSatisfy { $0["client_secret"] == "s3cret" && $0["client_id"] == "app-1" })
    }

    @Test("Microsoft Entra ID's settings say what's missing before the browser opens: catches a sign-in page opened for a tenant that can't work")
    func entraSettings() async throws {
        let person = Person()
        for (settings, words) in [(RedshiftTokenSettings(tenantID: "t", clientID: "c", scope: "s"), "name in Redshift"),
                                  (RedshiftTokenSettings(providerName: "p", clientID: "c", scope: "s"), "tenant"),
                                  (RedshiftTokenSettings(providerName: "p", tenantID: "t/../x", clientID: "c", scope: "s"), "GUID"),
                                  (RedshiftTokenSettings(providerName: "p", tenantID: "t", clientID: "c"), "scope"),
                                  (RedshiftTokenSettings(providerName: "p", tenantID: "t", clientID: "c", scope: "s", authority: "http://login.example.test"), "https://")] {
            let signIn = Support.signIn(Support.target(), .identityProviderToken(settings), person: person)
            let error = try await #require(throws: RedshiftSignInError.self) { try await signIn.credentials() }
            #expect(error.reason == .configuration && error.message.contains(words), "\(words)")
        }
        #expect(person.opened.isEmpty)
    }

    @Test("Signing out forgets the access token and the refresh token, even the one a session started with, so the next sign-in goes to the browser; a pasted token is forgotten too, and other connections keep theirs: catches a sign-out that a console's session undoes")
    func signOut() async throws {
        let forms = LockedValue<[[String: String]]>([])
        let idp = try await TestHTTPServer.start { request in
            let form = request.form
            forms.withLock { $0.append(form) }
            let n = forms.value.count
            return .json(#"{"access_token": "entra-access-\#(n)", "refresh_token": "entra-refresh-\#(n)", "expires_in": 3599}"#)
        }
        defer { idp.stop() }
        let settings = RedshiftTokenSettings(source: .browser, providerName: "entra_idp", tenantID: "pugshop.example", clientID: "app-1",
                                             scope: "api://app-1/jdbc_login", authority: idp.baseURL, listenPort: try Support.freePort())
        let person = Person(browser: Person.redirecting(code: "entra-code"))
        let target = Support.target()
        let first = Support.signIn(target, .identityProviderToken(settings), person: person)
        _ = try await first.credentials()
        // A console's session, made with the secrets as they were saved then: the refresh token the browser gave.
        let console = Support.signIn(target, .identityProviderToken(settings), person: person,
                                     secrets: ConnectionSecrets(oauthRefreshToken: person.kept.first?.token))
        guard case .identityProviderToken(let kept) = try await console.credentials() else { throw CancellationError() }
        #expect(kept.token == "entra-access-1" && person.opened.count == 1)

        let other = Support.target()
        RedshiftPastedTokens.setPastedToken("eyJ.other.token", for: other.connectionID)
        RedshiftPastedTokens.setPastedToken("eyJ.mine.token", for: target.connectionID)
        RedshiftSignInMemory.signOut([target.connectionID])
        guard case .identityProviderToken(let again) = try await console.credentials() else { throw CancellationError() }
        #expect(again.token == "entra-access-2" && person.opened.count == 2)
        #expect(forms.value.map { $0["grant_type"] } == ["authorization_code", "authorization_code"])
        #expect(!RedshiftPastedTokens.hasPastedToken(for: target.connectionID) && RedshiftPastedTokens.hasPastedToken(for: other.connectionID))
        RedshiftPastedTokens.forget(other.connectionID)
    }

    // MARK: Pasted tokens

    @Test("A pasted token is asked for once, kept for the run and sent as the connection says it is; a refused or expired one is asked for again, saying why: catches a refused token sent forever")
    func pasted() async throws {
        let expired = Support.jwt(["sub": "u1", "exp": Int(Date().addingTimeInterval(-60).timeIntervalSince1970)])
        let person = Person(pastes: ["  eyJ.first.token \n", "eyJ.second.token", "eyJ.third.token"])
        let settings = RedshiftTokenSettings(source: .pasted, pastedKind: .identityProviderJWT, providerName: "entra_idp")
        let target = Support.target()
        let signIn = Support.signIn(target, .identityProviderToken(settings), person: person)
        guard case .identityProviderToken(let first) = try await signIn.credentials() else { throw CancellationError() }
        #expect(first.token == "eyJ.first.token" && first.identityProviderType == "AzureAD" && first.providerName == "entra_idp")
        #expect(try await signIn.credentials() == .identityProviderToken(first) && person.problems == [nil])

        signIn.refused()
        guard case .identityProviderToken(let second) = try await signIn.credentials() else { throw CancellationError() }
        #expect(second.token == "eyJ.second.token" && person.problems.last == "Redshift refused the token pasted last. Paste a new one.")

        RedshiftPastedTokens.setPastedToken(expired, for: target.connectionID)
        guard case .identityProviderToken(let third) = try await signIn.credentials() else { throw CancellationError() }
        #expect(third.token == "eyJ.third.token" && person.problems.last == "The token pasted last has expired. Paste a new one.")
        RedshiftPastedTokens.forget(target.connectionID)
    }

    @Test("IAM Identity Center's pasted tokens go as AwsIdc with their type and namespace; nobody at the Mac, or a person who cancels, ends the sign-in: catches an EXT_JWT sent as an access token")
    func pastedKinds() async throws {
        let jwt = RedshiftTokenSettings(source: .pasted, pastedKind: .identityCenterJWT, identityNamespace: "AWSIDC")
        let signIn = Support.signIn(Support.target(), .identityProviderToken(jwt), person: Person(pastes: ["eyJ.issuer.token"]))
        guard case .identityProviderToken(let token) = try await signIn.credentials() else { throw CancellationError() }
        #expect(token.startupParameters.map { "\($0.name)=\($0.value)" } == ["idp_type=AwsIdc", "token_type=EXT_JWT", "identity_namespace=AWSIDC"])

        var access = jwt
        access.pastedKind = .identityCenterAccessToken
        access.identityNamespace = ""
        let accessSignIn = Support.signIn(Support.target(), .identityProviderToken(access), person: Person(pastes: ["opaque"]))
        guard case .identityProviderToken(let accessToken) = try await accessSignIn.credentials() else { throw CancellationError() }
        #expect(accessToken.startupParameters.map { "\($0.name)=\($0.value)" } == ["idp_type=AwsIdc", "token_type=ACCESS_TOKEN"])

        let alone = Support.signIn(Support.target(), .identityProviderToken(jwt), person: nil)
        let error = try await #require(throws: RedshiftSignInError.self) { try await alone.credentials() }
        #expect(error.reason == .needsPerson && error.message.contains("paste"))

        let cancelling = Support.signIn(Support.target(), .identityProviderToken(jwt), person: Person())
        await #expect(throws: CancellationError.self) { try await cancelling.credentials() }
    }

    // MARK: The provider

    @Test("A profile's settings make a provider that signs in for its cluster, user and region, and forgets a refused token: catches the credential provider hook left unbuilt")
    func provider() async throws {
        var profile = RedshiftProfile(name: "", host: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com", user: " bob ",
                                      authentication: .identityProviderToken(RedshiftTokenSettings(source: .pasted, providerName: "entra_idp")))
        let person = Person(pastes: ["eyJ.one", "eyJ.two"])
        let context = RedshiftSignInContext(profile: profile, secrets: ConnectionSecrets(), interaction: person)
        let provider = try profile.authentication.credentialProvider(in: context)
        guard case .identityProviderToken(let first) = try await provider.credential(for: "dev") else { throw CancellationError() }
        await provider.credentialRefused()
        guard case .identityProviderToken(let second) = try await provider.credential(for: "dev") else { throw CancellationError() }
        #expect(first.token == "eyJ.one" && second.token == "eyJ.two")
        RedshiftPastedTokens.forget(profile.id)

        let target = RedshiftSignInTarget(profile: profile)
        #expect(target.connectionName == "examplecluster" && target.user == "bob" && target.region == "us-west-2" && target.database == "dev")
        #expect(target.deployment == .cluster("examplecluster") && target.customDomainName == nil)
        profile.host = "warehouse.example.com"
        profile.deployment = .serverless
        profile.region = "eu-west-1"
        let custom = RedshiftSignInTarget(profile: profile)
        #expect(custom.deployment == .workgroup("") && custom.customDomainName == "warehouse.example.com" && custom.region == "eu-west-1")
    }

    @Test("What a sign-in shows names the server as the connection list does: the endpoint with its port when it isn't 5439, else the cluster or workgroup in its region: catches \"connects to\" with nothing after it for a connection found through AWS")
    func subjectNamesServer() {
        let endpoint = RedshiftSignInTarget(profile: RedshiftProfile(host: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com", port: 5440))
        #expect(endpoint.subject.server == "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5440")
        #expect(endpoint.subject.host == "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com")

        let found = RedshiftSignInTarget(profile: RedshiftProfile(clusterIdentifier: "examplecluster", region: "us-west-2",
                                                                  authentication: .iam(RedshiftIAMSettings())))
        #expect(found.subject.server == "examplecluster in us-west-2" && found.subject.host.isEmpty)
        let workgroup = RedshiftSignInTarget(profile: RedshiftProfile(deployment: .serverless, workgroupName: "analytics", region: "us-east-1"))
        #expect(workgroup.subject.server == "analytics in us-east-1")
        #expect(RedshiftSignInTarget(profile: RedshiftProfile()).subject.server.isEmpty)

        let named = RedshiftSignInSubject(connectionID: ConnectionProfile.ID(UUID()), connectionName: "Warehouse", host: "warehouse.example.com", user: "")
        #expect(named.server == "warehouse.example.com")
    }
}

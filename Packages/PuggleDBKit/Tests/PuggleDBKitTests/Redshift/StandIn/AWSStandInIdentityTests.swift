import AuroraStandIn
import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Each call of the local Redshift stand-in's identity services on its own, over plain HTTP: IAM Identity Center's OIDC
/// service and portal on the fake AWS endpoint, and the test SAML, OpenID Connect and Entra-like providers with their
/// hooks for tests.
@Suite("Redshift stand-in AWS: identity providers", .serialized, .timeLimit(.minutes(1)))
struct RedshiftStandInAWSIdentityTests {
    typealias Support = RedshiftStandInAWSTestSupport
    typealias Providers = RedshiftStandInIdentityProviders

    /// A PKCE verifier and its S256 challenge.
    static func pkce() -> (verifier: String, challenge: String) {
        let verifier = RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(32))
        return (verifier, RedshiftStandInJWT.base64URL(RedshiftStandInDigest.sha256(Array(verifier.utf8))))
    }

    /// `base` with `fields` as its query.
    static func address(_ base: String, _ fields: [(String, String)]) -> String {
        RedshiftStandInAWSFormat.url(base, adding: fields)
    }

    // MARK: IAM Identity Center

    @Test("IAM Identity Center's OIDC service registers a public client for a loopback address, signs the person in at /authorize, and exchanges the code once with PKCE and the refresh token after; refusals carry AWS's exception names: catches a call of the Kit's IAM Identity Center sign-in answered wrong")
    func identityCenterOIDC() async throws {
        try await Support.withStandIn { standIn, _ in
            let base = standIn.endpoints.awsURL
            let redirect = "http://127.0.0.1:7890"
            let registration: [String: Any] = ["clientName": "PuggleDB", "clientType": "public", "issuerUrl": standIn.endpoints.identityCenterIssuerURL,
                                               "redirectUris": [redirect], "grantTypes": ["authorization_code", "refresh_token"], "scopes": ["redshift:connect"]]
            let foreign = try await Support.post(base + "/client/register", json: registration.merging(["issuerUrl": "https://identitycenter.amazonaws.com/ssoins-other"]) { $1 })
            #expect(foreign.status == 400 && foreign.headers["x-amzn-errortype"] == "InvalidRequestException" && foreign.json["error"] as? String == "invalid_request")
            let remote = try await Support.post(base + "/client/register", json: registration.merging(["redirectUris": ["https://example.com/back"]]) { $1 })
            #expect(remote.headers["x-amzn-errortype"] == "InvalidRedirectUriException")
            let registered = try await Support.post(base + "/client/register", json: registration)
            let clientID = try #require(registered.json["clientId"] as? String)
            let secret = try #require(registered.json["clientSecret"] as? String)
            #expect(registered.status == 200 && (registered.json["clientSecretExpiresAt"] as? Int ?? 0) > Int(Date().timeIntervalSince1970))
            let pkce = Self.pkce()
            let fields = [("response_type", "code"), ("client_id", clientID), ("redirect_uri", redirect), ("state", "s1"), ("scopes", "redshift:connect"),
                          ("code_challenge", pkce.challenge), ("code_challenge_method", "S256")]
            #expect(try await Support.send(Self.address(base + "/authorize", fields.map { $0.0 == "client_id" ? ($0.0, "nobody") : $0 })).status == 400)
            #expect(try await Support.send(Self.address(base + "/authorize", fields.map { $0.0 == "redirect_uri" ? ($0.0, "http://127.0.0.1:1") : $0 })).status == 400)
            let signedIn = try await Support.send(Self.address(base + "/authorize", fields + [("user", "bob")]))
            let back = Support.query(ofLocation: signedIn)
            #expect(signedIn.status == 302 && signedIn.headers["location"]?.hasPrefix(redirect + "/?") == true && back["state"] == "s1")
            let code = try #require(back["code"])
            var exchange: [String: Any] = ["clientId": clientID, "clientSecret": "not-it", "grantType": "authorization_code", "code": code,
                                           "codeVerifier": pkce.verifier, "redirectUri": redirect]
            let wrongSecret = try await Support.post(base + "/token", json: exchange)
            #expect(wrongSecret.status == 401 && wrongSecret.headers["x-amzn-errortype"] == "InvalidClientException")
            exchange["clientSecret"] = secret
            let tokens = try await Support.post(base + "/token", json: exchange)
            let accessToken = try #require(tokens.json["accessToken"] as? String)
            let refreshToken = try #require(tokens.json["refreshToken"] as? String)
            #expect(tokens.status == 200 && tokens.json["expiresIn"] as? Int == 3600 && tokens.json["tokenType"] as? String == "Bearer")
            let startup = ["idp_type": "AwsIdc", "token_type": "ACCESS_TOKEN"]
            #expect(standIn.identityProviders.check(token: accessToken, startup: startup, user: nil) == .accepted(user: "awsidc:bob@puggledb.test", roles: []))
            let again = try await Support.post(base + "/token", json: exchange)
            #expect(again.status == 400 && again.headers["x-amzn-errortype"] == "InvalidGrantException" && again.json["error"] as? String == "invalid_grant")
            let refreshed = try await Support.post(base + "/token", json: ["clientId": clientID, "clientSecret": secret, "grantType": "refresh_token",
                                                                           "refreshToken": refreshToken])
            let renewed = try #require(refreshed.json["accessToken"] as? String)
            #expect(renewed != accessToken && standIn.identityProviders.check(token: renewed, startup: startup, user: nil) == .accepted(user: "awsidc:bob@puggledb.test", roles: []))
            let otherVerifier = try await Support.send(Self.address(base + "/authorize", fields))
            exchange["code"] = Support.query(ofLocation: otherVerifier)["code"] ?? ""
            exchange["codeVerifier"] = Self.pkce().verifier
            #expect(try await Support.post(base + "/token", json: exchange).headers["x-amzn-errortype"] == "InvalidGrantException")
            _ = try await Support.send(standIn.endpoints.identityProviderURL + "/standin/refuse-next", method: "POST")
            let refused = try await Support.send(Self.address(base + "/authorize", fields))
            #expect(Support.query(ofLocation: refused)["error"] == "access_denied" && Support.query(ofLocation: refused)["state"] == "s1")
        }
    }

    @Test("IAM Identity Center's portal turns an access token into the permission set's keys for the account, which sign Redshift's calls; no token, another account or another role, and an expired token, are refused in the portal's words: catches the IAM Identity Center profile path answered wrong")
    func portal() async throws {
        try await Support.withStandIn { standIn, host in
            let base = standIn.endpoints.awsURL
            let token = standIn.identityProviders.identityCenterAccessToken()
            func roleCredentials(account: String = "123456789012", role: String = "PuggleDBRedshiftAccess", token: String?) async throws -> Support.Reply {
                try await Support.send(Self.address(base + "/federation/credentials", [("role_name", role), ("account_id", account)]),
                                       headers: token.map { ["x-amz-sso_bearer_token": $0] } ?? [:])
            }
            let none = try await roleCredentials(token: nil)
            #expect(none.status == 401 && none.headers["x-amzn-errortype"] == "UnauthorizedException")
            #expect(try await roleCredentials(role: "AdministratorAccess", token: token).headers["x-amzn-errortype"] == "ForbiddenException")
            #expect(try await roleCredentials(account: "111122223333", token: token).status == 403)
            let given = try await roleCredentials(token: token)
            let keys = try #require(given.json["roleCredentials"] as? [String: Any])
            let expiration = try #require(keys["expiration"] as? Int)
            #expect(given.status == 200 && abs(Double(expiration) / 1000 - Date().addingTimeInterval(3600).timeIntervalSince1970) < 60)
            let credentials = AWSCredentials(accessKeyID: keys["accessKeyId"] as? String ?? "", secretAccessKey: keys["secretAccessKey"] as? String ?? "",
                                             sessionToken: keys["sessionToken"] as? String)
            #expect(credentials.accessKeyID.hasPrefix("ASIA"))
            let identity = try await Support.sts.callerIdentity(region: standIn.configuration.region, credentials: credentials)
            #expect(identity.arn.hasPrefix("arn:aws:sts::123456789012:assumed-role/AWSReservedSSO_PuggleDBRedshiftAccess_") && identity.arn.hasSuffix("/alice@puggledb.test"))
            #expect(try await Support.client(standIn, credentials: credentials).clusters().count == 2)
            standIn.expireEverything()
            #expect(try await roleCredentials(token: token).status == 401)
            #expect(await Support.requests(host).filter { $0.hasPrefix("portal.sso") }.count == 5)
        }
    }

    // MARK: The test identity providers

    @Test("The OpenID Connect provider's discovery names its own issuer and endpoints, its keys verify its tokens, and the code flow with PKCE gives an ID token with the nonce, once, then refreshes; unknown clients, far redirects and missing PKCE are refused: catches the provider failing the Kit's discovery or exchange")
    func openIDConnect() async throws {
        try await Support.withStandIn { standIn, _ in
            let base = standIn.endpoints.identityProviderURL
            let discovery = try await Support.send(base + "/.well-known/openid-configuration").json
            #expect(discovery["issuer"] as? String == base && discovery["authorization_endpoint"] as? String == base + "/oauth2/authorize")
            #expect(discovery["token_endpoint"] as? String == base + "/oauth2/token" && discovery["jwks_uri"] as? String == base + "/oauth2/keys")
            let keys = try await Support.send(base + "/oauth2/keys").json["keys"] as? [[String: Any]]
            #expect(keys?.first?["kid"] as? String == standIn.identityProviders.key.keyID && keys?.first?["kty"] as? String == "RSA")
            let pkce = Self.pkce()
            let redirect = "http://localhost:7891/redshift/"
            let fields = [("response_type", "code"), ("client_id", Providers.oidcClientID), ("redirect_uri", redirect), ("scope", "openid email offline_access"),
                          ("state", "s2"), ("code_challenge", pkce.challenge), ("code_challenge_method", "S256"), ("nonce", "n2")]
            #expect(try await Support.send(Self.address(base + "/oauth2/authorize", fields.map { $0.0 == "client_id" ? ($0.0, "nobody") : $0 })).status == 400)
            #expect(try await Support.send(Self.address(base + "/oauth2/authorize", fields.map { $0.0 == "redirect_uri" ? ($0.0, "https://example.com/") : $0 })).status == 400)
            let noPKCE = try await Support.send(Self.address(base + "/oauth2/authorize", fields.filter { !$0.0.hasPrefix("code_challenge") }))
            #expect(Support.query(ofLocation: noPKCE)["error"] == "invalid_request")
            let signedIn = try await Support.send(Self.address(base + "/oauth2/authorize", fields))
            #expect(signedIn.status == 302 && signedIn.headers["location"]?.hasPrefix(redirect + "?") == true && Support.query(ofLocation: signedIn)["state"] == "s2")
            let code = try #require(Support.query(ofLocation: signedIn)["code"])
            let exchange = [("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirect), ("code_verifier", pkce.verifier),
                            ("client_id", Providers.oidcClientID)]
            let tokens = try await Support.post(base + "/oauth2/token", form: exchange)
            let idToken = try #require(tokens.json["id_token"] as? String)
            let claims = try #require(RedshiftStandInJWT.verified(idToken, key: standIn.identityProviders.key)?.claims)
            #expect(claims["iss"] as? String == base && claims["aud"] as? String == Providers.oidcClientID && claims["nonce"] as? String == "n2")
            #expect(claims["email"] as? String == "alice@puggledb.test" && tokens.json["expires_in"] as? Int == 3600)
            let again = try await Support.post(base + "/oauth2/token", form: exchange)
            #expect(again.status == 400 && again.json["error"] as? String == "invalid_grant")
            let refreshToken = try #require(tokens.json["refresh_token"] as? String)
            let refreshed = try await Support.post(base + "/oauth2/token", form: [("grant_type", "refresh_token"), ("refresh_token", refreshToken),
                                                                                   ("scope", "openid email offline_access"), ("client_id", Providers.oidcClientID)])
            #expect(refreshed.status == 200 && (refreshed.json["id_token"] as? String).flatMap(RedshiftStandInJWT.unverifiedClaims)?["nonce"] == nil)
            let stranger = try await Support.post(base + "/oauth2/token", form: [("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("client_id", "nobody")])
            #expect(stranger.status == 401 && stranger.json["error"] as? String == "invalid_client")
            let device = try await Support.post(base + "/oauth2/token", form: [("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
                                                                                ("client_id", Providers.oidcClientID)])
            #expect(device.json["error"] as? String == "unsupported_grant_type")
        }
    }

    @Test("The Entra-like tenant answers under any tenant ID or domain with its own tenant's issuer, and refuses a scope for another app's API back at the redirect: catches the tenant's discovery naming the tenant it was asked for")
    func entraTenant() async throws {
        try await Support.withStandIn { standIn, _ in
            let base = standIn.endpoints.identityProviderURL
            let discovery = try await Support.send(base + "/puggledb.test/v2.0/.well-known/openid-configuration").json
            #expect(discovery["issuer"] as? String == standIn.identityProviders.entraIssuer())
            #expect(discovery["authorization_endpoint"] as? String == base + "/puggledb.test/oauth2/v2.0/authorize")
            #expect(try await Support.send(base + "/\(Providers.tenantID)/discovery/v2.0/keys").json["keys"] != nil)
            let pkce = Self.pkce()
            let fields = [("response_type", "code"), ("client_id", Providers.entraClientID), ("redirect_uri", "http://localhost:7893/redshift/"),
                          ("scope", "openid offline_access api://some-other-app/jdbc_login"), ("state", "s3"), ("code_challenge", pkce.challenge),
                          ("code_challenge_method", "S256")]
            let otherAPI = try await Support.send(Self.address(base + "/\(Providers.tenantID)/oauth2/v2.0/authorize", fields))
            #expect(otherAPI.status == 302 && Support.query(ofLocation: otherAPI)["error"] == "invalid_resource")
            let wrongApp = try await Support.send(Self.address(base + "/\(Providers.tenantID)/oauth2/v2.0/authorize",
                                                               fields.map { $0.0 == "client_id" ? ($0.0, Providers.oidcClientID) : $0 }))
            #expect(wrongApp.status == 400)
        }
    }

    @Test("Hooks: sign in someone else by default, refuse the next sign-in, mint tokens to paste that the fronts' check takes, and expire everything issued, which the check then refuses: catches tests that can't steer the providers")
    func hooks() async throws {
        try await Support.withStandIn { standIn, _ in
            let base = standIn.endpoints.identityProviderURL
            #expect(try await Support.send(base + "/standin/sign-in-as?user=bob", method: "POST").status == 200)
            #expect(standIn.identityProviders.withState { $0.defaultPerson } == .bob)
            #expect(try await Support.send(base + "/standin/sign-in-as?user=carol", method: "POST").status == 404)
            let entra = try await Support.send(base + "/standin/token?kind=entra&user=alice").text
            let identityCenter = try await Support.send(base + "/standin/token?kind=idc").text
            let trusted = try await Support.send(base + "/standin/token?kind=oidc").text
            let check = standIn.identityProviders
            #expect(check.check(token: entra, startup: ["idp_type": "AzureAD", "provider_name": "puggle_entra"], user: nil)
                == .accepted(user: "aad:alice@puggledb.test", roles: ["aad:puggledb-analysts"]))
            #expect(check.check(token: identityCenter, startup: ["idp_type": "AwsIdc", "token_type": "ACCESS_TOKEN"], user: nil)
                == .accepted(user: "awsidc:bob@puggledb.test", roles: []))
            #expect(check.check(token: trusted, startup: ["idp_type": "AwsIdc", "token_type": "EXT_JWT", "identity_namespace": "awsidc"], user: nil)
                == .accepted(user: "awsidc:bob@puggledb.test", roles: []))
            #expect(try await Support.send(base + "/standin/token?kind=saml").status == 400)
            #expect(try await Support.send(base + "/standin/expire", method: "POST").status == 200)
            #expect(check.check(token: entra, startup: ["idp_type": "AzureAD", "provider_name": "puggle_entra"], user: nil)
                == .refused("The identity provider token has expired."))
            #expect(check.check(token: identityCenter, startup: ["idp_type": "AwsIdc", "token_type": "ACCESS_TOKEN"], user: nil)
                == .refused("The IAM Identity Center access token has expired."))
            #expect(try await Support.send(base + "/standin/nothing").status == 404)
            #expect(try await Support.send(base + "/").text.contains("alice@puggledb.test"))
        }
    }

    @Test("SAML: the start page hands the browser a form posting an unsigned response that offers the roles named, which the Kit reads; AWS STS takes it for an offered role and refuses another role, another provider or an expired assertion; /deny/ answers with a failed status: catches SAML federation the endpoint can't check")
    func saml() async throws {
        try await Support.withStandIn { standIn, _ in
            let base = standIn.endpoints.identityProviderURL
            let region = standIn.configuration.region
            func response(_ path: String) async throws -> String {
                let page = try await Support.send(base + path).text
                let pattern = #/name="SAMLResponse" value="([^"]+)"/#
                return try #require(page.firstMatch(of: pattern)).1.description
            }
            let posted = try await response("/saml/start?port=7892&deliver=browser&roles=puggledb-saml,puggledb-copy")
            let read = try RedshiftSAMLResponse(posted: posted)
            let provider = standIn.endpoints.samlProviderARN
            #expect(read.roles == [RedshiftSAMLRole(roleARN: RedshiftStandInAWSSecurityTests.samlRole, principalARN: provider),
                                   RedshiftSAMLRole(roleARN: RedshiftStandInAWSSecurityTests.copyRole, principalARN: provider)])
            #expect(read.dbUser == "alice" && read.dbGroups == ["puggle_readers"] && read.autoCreate == true)
            let sts = Support.sts
            let notOffered = await Support.awsError {
                try await sts.assumeRoleWithSAML(roleARN: "arn:aws:iam::123456789012:role/puggledb-oidc", principalARN: provider, assertion: posted, region: region)
            }
            #expect(notOffered?.code == "AccessDenied")
            let otherProvider = await Support.awsError {
                try await sts.assumeRoleWithSAML(roleARN: RedshiftStandInAWSSecurityTests.samlRole, principalARN: provider + "-other", assertion: posted, region: region)
            }
            #expect(otherProvider?.code == "InvalidIdentityToken")
            let role = try await sts.assumeRoleWithSAML(roleARN: RedshiftStandInAWSSecurityTests.samlRole, principalARN: provider, assertion: posted, region: region)
            #expect(role.assumedRoleARN == "arn:aws:sts::123456789012:assumed-role/puggledb-saml/alice@puggledb.test")
            let expired = try await response("/as/bob/saml/start?deliver=browser&lifetime=0")
            let late = await Support.awsError {
                try await sts.assumeRoleWithSAML(roleARN: RedshiftStandInAWSSecurityTests.samlRole, principalARN: provider, assertion: expired, region: region)
            }
            #expect(late?.code == "ExpiredTokenException")
            let forged = Data("<Response><Assertion ID=\"_forged\"/></Response>".utf8).base64EncodedString()
            let unknown = await Support.awsError {
                try await sts.assumeRoleWithSAML(roleARN: RedshiftStandInAWSSecurityTests.samlRole, principalARN: provider, assertion: forged, region: region)
            }
            #expect(unknown?.code == "InvalidIdentityToken")
            let denied = try await response("/deny/saml/start?deliver=browser")
            #expect(throws: RedshiftSignInError.self) { try RedshiftSAMLResponse(posted: denied) }
            #expect(RedshiftStandInSAML.assertionID(inEncoded: denied) == nil)
        }
    }

    // MARK: Expiring everything

    @Test("Expiring everything tells apart what was minted in its own second: an Entra-like or OpenID Connect token minted after the cutoff is never expired by it, though its iat keeps whole seconds, and one minted before it always is, and so are IAM Identity Center access tokens, SAML assertions and AWS STS's role sessions, over /standin/expire too: catches a token minted just after the cutoff read as expired")
    func expiryWithinOneSecond() async throws {
        // In process, at moments of one past second: a quarter before the cutoff, the cutoff, a quarter after.
        let providers = try Providers(configuration: Support.configuration())
        let second = (Date().timeIntervalSince1970 - 5).rounded(.down)
        let entra = ["idp_type": "AzureAD", "provider_name": "puggle_entra"]
        let trusted = ["idp_type": "AwsIdc", "token_type": "EXT_JWT", "identity_namespace": "awsidc"]
        let identityCenter = ["idp_type": "AwsIdc", "token_type": "ACCESS_TOKEN"]
        func minted(at date: Date) -> [(token: String, startup: [String: String])] {
            [(providers.entraAccessToken(at: date), entra), (providers.oidcIDToken(at: date), trusted), (providers.identityCenterAccessToken(at: date), identityCenter)]
        }
        let before = minted(at: Date(timeIntervalSince1970: second + 0.25))
        providers.expireEverything(at: Date(timeIntervalSince1970: second + 0.5))
        let after = minted(at: Date(timeIntervalSince1970: second + 0.75))
        #expect(Self.issuedAt(before[0].token) == Int(second) && Self.issuedAt(after[0].token) == Int(second))
        #expect(Self.issuedAt(before[1].token) == Int(second) && Self.issuedAt(after[1].token) == Int(second))
        let alice = RedshiftStandInTokenVerdict.accepted(user: "aad:alice@puggledb.test", roles: ["aad:puggledb-analysts"])
        let aliceAtIdentityCenter = RedshiftStandInTokenVerdict.accepted(user: "awsidc:alice@puggledb.test", roles: ["awsidc:puggledb-analysts"])
        #expect(after.map { providers.check(token: $0.token, startup: $0.startup, user: nil) } == [alice, aliceAtIdentityCenter, aliceAtIdentityCenter])
        #expect(before.map { providers.check(token: $0.token, startup: $0.startup, user: nil) }
            == [.refused("The identity provider token has expired."), .refused("The identity provider token has expired."),
                .refused("The IAM Identity Center access token has expired.")])

        // Over HTTP: an OpenID Connect token, a SAML assertion and a role session from before /standin/expire, and a token
        // and an assertion from after it, the tokens in one second.
        try await Support.withStandIn { standIn, _ in
            let base = standIn.endpoints.identityProviderURL
            let region = standIn.configuration.region
            let sts = Support.sts
            let role = standIn.endpoints.oidcRoleARN
            func assertion() async throws -> String {
                let page = try await Support.send(base + "/saml/start?deliver=browser&roles=puggledb-saml").text
                return try #require(page.firstMatch(of: #/name="SAMLResponse" value="([^"]+)"/#)).1.description
            }
            var tokens: (before: String, after: String) = ("", "")
            for _ in 0..<5 {
                // Start just after a second begins, so the tokens on both sides of the cutoff share it.
                let fraction = Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1)
                try await Task.sleep(for: .milliseconds(Int((1 - fraction) * 1000) + 20))
                tokens.before = try await Support.send(base + "/standin/token?kind=oidc").text
                #expect(try await Support.send(base + "/standin/expire", method: "POST").status == 200)
                tokens.after = try await Support.send(base + "/standin/token?kind=oidc").text
                if Self.issuedAt(tokens.before) == Self.issuedAt(tokens.after) { break }
            }
            #expect(Self.issuedAt(tokens.before) != nil && Self.issuedAt(tokens.before) == Self.issuedAt(tokens.after))
            let session = try await sts.assumeRoleWithWebIdentity(roleARN: role, sessionName: "after", token: tokens.after, region: region)
            #expect(try await sts.callerIdentity(region: region, credentials: session.credentials).arn.hasSuffix("assumed-role/puggledb-oidc/after"))
            let stale = await Support.awsError {
                try await sts.assumeRoleWithWebIdentity(roleARN: role, sessionName: "before", token: tokens.before, region: region)
            }
            #expect(stale?.code == "ExpiredTokenException")
            let kept = try await assertion()

            // Expiring again ends the role session, the token and the assertion from before it, and takes what's minted after.
            #expect(try await Support.send(base + "/standin/expire", method: "POST").status == 200)
            let late = await Support.awsError {
                try await sts.assumeRoleWithWebIdentity(roleARN: role, sessionName: "late", token: tokens.after, region: region)
            }
            #expect(late?.code == "ExpiredTokenException")
            let ended = await Support.awsError { try await sts.callerIdentity(region: region, credentials: session.credentials) }
            #expect(ended?.code == "ExpiredToken")
            let provider = standIn.endpoints.samlProviderARN
            let lateAssertion = await Support.awsError {
                try await sts.assumeRoleWithSAML(roleARN: RedshiftStandInAWSSecurityTests.samlRole, principalARN: provider, assertion: kept, region: region)
            }
            #expect(lateAssertion?.code == "ExpiredTokenException")
            let fresh = try await sts.assumeRoleWithWebIdentity(roleARN: role, sessionName: "fresh", token: try await Support.send(base + "/standin/token?kind=oidc").text,
                                                                region: region)
            #expect(try await sts.callerIdentity(region: region, credentials: fresh.credentials).arn.hasSuffix("assumed-role/puggledb-oidc/fresh"))
            let federated = try await sts.assumeRoleWithSAML(roleARN: RedshiftStandInAWSSecurityTests.samlRole, principalARN: provider,
                                                             assertion: try await assertion(), region: region)
            #expect(federated.assumedRoleARN == "arn:aws:sts::123456789012:assumed-role/puggledb-saml/alice@puggledb.test")
        }
    }

    /// A JWT's `iat` claim, in whole seconds.
    static func issuedAt(_ token: String) -> Int? {
        (RedshiftStandInJWT.unverifiedClaims(token)?["iat"] as? NSNumber)?.intValue
    }
}

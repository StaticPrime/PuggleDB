#if DEBUG
import AppKit
import CryptoKit
import Network
import os
import PuggleDBKit
import SwiftUI

/// Redshift's sign-ins that need the person, through the app's own prompts (`RedshiftSignInPrompts`) and each sign-in
/// method's real credential provider, against a made-up identity provider and AWS on this Mac whose replies are
/// scripted (`RedshiftSelfTestIdentityProvider`; `AWSServiceEndpoints.override` sends AWS's calls there). The self-test
/// plays the browser, coming back to PuggleDB's listener, so no browser opens and nothing leaves this Mac:
/// - SAML, with the IAM role chosen from the two offered, and the password reused by the connection's next session;
/// - Cancel while the browser is waited for, and on the IAM role sheet;
/// - IAM Identity Center, with PuggleDB registered, PKCE, and the refresh token kept;
/// - Microsoft Entra ID, with the code posted back;
/// - a pasted token, asked for again with Redshift's reason;
/// - IAM's and identity providers' sign-ins refused without TLS to a host that isn't this Mac, by Redshift's own connector;
/// - the waiting sheet over the window, it and the token sheet naming the server as the connection list does, and
///   Connection ▸ Sign Out of Identity Providers.
///
/// The live checks (`checkRedshiftLiveSignIn`) sign Redshift windows in to the local Redshift stand-in the same way, at
/// its test identity providers and fake AWS endpoint: SAML (again without the browser, without a host, with a role that
/// may not get a password, for a database user nobody made, and refused), OpenID Connect, IAM Identity Center (and again
/// once everything it gave has expired), Microsoft Entra ID, and a pasted token.
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift sign-in".
    static func checkRedshiftSignIn(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        guard let idp = await RedshiftSelfTestIdentityProvider.start() else {
            check("redshift sign-in: the made-up identity provider starts on this Mac", false)
            return
        }
        let endpoint = AWSServiceEndpoints.override
        AWSServiceEndpoints.override = idp.url
        RedshiftSignInPrompter.selfTestOpened = []
        RedshiftSignInPrompter.selfTestKept = []
        defer {
            idp.stop()
            AWSServiceEndpoints.override = endpoint
            RedshiftSignInPrompter.selfTestOpened = nil
            RedshiftSignInPrompter.selfTestKept = nil
            RedshiftSignInPrompter.selfTestWaits = []
            RedshiftSignInPrompter.selfTestRole = nil
            RedshiftSignInPrompter.selfTestOfferedRoles = []
            RedshiftSignInPrompter.selfTestToken = nil
            RedshiftSignInPrompter.selfTestProblems = []
        }
        await checkRedshiftSAMLSignIn(idp)
        await checkRedshiftSignInCancel(idp)
        await checkRedshiftIdentityCenterSignIn(idp)
        await checkRedshiftEntraSignIn(idp)
        await checkRedshiftPastedTokenSignIn()
        await checkRedshiftSignInTLS(idp)
        await checkRedshiftWaitingSheet(controller, open: open)
        await checkRedshiftSignOut(controller)
    }

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "signin" or isn't given (SelfTest+RedshiftLive.swift). Check names start
    /// "redshift live sign-in". Each sign-in connects a Redshift window of its own with Redshift's own connector and the
    /// app's prompts, to the stand-in's cluster, signing in at its test identity providers and fake AWS endpoint
    /// (`-DBRedshiftStandIn`): the self-test plays the browser with each address PuggleDB opens, and the providers hand
    /// PuggleDB's listener their answer with no one at the page. Nothing leaves this Mac.
    static func checkRedshiftLiveSignIn(_ run: RedshiftLiveRun) async {
        guard let aws = DebugLaunchOptions.redshiftStandInAWS, !aws.samlLoginURL.isEmpty, !aws.identityProviderURL.isEmpty,
              AWSServiceEndpoints.override != nil else {
            check("redshift live sign-in: the stand-in's line names its identity providers and fake AWS endpoint (-DBRedshiftStandIn)", false)
            return
        }
        RedshiftSignInPrompter.selfTestOpened = []
        RedshiftSignInPrompter.selfTestKept = []
        defer {
            RedshiftSignInPrompter.selfTestOpened = nil
            RedshiftSignInPrompter.selfTestKept = nil
            RedshiftSignInPrompter.selfTestWaits = []
            RedshiftSignInPrompter.selfTestToken = nil
            RedshiftSignInPrompter.selfTestProblems = []
        }
        await checkRedshiftLiveSAML(run, aws)
        await checkRedshiftLiveOpenIDConnect(run, aws)
        let identityCenter = await checkRedshiftLiveIdentityCenter(run, aws)
        await checkRedshiftLiveEntra(run, aws)
        await checkRedshiftLivePastedToken(run, aws)
        // Last: it expires everything the stand-in's providers gave, and a token they give in the same second after it
        // reads as given before it (its iat is in whole seconds).
        if let identityCenter { await checkRedshiftLiveExpiry(run, aws, identityCenter) }
    }

    // MARK: SAML

    /// SAML: the identity provider's page posts its response to PuggleDB's listener, the person chooses the Admin role
    /// from the two it offers, AWS STS gives the role's keys, and GetClusterCredentials signed with them gives jane's
    /// password. A console's session of the same connection then reuses it.
    private static func checkRedshiftSAMLSignIn(_ idp: RedshiftSelfTestIdentityProvider) async {
        let posted = RedshiftSelfTestIdentityProvider.samlResponse()
        idp.answer { request in
            switch request.form["Action"] {
            case "AssumeRoleWithSAML":
                guard request.form["RoleArn"] == RedshiftSelfTestIdentityProvider.adminRole, request.form["SAMLAssertion"] == posted,
                      request.form["PrincipalArn"] == RedshiftSelfTestIdentityProvider.samlProvider else {
                    return RedshiftSelfTestIdentityProvider.awsError("AccessDenied", "Not authorized to perform sts:AssumeRoleWithSAML", status: 403)
                }
                return RedshiftSelfTestIdentityProvider.assumedRole("AssumeRoleWithSAML")
            case "GetClusterCredentials":
                guard request.accessKeyID == RedshiftSelfTestIdentityProvider.roleKeyID, request.form["DbUser"] == "jane",
                      request.form["ClusterIdentifier"] == "pugshop", request.form["DbGroups.DbGroup.1"] == "analysts" else {
                    return RedshiftSelfTestIdentityProvider.awsError("AccessDenied", "User is not authorized to perform redshift:GetClusterCredentials",
                                                                     status: 403)
                }
                return RedshiftSelfTestIdentityProvider.databasePassword(user: "IAMA:jane")
            default:
                return RedshiftSelfTestIdentityProvider.notFound
            }
        }
        guard let port = RedshiftSelfTestIdentityProvider.freePort() else {
            check("redshift sign-in: a free port on this Mac is found for PuggleDB's listener", false)
            return
        }
        let profile = redshiftSignInProfile(.browserSSO(RedshiftSSOSettings(kind: .saml, loginURL: idp.baseURL + "/saml/start", listenPort: Int(port))))
        RedshiftSignInPrompter.selfTestRole = { roles in roles.first { $0.name == "Admin" } }
        RedshiftSignInPrompter.selfTestOfferedRoles = []
        RedshiftSignInPrompter.selfTestWaits = []
        let opened = RedshiftSignInPrompter.selfTestOpened?.count ?? 0
        let first = await redshiftSignIn(profile) { _ in
            // The identity provider's page posts the SAML response to PuggleDB's listener, as its form would.
            await redshiftPost(["SAMLResponse": posted, "RelayState": ""], to: "http://127.0.0.1:\(port)/redshift/")
        }
        let address = RedshiftSignInPrompter.selfTestOpened?.dropFirst(opened).first
        let offered = RedshiftSignInPrompter.selfTestOfferedRoles.first?.map(\.name) ?? []
        let actions = idp.requests.compactMap { $0.form["Action"] }
        var user = ""
        if case .password(let password)? = first.credential { user = password.user }
        check("redshift sign-in: SAML opens the identity provider's page, takes its response at PuggleDB's listener, offers both IAM roles, and signs in with the chosen one's database password",
              user == "IAMA:jane" && address?.path == "/saml/start" && offered == ["Analyst", "Admin"]
                  && actions == ["AssumeRoleWithSAML", "GetClusterCredentials"] && first.pages.first?.contains("You can close this window") == true
                  && RedshiftSignInPrompter.selfTestWaits == [address.map { RedshiftSignInWait.browser($0) }, nil],
              "\(first.error.map(\.localizedDescription) ?? user) \(offered) \(actions)")

        let before = (requests: idp.requests.count, opened: RedshiftSignInPrompter.selfTestOpened?.count ?? 0)
        let second = await redshiftSignIn(profile)
        check("redshift sign-in: the connection's next session reuses the sign-in, without the browser or AWS",
              second.credential != nil && second.credential == first.credential && idp.requests.count == before.requests
                  && RedshiftSignInPrompter.selfTestOpened?.count == before.opened,
              second.error.map(\.localizedDescription) ?? "")
        RedshiftSignInPrompter.selfTestRole = nil
    }

    // MARK: Cancel

    /// Cancel on the sheet that waits for the browser stops the sign-in (here, a test of the connection's settings), and
    /// the port PuggleDB listened on is free again.
    private static func checkRedshiftSignInCancel(_ idp: RedshiftSelfTestIdentityProvider) async {
        guard let port = RedshiftSelfTestIdentityProvider.freePort() else {
            check("redshift sign-in: a free port on this Mac is found for PuggleDB's listener", false)
            return
        }
        let profile = redshiftSignInProfile(.browserSSO(RedshiftSSOSettings(kind: .saml, loginURL: idp.baseURL + "/saml/start", listenPort: Int(port))))
        let context = RedshiftSignInContext(profile: profile, secrets: ConnectionSecrets(), interaction: RedshiftSignInPrompts())
        RedshiftSignInPrompter.selfTestWaits = []
        let opened = RedshiftSignInPrompter.selfTestOpened?.count ?? 0
        let task = Task.detached { () -> (any Error)? in
            do {
                _ = try await profile.authentication.credentialProvider(in: context).credential(for: profile.effectiveDatabase)
                return nil
            } catch {
                return error
            }
        }
        RedshiftSignInPrompter.testCancellers[profile.id] = { task.cancel() }
        defer { RedshiftSignInPrompter.testCancellers[profile.id] = nil }
        _ = await waitFor(5) { (RedshiftSignInPrompter.selfTestOpened?.count ?? 0) > opened }
        RedshiftSignInPrompter.cancel(profile.id)
        let error = await task.value
        let freed = await waitFor(2) { RedshiftSelfTestIdentityProvider.isFree(port) }
        check("redshift sign-in: Cancel while the browser is waited for stops the sign-in, closes the waiting sheet and frees PuggleDB's port",
              error is CancellationError && RedshiftSignInPrompter.selfTestWaits.count == 2 && RedshiftSignInPrompter.selfTestWaits.last == .some(nil)
                  && freed,
              "\(error.map { "\($0)" } ?? "signed in") \(RedshiftSignInPrompter.selfTestWaits) freed: \(freed)")
        await checkRedshiftRoleCancel(idp)
    }

    /// Cancel on the IAM role sheet stops everything signing in to the connection (here, a test of its settings), as the
    /// waiting sheet's Cancel does, and AWS is never asked.
    private static func checkRedshiftRoleCancel(_ idp: RedshiftSelfTestIdentityProvider) async {
        idp.answer { _ in RedshiftSelfTestIdentityProvider.notFound }
        guard let port = RedshiftSelfTestIdentityProvider.freePort() else {
            check("redshift sign-in: a free port on this Mac is found for PuggleDB's listener", false)
            return
        }
        let profile = redshiftSignInProfile(.browserSSO(RedshiftSSOSettings(kind: .saml, loginURL: idp.baseURL + "/saml/start", listenPort: Int(port))))
        let stops = OSAllocatedUnfairLock(initialState: 0)
        RedshiftSignInPrompter.testCancellers[profile.id] = { stops.withLock { $0 += 1 } }
        RedshiftSignInPrompter.selfTestRole = { _ in nil }
        defer {
            RedshiftSignInPrompter.testCancellers[profile.id] = nil
            RedshiftSignInPrompter.selfTestRole = nil
        }
        let posted = RedshiftSelfTestIdentityProvider.samlResponse()
        let declined = await redshiftSignIn(profile) { _ in
            await redshiftPost(["SAMLResponse": posted, "RelayState": ""], to: "http://127.0.0.1:\(port)/redshift/")
        }
        check("redshift sign-in: Cancel on the IAM role sheet stops what's signing in to the connection, as the waiting sheet's Cancel does, without asking AWS",
              declined.error is CancellationError && stops.withLock { $0 } == 1 && idp.requests.isEmpty,
              "\(declined.error.map { "\($0)" } ?? "signed in") stops: \(stops.withLock { $0 }) AWS asked: \(idp.requests.map(\.path))")
    }

    // MARK: IAM Identity Center

    /// IAM Identity Center: PuggleDB registers itself for redshift:connect with the browser coming back to 127.0.0.1, the
    /// code comes back with PKCE, Redshift gets the access token as AwsIdc, and the refresh token is kept with its
    /// registration.
    private static func checkRedshiftIdentityCenterSignIn(_ idp: RedshiftSelfTestIdentityProvider) async {
        let challenge = OSAllocatedUnfairLock<String?>(initialState: nil)
        idp.answer { request in
            let body = request.json
            switch request.path {
            case "/client/register":
                guard body["scopes"] == "redshift:connect", body["clientType"] == "public", body["redirectUris"]?.hasPrefix("http://127.0.0.1:") == true else {
                    return RedshiftSelfTestIdentityProvider.json(["error": "invalid_client_metadata"], status: 400,
                                                                 headers: ["x-amzn-ErrorType": "InvalidClientMetadataException"])
                }
                let now = Int(Date().timeIntervalSince1970)
                return RedshiftSelfTestIdentityProvider.json(["clientId": "pugshop-client", "clientSecret": "pugshop-client-secret",
                                                              "clientIdIssuedAt": now, "clientSecretExpiresAt": now + 7_776_000])
            case "/token":
                let verified = body["codeVerifier"].map { RedshiftSelfTestIdentityProvider.challenge(for: $0) } == challenge.withLock { $0 }
                guard body["grantType"] == "authorization_code", body["code"] == "idc-code", body["clientId"] == "pugshop-client", verified else {
                    return RedshiftSelfTestIdentityProvider.json(["error": "invalid_grant", "error_description": "Invalid authorization code"], status: 400,
                                                                 headers: ["x-amzn-ErrorType": "InvalidGrantException"])
                }
                return RedshiftSelfTestIdentityProvider.json(["accessToken": "idc-access-1", "tokenType": "Bearer", "expiresIn": 3600,
                                                              "refreshToken": "idc-refresh-1"])
            default:
                return RedshiftSelfTestIdentityProvider.notFound
            }
        }
        guard let port = RedshiftSelfTestIdentityProvider.freePort() else {
            check("redshift sign-in: a free port on this Mac is found for PuggleDB's listener", false)
            return
        }
        let settings = RedshiftSSOSettings(kind: .identityCenter, issuerURL: "https://identitycenter.amazonaws.com/ssoins-0000pugshop0001", region: "us-west-2",
                                           identityNamespace: "pugshop", listenPort: Int(port))
        RedshiftSignInPrompter.selfTestKept = []
        let opened = RedshiftSignInPrompter.selfTestOpened?.count ?? 0
        let result = await redshiftSignIn(redshiftSignInProfile(.browserSSO(settings))) { url in
            let asked = item("code_challenge", of: url)
            challenge.withLock { $0 = asked }
            guard let redirect = item("redirect_uri", of: url), let state = item("state", of: url) else { return nil }
            return await redshiftFetch(redirect, adding: ["code": "idc-code", "state": state])
        }
        let address = RedshiftSignInPrompter.selfTestOpened?.dropFirst(opened).first
        var token: RedshiftIdentityProviderToken?
        if case .identityProviderToken(let given)? = result.credential { token = given }
        let kept = RedshiftSignInPrompter.selfTestKept ?? []
        check("redshift sign-in: IAM Identity Center registers PuggleDB, signs in with PKCE in the browser, gives Redshift its access token as AwsIdc, and keeps the refresh token",
              token?.token == "idc-access-1" && token?.startupParameters.map(\.value) == ["AwsIdc", "ACCESS_TOKEN", "pugshop", "PuggleDB"]
                  && address?.path == "/authorize" && address.flatMap { item("scopes", of: $0) } == "redshift:connect"
                  && kept.count == 1 && kept.first?.hasPrefix("oauthRefreshToken={") == true && kept.first?.contains("idc-refresh-1") == true,
              "\(result.error.map(\.localizedDescription) ?? token.map { "\($0.startupParameters)" } ?? "no token") \(address?.absoluteString ?? "nothing opened")")
    }

    // MARK: Microsoft Entra ID

    /// Microsoft Entra ID through Redshift's native identity provider: the tenant's sign-in page with openid,
    /// offline_access and the API's scope, the code posted back to PuggleDB's listener, and the access token sent as
    /// AzureAD with the identity provider's name in Redshift.
    private static func checkRedshiftEntraSignIn(_ idp: RedshiftSelfTestIdentityProvider) async {
        idp.answer { request in
            let form = request.form
            guard request.path == "/pugshop.example/oauth2/v2.0/token", form["grant_type"] == "authorization_code", form["code"] == "entra-code",
                  form["client_id"] == "pugshop-app", form["code_verifier"]?.isEmpty == false else {
                return RedshiftSelfTestIdentityProvider.json(["error": "invalid_grant", "error_description": "The code was already used."], status: 400)
            }
            return RedshiftSelfTestIdentityProvider.json(["token_type": "Bearer", "access_token": "entra-access-1", "refresh_token": "entra-refresh-1",
                                                          "expires_in": 3599])
        }
        guard let port = RedshiftSelfTestIdentityProvider.freePort() else {
            check("redshift sign-in: a free port on this Mac is found for PuggleDB's listener", false)
            return
        }
        let settings = RedshiftTokenSettings(source: .browser, providerName: "pugshop_entra", tenantID: "pugshop.example", clientID: "pugshop-app",
                                             scope: "api://pugshop-app/redshift", authority: idp.baseURL, listenPort: Int(port))
        RedshiftSignInPrompter.selfTestKept = []
        let opened = RedshiftSignInPrompter.selfTestOpened?.count ?? 0
        let result = await redshiftSignIn(redshiftSignInProfile(.identityProviderToken(settings))) { url in
            guard let redirect = item("redirect_uri", of: url), let state = item("state", of: url) else { return nil }
            // The sign-in page posts the code back (response_mode=form_post), to 127.0.0.1 where the browser would find localhost.
            return await redshiftPost(["code": "entra-code", "state": state], to: redirect.replacingOccurrences(of: "//localhost:", with: "//127.0.0.1:"))
        }
        let address = RedshiftSignInPrompter.selfTestOpened?.dropFirst(opened).first
        var token: RedshiftIdentityProviderToken?
        if case .identityProviderToken(let given)? = result.credential { token = given }
        let kept = RedshiftSignInPrompter.selfTestKept ?? []
        check("redshift sign-in: Microsoft Entra ID signs in on the tenant's page, posts the code back, and gives Redshift the access token as AzureAD with the provider's name",
              token?.token == "entra-access-1" && token?.startupParameters.map(\.value) == ["AzureAD", "pugshop_entra"]
                  && address?.path == "/pugshop.example/oauth2/v2.0/authorize" && address.flatMap { item("response_mode", of: $0) } == "form_post"
                  && address.flatMap { item("scope", of: $0) } == "openid offline_access api://pugshop-app/redshift"
                  && kept.count == 1 && kept.first?.contains("entra-refresh-1") == true,
              "\(result.error.map(\.localizedDescription) ?? token.map { "\($0.startupParameters)" } ?? "no token") \(address?.absoluteString ?? "nothing opened")")
    }

    // MARK: A pasted token

    /// A pasted IAM Identity Center access token goes to Redshift as AwsIdc with the namespace; when Redshift refuses it,
    /// the next sign-in asks for another, saying why.
    private static func checkRedshiftPastedTokenSignIn() async {
        let settings = RedshiftTokenSettings(source: .pasted, pastedKind: .identityCenterAccessToken, identityNamespace: "pugshop")
        let profile = redshiftSignInProfile(.identityProviderToken(settings))
        let context = RedshiftSignInContext(profile: profile, secrets: ConnectionSecrets(), interaction: RedshiftSignInPrompts())
        RedshiftSignInPrompter.selfTestToken = "pasted-access-1"
        RedshiftSignInPrompter.selfTestProblems = []
        defer {
            RedshiftSignInPrompter.selfTestToken = nil
            RedshiftPastedTokens.forget(profile.id)
        }
        do {
            let provider = try profile.authentication.credentialProvider(in: context)
            let first = try await provider.credential(for: profile.effectiveDatabase)
            let reused = try await provider.credential(for: profile.effectiveDatabase)
            await provider.credentialRefused()
            _ = try await provider.credential(for: profile.effectiveDatabase)
            var token: RedshiftIdentityProviderToken?
            if case .identityProviderToken(let given) = first { token = given }
            check("redshift sign-in: a pasted token is asked for once, goes to Redshift as AwsIdc with the namespace, and is asked for again with Redshift's reason once refused",
                  token?.token == "pasted-access-1" && token?.startupParameters.map(\.value) == ["AwsIdc", "ACCESS_TOKEN", "pugshop"] && reused == first
                      && RedshiftSignInPrompter.selfTestProblems == [nil, "Redshift refused the token pasted last. Paste a new one."],
                  "\(token.map { "\($0.startupParameters)" } ?? "no token") \(RedshiftSignInPrompter.selfTestProblems)")
        } catch {
            check("redshift sign-in: a pasted token signs in", false, error.localizedDescription)
        }
    }

    // MARK: TLS

    /// IAM's temporary passwords and identity providers' sign-ins go to a host that isn't this Mac only over TLS, however
    /// the connection was made: Redshift's own connector refuses each without it, saying what to change, before anything
    /// is asked of AWS or sent. To this Mac, IAM's go on (a local Redshift stand-in may take them without TLS) and a token
    /// still needs TLS; a password follows the SSL mode anywhere. Nobody is asked anything (the connector has no prompts),
    /// and the test's host map stops any connection to the made-up endpoint's name before it leaves this Mac.
    private static func checkRedshiftSignInTLS(_ idp: RedshiftSelfTestIdentityProvider) async {
        let mapped = NetworkHostOverrides.isActive
        if !mapped { NetworkHostOverrides.set([:]) }
        defer { if !mapped { NetworkHostOverrides.clear() } }
        let connector = RedshiftConnector(interaction: nil, appVersion: "self-test")
        func failure(_ authentication: RedshiftAuthentication, host: String) async -> String {
            var profile = redshiftSignInProfile(authentication, name: "Pug Shop (without TLS)")
            profile.host = host
            profile.user = "jane"
            profile.clusterIdentifier = "pugshop"
            profile.region = "us-west-2"
            profile.sslMode = .disable
            do {
                let session = try await connector.open(profile, secrets: ConnectionSecrets(password: "not-sent"))
                await session.disconnect()
                return "connected"
            } catch {
                return error.localizedDescription
            }
        }
        let remote = "pugshop.c0ffee123abc.us-west-2.redshift.amazonaws.com"
        let choose = "Choose the SSL mode require, verify-ca or verify-full"
        let iam = "PuggleDB sends IAM’s temporary password only over TLS, unless Redshift is on this Mac. \(choose) in the connection’s TLS settings."
        let sso = "PuggleDB sends the temporary password single sign-on gets from IAM only over TLS, unless Redshift is on this Mac. \(choose) in the "
            + "connection’s TLS settings."
        let token = "An identity provider’s token works like a password, so PuggleDB sends it only over TLS. \(choose)."
        let requests = idp.requests.count
        let refused: [(RedshiftAuthentication, String)] = [
            (.iam(RedshiftIAMSettings(databaseUser: "jane")), iam),
            (.browserSSO(RedshiftSSOSettings(kind: .saml, loginURL: idp.baseURL + "/saml/start")), sso),
            (.browserSSO(RedshiftSSOSettings(kind: .oidc, issuerURL: idp.baseURL, clientID: "puggledb", roleARN: RedshiftSelfTestIdentityProvider.adminRole)), sso),
            (.browserSSO(RedshiftSSOSettings(kind: .identityCenter, issuerURL: idp.baseURL, region: "us-west-2")), token),
            (.identityProviderToken(RedshiftTokenSettings(source: .browser, providerName: "pugshop_entra", tenantID: "pugshop", clientID: "puggledb")), token),
            (.identityProviderToken(RedshiftTokenSettings(source: .pasted, pastedKind: .identityProviderJWT, providerName: "pugshop_entra")), token),
        ]
        var said: [String] = []
        for (authentication, sentence) in refused {
            let failed = await failure(authentication, host: remote)
            if failed != sentence { said.append(failed) }
        }
        let password = await failure(.password, host: remote)
        let localIAM = await failure(.iam(RedshiftIAMSettings(databaseUser: "jane")), host: "127.0.0.1")
        let localSAML = await failure(.browserSSO(RedshiftSSOSettings(kind: .saml, loginURL: idp.baseURL + "/saml/start")), host: "127.0.0.1")
        let localToken = await failure(.identityProviderToken(RedshiftTokenSettings(source: .browser, tenantID: "pugshop", clientID: "puggledb")),
                                       host: "127.0.0.1")
        check("redshift sign-in: without TLS, Redshift's connector refuses IAM's temporary password, SAML's, OpenID Connect's, and IAM Identity Center's, Microsoft Entra ID's and a pasted token to a host that isn't this Mac, saying what to change, before AWS is asked or anything is sent; to this Mac IAM's and SAML's go on and a token is still refused; a password goes on to connect",
              said.isEmpty && idp.requests.count == requests && password.hasPrefix("PuggleDB won’t connect to \(remote)")
                  && localIAM.contains("no AWS settings") && localSAML.contains("needs someone at the Mac") && localToken == token,
              "\(said) | \(password) | \(localIAM) | \(localSAML) | \(localToken)")
    }

    // MARK: The window

    /// The sheet that waits for the browser shows over the window holding the connection, and closes when the wait ends.
    /// It and the sheet that asks for a token name the server as the connection list does: a connection whose endpoint
    /// is found through AWS has no host, and is named by its cluster in its region; one nothing names isn't named.
    /// Nothing is opened: the sheet alone is shown.
    private static func checkRedshiftWaitingSheet(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let opened = RedshiftSignInPrompter.selfTestOpened
        RedshiftSignInPrompter.selfTestOpened = nil
        signInAssistive(true)
        defer {
            RedshiftSignInPrompter.selfTestOpened = opened
            signInAssistive(false)
        }
        let subject = RedshiftSignInSubject(connectionID: open.id, connectionName: open.name, host: "", user: "", server: "pugshop in us-west-2")
        guard let window = controller.window, let address = URL(string: "http://127.0.0.1:9/saml/start") else { return }
        RedshiftSignInPrompter.showWaiting(.browser(address), for: subject)
        let shown = await waitFor(2) { window.attachedSheet?.title == "Signing In" }
        let waiting = "Finish signing in there; PuggleDB connects to pugshop in us-west-2 when you have."
        let named = await waitFor(2) { (window.attachedSheet?.contentView.map { signInTexts(under: $0) } ?? []).contains { $0.contains(waiting) } }
        RedshiftSignInPrompter.showWaiting(nil, for: subject)
        let closed = await waitFor(2) { window.attachedSheet == nil }
        check("redshift sign-in: the sheet that waits for the browser shows over the connection's window and closes when the wait ends",
              shown && closed, "shown: \(shown), closed: \(closed)")

        let pasting = RedshiftPastedTokenView(subject: subject, kind: .identityCenterAccessToken, problem: nil) { _ in }
        let pasted = await shows(pasting, "Redshift signs you in to pugshop in us-west-2 with an access token from IAM Identity Center.")
        let nameless = RedshiftSignInSubject(connectionID: open.id, connectionName: open.name, host: "", user: "", server: "")
        let unnamed = await shows(RedshiftSignInWaitingView(wait: .browser(address), subject: nameless, openAgain: {}, cancel: {}),
                                  "Finish signing in there; PuggleDB connects when you have.")
        check("redshift sign-in: the waiting sheet and the token sheet name a connection found through AWS by its cluster in its region, and name nothing when nothing names it",
              named && pasted && unnamed, "waiting: \(named), token: \(pasted), unnamed: \(unnamed)")
    }

    /// Turns on what an assistive app turns on, for SwiftUI to make the accessibility elements these checks read.
    private static func signInAssistive(_ on: Bool) {
        _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on), with: "AXEnhancedUserInterface" as NSString)
    }

    /// The labels, titles and values VoiceOver finds under an element, depth first.
    private static func signInTexts(under element: Any) -> [String] {
        let own = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { accessibilityText($0, of: element) }
        return own + ((accessibilityAttribute("accessibilityChildren", of: element) as? [Any]) ?? []).flatMap { signInTexts(under: $0) }
    }

    /// Whether a view, drawn in a window of its own off the screen, shows `sentence` in one of its texts.
    private static func shows(_ view: some View, _ sentence: String) async -> Bool {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let shown = await waitFor(2) { signInTexts(under: host).contains { $0.contains(sentence) } }
        window.contentView = nil
        return shown
    }

    /// Connection ▸ Sign Out of Identity Providers is a Redshift window's, and forgets every sign-in this run holds: a
    /// pasted token here, and the keychain's refresh token of a saved connection that signs in through the browser.
    private static func checkRedshiftSignOut(_ controller: RedshiftWindowController) async {
        let app = controller.app
        let item = RedshiftWindowController.redshiftSignInMenuItems.first
        let action = #selector(RedshiftWindowController.signOutOfIdentityProviders(_:))
        let pasted = redshiftSignInProfile(.identityProviderToken(RedshiftTokenSettings(source: .pasted)))
        RedshiftPastedTokens.setPastedToken("eyJ.pasted.token", for: pasted.id)
        let browser = SavedConnection(redshift: redshiftSignInProfile(.browserSSO(RedshiftSSOSettings(kind: .oidc)), name: "Pug Shop (sign-out)"))
        try? await app.library.save(browser, secrets: ConnectionSecrets())
        RedshiftSignInPrompter.selfTestKept = []
        await RedshiftSignInPrompter.signOutAll()
        let kept = RedshiftSignInPrompter.selfTestKept ?? []
        await app.library.delete([browser.id])
        check("redshift sign-in: Connection ▸ Sign Out of Identity Providers is a Redshift window's, forgets pasted tokens, and deletes saved connections' refresh tokens",
              item?.item.title == "Sign Out of Identity Providers" && item?.menu == .connection && controller.canPerformRedshiftSignInCommand(action) == true
                  && MenuBuilder.owners(of: action) == [.redshift] && !RedshiftPastedTokens.hasPastedToken(for: pasted.id)
                  && kept.contains("oauthRefreshToken=nil"),
              "\(item?.item.title ?? "no item") \(kept)")
    }

    // MARK: Helpers

    /// A connection to the made-up cluster "pugshop" in us-west-2 that signs in as `authentication` says, with an ID of
    /// its own.
    private static func redshiftSignInProfile(_ authentication: RedshiftAuthentication, name: String = "Pug Shop (sign-in)") -> RedshiftProfile {
        RedshiftProfile(name: name, host: "pugshop.c0ffee123abc.us-west-2.redshift.amazonaws.com", database: "dev", authentication: authentication)
    }

    /// Signs in for `profile` with the app's prompts, through its sign-in method's credential provider, while `browser`
    /// plays the person's browser with each address PuggleDB opens (giving the page it came back to): what the sign-in
    /// gave or threw, and those pages.
    private static func redshiftSignIn(_ profile: RedshiftProfile, secrets: ConnectionSecrets = ConnectionSecrets(),
                                       browser: ((URL) async -> String?)? = nil) async -> (credential: RedshiftCredential?, error: (any Error)?, pages: [String]) {
        let context = RedshiftSignInContext(profile: profile, secrets: secrets, interaction: RedshiftSignInPrompts())
        let finished = OSAllocatedUnfairLock(initialState: false)
        let task = Task.detached { () -> Result<RedshiftCredential, any Error> in
            defer { finished.withLock { $0 = true } }
            do {
                return .success(try await profile.authentication.credentialProvider(in: context).credential(for: profile.effectiveDatabase))
            } catch {
                return .failure(error)
            }
        }
        var pages: [String] = []
        var seen = RedshiftSignInPrompter.selfTestOpened?.count ?? 0
        for _ in 0..<1_000 where !finished.withLock({ $0 }) {
            let opened = RedshiftSignInPrompter.selfTestOpened ?? []
            if let browser, opened.count > seen {
                let address = opened[seen]
                seen += 1
                if let page = await browser(address) { pages.append(page) }
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if !finished.withLock({ $0 }) { task.cancel() }
        switch await task.value {
        case .success(let credential): return (credential, nil, pages)
        case .failure(let error): return (nil, error, pages)
        }
    }

    /// A query item of an address.
    private static func item(_ name: String, of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    /// The page `address` answers a GET with, with `query` added, as the browser would fetch it.
    private static func redshiftFetch(_ address: String, adding query: [String: String]) async -> String? {
        guard var components = URLComponents(string: address) else { return nil }
        if components.path.isEmpty { components.path = "/" }
        components.queryItems = (components.queryItems ?? []) + query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { return nil }
        return await redshiftLoad(URLRequest(url: url))
    }

    /// The page `address` answers a form post with, as the browser would post it.
    private static func redshiftPost(_ form: [String: String], to address: String) async -> String? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = form.sorted { $0.key < $1.key }.map { field in
            (field.key.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") + "=" + (field.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }
        request.httpBody = Data(encoded.joined(separator: "&").utf8)
        return await redshiftLoad(request)
    }

    private static func redshiftLoad(_ request: URLRequest) async -> String? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, _) = try? await session.data(for: request) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Live, against the stand-in

    /// SAML: the window opens the stand-in's SAML page, whose provider posts its response to PuggleDB's listener; AWS STS
    /// takes it for the role it offers, and GetClusterCredentials gives the person's temporary password, which the
    /// stand-in's front takes. Connecting again reuses the sign-in without the browser; a connection that names no host
    /// finds its cluster's endpoint in AWS with the role's credentials; a role that may not get a password, a database
    /// user nobody made that the connection doesn't create, and a sign-in the provider refuses, each fail in the window
    /// with what to do and AWS's, Redshift's or the provider's words.
    private static func checkRedshiftLiveSAML(_ run: RedshiftLiveRun, _ aws: DebugLaunchOptions.RedshiftStandInLine.AWS) async {
        guard let port = RedshiftSelfTestIdentityProvider.freePort().map(Int.init) else {
            check("redshift live sign-in: a free port on this Mac is found for PuggleDB's listener", false)
            return
        }
        let saml = RedshiftSSOSettings(kind: .saml, loginURL: aws.samlLoginURL + "?port=\(port)", listenPort: port)
        guard let saved = redshiftLiveConnection("Pug Shop (SAML)", .browserSSO(saml)) else { return }
        let first = await redshiftLiveConnect(run, saved)
        check("redshift live sign-in: SAML signs a Redshift window in to the stand-in through its provider's page, PuggleDB's listener, AWS STS and GetClusterCredentials, as the person the provider names",
              first.user?.contains("alice") == true && first.opened.map(\.absoluteString) == [saml.loginURL], first.detail)
        let again = await redshiftLiveConnect(run, saved)
        check("redshift live sign-in: connecting the SAML connection again reuses its sign-in, without the browser",
              again.user != nil && again.user == first.user && again.opened.isEmpty, again.detail)

        guard let line = DebugLaunchOptions.redshiftStandIn, let cluster = line.endpoint(for: .provisioned),
              let hostless = redshiftLiveConnection("Pug Shop (SAML, found through AWS)", .browserSSO(saml), cluster: (cluster.target, line.region)) else {
            check("redshift live sign-in: the stand-in's line names its cluster and region", false)
            return
        }
        let found = await redshiftLiveConnect(run, hostless)
        check("redshift live sign-in: a SAML connection that names no host finds its cluster's endpoint in AWS with the IAM role's credentials, and signs in there",
              found.user?.contains("alice") == true, found.detail)

        let copy = RedshiftSSOSettings(kind: .saml, loginURL: aws.samlLoginURL + "?port=\(port)&roles=puggledb-copy", listenPort: port)
        guard let copying = redshiftLiveConnection("Pug Shop (SAML, the COPY role)", .browserSSO(copy)) else { return }
        let notAllowed = await redshiftLiveConnect(run, copying)
        check("redshift live sign-in: an IAM role that may not get a database password fails in the window, naming the call to allow, with AWS's words",
              notAllowed.user == nil && notAllowed.failure?.contains("The IAM role puggledb-copy isn’t allowed to call redshift:GetClusterCredentials") == true
                && notAllowed.failure?.contains("(AccessDenied)") == true, notAllowed.detail)

        let never = RedshiftSSOSettings(kind: .saml, loginURL: saml.loginURL, autoCreate: false, listenPort: port)
        guard let uncreated = redshiftLiveConnection("Pug Shop (SAML, a user nobody made)", .browserSSO(never), user: "puggledb_nobody") else { return }
        let nobody = await redshiftLiveConnect(run, uncreated)
        check("redshift live sign-in: a SAML connection for a database user that doesn't exist, which it doesn't create, fails in the window with Redshift's refusal of IAM:puggledb_nobody and says the user may not exist yet, naming the setting that creates it",
              nobody.user == nil && nobody.failure?.contains("IAM:puggledb_nobody") == true
                && nobody.failure?.contains("The database user puggledb_nobody may not exist yet: set “Create the user” to “When it doesn’t exist”") == true,
              nobody.detail)

        let denied = RedshiftSSOSettings(kind: .saml, loginURL: aws.identityProviderURL + "/deny/saml/start?port=\(port)", listenPort: port)
        guard let refused = redshiftLiveConnection("Pug Shop (SAML, refused)", .browserSSO(denied)) else { return }
        let declined = await redshiftLiveConnect(run, refused)
        check("redshift live sign-in: when the identity provider refuses the SAML sign-in, the window says so, with the provider's words",
              declined.user == nil && declined.failure?.contains("didn’t sign you in") == true && declined.failure?.contains("The identity provider said:") == true,
              declined.detail)
        await run.app.library.delete([saved.id, hostless.id, copying.id, uncreated.id, refused.id])
    }

    /// OpenID Connect: the window opens the provider's authorization page found by discovery, which sends the browser
    /// back to PuggleDB's listener with a code; the ID token it's exchanged for gets the IAM role's credentials from AWS
    /// STS, and GetClusterCredentials the temporary password of the person the token names, a database user Redshift
    /// creates on first use (as the connection asks: the provider doesn't say).
    private static func checkRedshiftLiveOpenIDConnect(_ run: RedshiftLiveRun, _ aws: DebugLaunchOptions.RedshiftStandInLine.AWS) async {
        guard let port = RedshiftSelfTestIdentityProvider.freePort().map(Int.init) else {
            check("redshift live sign-in: a free port on this Mac is found for PuggleDB's listener", false)
            return
        }
        let oidc = RedshiftSSOSettings(kind: .oidc, issuerURL: aws.oidcIssuer, clientID: aws.oidcClientID, roleARN: aws.oidcRoleARN, autoCreate: true,
                                       listenPort: port)
        guard let saved = redshiftLiveConnection("Pug Shop (OpenID Connect)", .browserSSO(oidc)) else { return }
        let signedIn = await redshiftLiveConnect(run, saved)
        check("redshift live sign-in: OpenID Connect signs a Redshift window in with PKCE, the ID token taken by AWS STS for the IAM role, and GetClusterCredentials, as the person the token names",
              signedIn.user?.contains("alice") == true && signedIn.opened.count == 1, signedIn.detail)
        await run.app.library.delete([saved.id])
    }

    /// IAM Identity Center: PuggleDB registers with the fake AWS endpoint's IAM Identity Center, the browser signs in at
    /// its /authorize and comes back to PuggleDB's listener, and Redshift takes the access token as AwsIdc; the refresh
    /// token is kept with the connection, which is given back for `checkRedshiftLiveExpiry` (nil when it wasn't made).
    private static func checkRedshiftLiveIdentityCenter(_ run: RedshiftLiveRun, _ aws: DebugLaunchOptions.RedshiftStandInLine.AWS) async -> SavedConnection? {
        guard let port = RedshiftSelfTestIdentityProvider.freePort().map(Int.init) else {
            check("redshift live sign-in: a free port on this Mac is found for PuggleDB's listener", false)
            return nil
        }
        let identityCenter = RedshiftSSOSettings(kind: .identityCenter, issuerURL: aws.identityCenterIssuerURL, region: aws.identityCenterRegion,
                                                 listenPort: port)
        guard let saved = redshiftLiveConnection("Pug Shop (IAM Identity Center)", .browserSSO(identityCenter)) else { return nil }
        let kept = RedshiftSignInPrompter.selfTestKept?.count ?? 0
        let signedIn = await redshiftLiveConnect(run, saved)
        let refresh = (RedshiftSignInPrompter.selfTestKept ?? []).dropFirst(kept).contains { $0.hasPrefix(SecretKind.oauthRefreshToken.rawValue + "=") && !$0.hasSuffix("=nil") }
        check("redshift live sign-in: IAM Identity Center signs a Redshift window in with its access token, which Redshift takes as AwsIdc, after the browser comes back to PuggleDB's listener, and keeps the refresh token",
              signedIn.user?.contains("alice") == true && signedIn.opened.first?.absoluteString.hasPrefix(aws.awsURL + "/authorize?") == true
                && refresh, signedIn.detail + ", refresh token kept: \(refresh)")
        return saved
    }

    /// Once the stand-in's providers expire everything they gave (`/standin/expire`), connecting the IAM Identity Center
    /// connection again is refused its access token, the refresh token is refused and forgotten, and the browser signs
    /// in afresh, keeping the new refresh token.
    private static func checkRedshiftLiveExpiry(_ run: RedshiftLiveRun, _ aws: DebugLaunchOptions.RedshiftStandInLine.AWS, _ saved: SavedConnection) async {
        var expired: String?
        if let hook = URL(string: aws.identityProviderURL + "/standin/expire") { expired = await redshiftLoad(URLRequest(url: hook)) }
        let keptBefore = RedshiftSignInPrompter.selfTestKept?.count ?? 0
        let again = await redshiftLiveConnect(run, saved)
        let keptAgain = Array((RedshiftSignInPrompter.selfTestKept ?? []).dropFirst(keptBefore))
        let forgotten = keptAgain.firstIndex(of: SecretKind.oauthRefreshToken.rawValue + "=nil")
        let renewed = forgotten.map { index in keptAgain[(index + 1)...].contains { !$0.hasSuffix("=nil") } } ?? false
        check("redshift live sign-in: once IAM Identity Center has expired what it gave, connecting again forgets the refused refresh token, signs in afresh in the browser, and keeps the new one",
              expired != nil && again.user?.contains("alice") == true && again.opened.count == 1 && renewed,
              again.detail + ", kept: \(keptAgain.map { $0.hasSuffix("=nil") ? $0 : "a new refresh token" }), expired: \(expired ?? "no answer")")
        await run.app.library.delete([saved.id])
    }

    /// Microsoft Entra ID through Redshift's native identity provider: the window opens the Entra-like tenant's page,
    /// which posts the code to PuggleDB's listener itself (form_post), and Redshift takes the access token as AzureAD
    /// with the identity provider's name.
    private static func checkRedshiftLiveEntra(_ run: RedshiftLiveRun, _ aws: DebugLaunchOptions.RedshiftStandInLine.AWS) async {
        guard let port = RedshiftSelfTestIdentityProvider.freePort().map(Int.init) else {
            check("redshift live sign-in: a free port on this Mac is found for PuggleDB's listener", false)
            return
        }
        let provider = DebugLaunchOptions.redshiftStandIn?.identityProviders.first { $0.type.lowercased().contains("azure") }?.name ?? ""
        let entra = RedshiftTokenSettings(source: .browser, providerName: provider, tenantID: aws.entraTenantID, clientID: aws.entraClientID,
                                          scope: aws.entraScope, authority: aws.entraAuthority, listenPort: port)
        guard let saved = redshiftLiveConnection("Pug Shop (Microsoft Entra ID)", .identityProviderToken(entra)) else { return }
        let signedIn = await redshiftLiveConnect(run, saved)
        check("redshift live sign-in: Microsoft Entra ID signs a Redshift window in through Redshift's identity provider \(provider.isEmpty ? "(unnamed)" : provider), its tenant posting the code back and Redshift taking the access token as AzureAD",
              !provider.isEmpty && signedIn.user?.contains("alice") == true && signedIn.opened.count == 1, signedIn.detail)
        await run.app.library.delete([saved.id])
    }

    /// A pasted token: one the stand-in's Entra-like tenant minted for bob (`/standin/token`), pasted when the window
    /// asks, goes to Redshift as AzureAD with the identity provider's name, and signs in as the person it names.
    private static func checkRedshiftLivePastedToken(_ run: RedshiftLiveRun, _ aws: DebugLaunchOptions.RedshiftStandInLine.AWS) async {
        let provider = DebugLaunchOptions.redshiftStandIn?.identityProviders.first { $0.type.lowercased().contains("azure") }?.name ?? ""
        var minted: String?
        if let hook = URL(string: aws.identityProviderURL + "/standin/token?kind=entra&user=bob") { minted = await redshiftLoad(URLRequest(url: hook)) }
        let token = minted?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pasted = RedshiftTokenSettings(source: .pasted, pastedKind: .identityProviderJWT, providerName: provider)
        guard !token.isEmpty, let saved = redshiftLiveConnection("Pug Shop (pasted token)", .identityProviderToken(pasted)) else {
            check("redshift live sign-in: the stand-in's Entra-like tenant mints a token to paste", false, minted ?? "no answer")
            return
        }
        RedshiftSignInPrompter.selfTestToken = token
        RedshiftSignInPrompter.selfTestProblems = []
        let signedIn = await redshiftLiveConnect(run, saved)
        RedshiftSignInPrompter.selfTestToken = nil
        check("redshift live sign-in: a pasted token is asked for once, goes to Redshift as AzureAD with the identity provider's name, and signs a Redshift window in as the person it names",
              !provider.isEmpty && signedIn.user?.contains("bob") == true && RedshiftSignInPrompter.selfTestProblems == [nil] && signedIn.opened.isEmpty,
              signedIn.detail + ", asked: \(RedshiftSignInPrompter.selfTestProblems.map { $0 ?? "first" })")
        await run.app.library.delete([saved.id])
    }

    // MARK: Live connections

    /// A connection to the stand-in's cluster that signs in as `authentication` says, as the database `user` (by default
    /// none: the identity provider names who signs in), trusting the stand-in's CA; with `cluster`, it names no host but
    /// the cluster's identifier and region, for its endpoint to be found through AWS.
    private static func redshiftLiveConnection(_ name: String, _ authentication: RedshiftAuthentication,
                                               cluster: (identifier: String, region: String)? = nil, user: String = "") -> SavedConnection? {
        guard var saved = DebugLaunchOptions.redshiftStandInConnection(name), var profile = saved.redshift else {
            check("redshift live sign-in: a connection to the stand-in's cluster is made for \(name)", false)
            return nil
        }
        profile.user = user
        profile.authentication = authentication
        if let cluster {
            profile.host = ""
            profile.clusterIdentifier = cluster.identifier
            profile.region = cluster.region
        }
        saved.redshift = profile
        return saved
    }

    /// Saves `saved` and connects it in a Redshift window of its own, playing the browser with each address PuggleDB
    /// opens until the window connects or fails (a minute at most), then closes the window: who the session signed in as
    /// (`current_user`; nil when it didn't connect), the addresses opened, what the window said when it failed, and a
    /// detail for the check.
    private static func redshiftLiveConnect(_ run: RedshiftLiveRun, _ saved: SavedConnection)
        async -> (user: String?, opened: [URL], failure: String?, detail: String) {
        try? await run.app.library.save(saved, secrets: ConnectionSecrets())
        let start = RedshiftSignInPrompter.selfTestOpened?.count ?? 0
        let window = run.app.connect(saved, from: nil, inNewWindow: true)
        guard let controller = window as? RedshiftWindowController, let open = controller.workspace.connection(saved.id) else {
            window.close()
            return (nil, [], nil, "the connection didn't open in a Redshift window")
        }
        func failure() -> String? {
            if case .failed(let message) = open.state { message } else { nil }
        }
        var seen = start
        var pages: [String] = []
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, open.redshiftSession == nil || open.databases == nil, open.databasesError == nil, failure() == nil {
            let opened = RedshiftSignInPrompter.selfTestOpened ?? []
            if opened.count > seen {
                let address = opened[seen]
                seen += 1
                pages.append(await redshiftLiveBrowse(address) ?? "no page")
            } else {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        var user: String?
        if let session = open.redshiftSession { user = await redshiftCurrentUser(session) }
        let opened = Array((RedshiftSignInPrompter.selfTestOpened ?? []).dropFirst(start))
        let failed = failure() ?? open.databasesError
        controller.workspace.disconnect(saved.id)
        controller.window?.close()
        let shown = pages.map { page in
            let text = page.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return String(text.prefix(120))
        }
        return (user, opened, failed, "user: \(user ?? "none"), opened: \(opened.map(\.absoluteString)), failure: \(failed ?? "none"), pages: \(shown)")
    }

    /// Who `session` is signed in as (`current_user`), with a time limit of its own: nil when it doesn't answer within 30
    /// seconds. The question isn't waited for after that; closing the window ends it.
    private static func redshiftCurrentUser(_ session: any RedshiftSession) async -> String? {
        let (answers, answer) = AsyncStream<String?>.makeStream()
        let asking = Task {
            answer.yield((try? await session.query("SELECT current_user", in: ""))?.rows.first?.first.flatMap { $0 })
            answer.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: .seconds(30))
            answer.yield(nil)
            answer.finish()
        }
        defer { timer.cancel() }
        var first = answers.makeAsyncIterator()
        let user = await first.next() ?? nil
        if user == nil { asking.cancel() }
        return user
    }

    /// The person's browser at the stand-in: opens `url` and follows its redirects itself, reading localhost as 127.0.0.1,
    /// where PuggleDB listens; the last page's text, nil when a page couldn't be loaded. Scripts on pages don't run: the
    /// stand-in's providers hand PuggleDB's listener their answer from their own side.
    private static func redshiftLiveBrowse(_ url: URL) async -> String? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: RedshiftSelfTestRedirectStopper(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var next = url
        for _ in 0..<10 {
            let request = URLRequest(url: next, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            guard let (data, response) = try? await session.data(for: request) else { return nil }
            let page = String(decoding: data, as: UTF8.self)
            guard let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode), let location = http.value(forHTTPHeaderField: "Location"),
                  let resolved = URL(string: location, relativeTo: next)?.absoluteURL,
                  var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false) else { return page }
            if components.host == "localhost" { components.host = "127.0.0.1" }
            guard let target = components.url else { return page }
            next = target
        }
        return nil
    }
}

/// A made-up identity provider and AWS on this Mac for the sign-in checks: plain HTTP on 127.0.0.1, as a local stand-in
/// would be. It answers every request with the reply the check in progress scripts (AWS STS, Amazon Redshift's
/// GetClusterCredentials, IAM Identity Center's OIDC service, Microsoft Entra ID's token endpoint), and keeps what it was
/// sent. The names, keys and tokens are made up.
nonisolated final class RedshiftSelfTestIdentityProvider: Sendable {
    /// A request as it arrived.
    struct Request: Sendable {
        var method: String
        var path: String
        /// By lowercased name.
        var headers: [String: String]
        var body: Data

        /// The body's form fields (`application/x-www-form-urlencoded`), by name.
        var form: [String: String] {
            var components = URLComponents()
            components.percentEncodedQuery = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "+", with: "%20")
            return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        }

        /// The body's JSON object's values as text, a list's joined with commas.
        var json: [String: String] {
            guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return [:] }
            return object.compactMapValues { value -> String? in
                switch value {
                case let text as String: text
                case let list as [String]: list.joined(separator: ",")
                case let number as NSNumber: number.stringValue
                default: nil
                }
            }
        }

        /// The access key a signed request names in its Authorization header.
        var accessKeyID: String? {
            guard let authorization = headers["authorization"], let start = authorization.range(of: "Credential=") else { return nil }
            return authorization[start.upperBound...].split(separator: "/").first.map(String.init)
        }
    }

    /// A reply.
    struct Reply: Sendable {
        var status: Int
        var contentType: String
        var body: String
        var headers: [String: String] = [:]
    }

    typealias Respond = @Sendable (Request) -> Reply

    /// The IAM roles the SAML response offers, and IAM's name for the identity provider.
    static let analystRole = "arn:aws:iam::123456789012:role/Analyst"
    static let adminRole = "arn:aws:iam::123456789012:role/Admin"
    static let samlProvider = "arn:aws:iam::123456789012:saml-provider/PugShop"
    /// The access key AWS STS gives the role.
    static let roleKeyID = "ASIAPUGGLEDBSELFTEST1"

    private let listener: NWListener
    /// Its port on 127.0.0.1.
    let port: UInt16
    private let respond: OSAllocatedUnfairLock<Respond>
    private let kept: OSAllocatedUnfairLock<[Request]>

    private init(listener: NWListener, port: UInt16, respond: OSAllocatedUnfairLock<Respond>, kept: OSAllocatedUnfairLock<[Request]>) {
        self.listener = listener
        self.port = port
        self.respond = respond
        self.kept = kept
    }

    /// Starts it on a free port of 127.0.0.1; nil when it can't listen.
    static func start() async -> RedshiftSelfTestIdentityProvider? {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        let queue = DispatchQueue(label: "PuggleDB.selftest-redshift-identity-provider")
        let respond = OSAllocatedUnfairLock<Respond>(initialState: { _ in notFound })
        let kept = OSAllocatedUnfairLock(initialState: [Request]())
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            serve(connection, buffered: Data(), respond: respond, kept: kept)
        }
        let started = OSAllocatedUnfairLock(initialState: false)
        let port: UInt16? = await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { state in
                let port: UInt16?
                switch state {
                case .ready: port = listener.port?.rawValue
                case .failed, .cancelled: port = nil
                default: return
                }
                let first = started.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: port) }
            }
            listener.start(queue: queue)
        }
        guard let port else {
            listener.cancel()
            return nil
        }
        return RedshiftSelfTestIdentityProvider(listener: listener, port: port, respond: respond, kept: kept)
    }

    /// Its address: "http://127.0.0.1:<port>".
    var baseURL: String { "http://127.0.0.1:\(port)" }

    /// Its address, for `AWSServiceEndpoints.override`.
    var url: URL? { URL(string: baseURL) }

    /// Answers every request from now on with `respond`, and forgets what was sent before.
    func answer(_ respond: @escaping Respond) {
        self.respond.withLock { $0 = respond }
        kept.withLock { $0 = [] }
    }

    /// What it was sent since the last `answer`, in order.
    var requests: [Request] { kept.withLock { $0 } }

    func stop() {
        listener.cancel()
    }

    // MARK: Replies

    static let notFound = Reply(status: 404, contentType: "text/plain", body: "Not found")

    static func json(_ object: [String: Any], status: Int = 200, headers: [String: String] = [:]) -> Reply {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return Reply(status: status, contentType: "application/json", body: String(decoding: data, as: UTF8.self), headers: headers)
    }

    static func xml(_ text: String, status: Int = 200) -> Reply {
        Reply(status: status, contentType: "text/xml", body: text)
    }

    /// AWS STS's answer to `action`: the role's made-up keys, for an hour.
    static func assumedRole(_ action: String) -> Reply {
        let expiration = Date().addingTimeInterval(3600).formatted(.iso8601)
        return xml("""
            <\(action)Response xmlns="https://sts.amazonaws.com/doc/2011-06-15/">
              <\(action)Result>
                <Credentials>
                  <AccessKeyId>\(roleKeyID)</AccessKeyId>
                  <SecretAccessKey>PuggleDBSelfTestRoleSecret000000000000001</SecretAccessKey>
                  <SessionToken>PuggleDBSelfTestSessionToken+0001==</SessionToken>
                  <Expiration>\(expiration)</Expiration>
                </Credentials>
                <AssumedRoleUser><AssumedRoleId>AROAPUGSHOP:jane</AssumedRoleId><Arn>arn:aws:sts::123456789012:assumed-role/Admin/jane</Arn></AssumedRoleUser>
              </\(action)Result>
              <ResponseMetadata><RequestId>5f1c2a3b-0000-4000-8000-0000000000a1</RequestId></ResponseMetadata>
            </\(action)Response>
            """)
    }

    /// Amazon Redshift's answer to GetClusterCredentials: a password for `user`, for 15 minutes.
    static func databasePassword(user: String) -> Reply {
        let expiration = Date().addingTimeInterval(900).formatted(.iso8601)
        return xml("""
            <GetClusterCredentialsResponse xmlns="http://redshift.amazonaws.com/doc/2012-12-01/">
              <GetClusterCredentialsResult>
                <DbUser>\(user)</DbUser>
                <DbPassword>PuggleDBSelfTestPassword/0001+</DbPassword>
                <Expiration>\(expiration)</Expiration>
              </GetClusterCredentialsResult>
              <ResponseMetadata><RequestId>5f1c2a3b-0000-4000-8000-0000000000a2</RequestId></ResponseMetadata>
            </GetClusterCredentialsResponse>
            """)
    }

    /// An AWS Query API error.
    static func awsError(_ code: String, _ message: String, status: Int) -> Reply {
        xml("""
            <ErrorResponse>
              <Error><Type>Sender</Type><Code>\(code)</Code><Message>\(message)</Message></Error>
              <RequestId>5f1c2a3b-0000-4000-8000-0000000000a3</RequestId>
            </ErrorResponse>
            """, status: status)
    }

    /// The identity provider's SAML response for jane, offering the Analyst and Admin roles (the second with the
    /// identity provider first, as some send it), base64 as its form posts it.
    static func samlResponse() -> String {
        let issued = Date().formatted(.iso8601)
        let xml = """
            <samlp:Response xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol" xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion" ID="_pugshop-response-1" Version="2.0" IssueInstant="\(issued)">
              <saml:Issuer>http://127.0.0.1/pugshop</saml:Issuer>
              <samlp:Status><samlp:StatusCode Value="urn:oasis:names:tc:SAML:2.0:status:Success"/></samlp:Status>
              <saml:Assertion ID="_pugshop-assertion-1" Version="2.0" IssueInstant="\(issued)">
                <saml:Issuer>http://127.0.0.1/pugshop</saml:Issuer>
                <saml:Subject><saml:NameID>jane@pugshop.example</saml:NameID></saml:Subject>
                <saml:AttributeStatement>
                  <saml:Attribute Name="https://aws.amazon.com/SAML/Attributes/Role">
                    <saml:AttributeValue>\(analystRole),\(samlProvider)</saml:AttributeValue>
                    <saml:AttributeValue>\(samlProvider),\(adminRole)</saml:AttributeValue>
                  </saml:Attribute>
                  <saml:Attribute Name="https://aws.amazon.com/SAML/Attributes/RoleSessionName">
                    <saml:AttributeValue>jane@pugshop.example</saml:AttributeValue>
                  </saml:Attribute>
                  <saml:Attribute Name="https://redshift.amazon.com/SAML/Attributes/DbUser"><saml:AttributeValue>jane</saml:AttributeValue></saml:Attribute>
                  <saml:Attribute Name="https://redshift.amazon.com/SAML/Attributes/DbGroups"><saml:AttributeValue>analysts</saml:AttributeValue></saml:Attribute>
                </saml:AttributeStatement>
              </saml:Assertion>
            </samlp:Response>
            """
        return Data(xml.utf8).base64EncodedString()
    }

    /// PKCE's S256 challenge for a verifier (RFC 7636).
    static func challenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    // MARK: Ports

    /// A port on 127.0.0.1 that nothing listens on now, for PuggleDB's listener; nil when none was found. It's below
    /// macOS's ephemeral range (49152 and up), where every app's outgoing connections get their ports, so none of them
    /// takes it before the listener does; the first one tried is random, so runs side by side seldom try the same.
    static func freePort() -> UInt16? {
        let first = Int.random(in: 20_000..<45_000)
        return (first..<first + 500).lazy.map { UInt16($0) }.first { isFree($0) }
    }

    /// Whether a listener could take `port` of 127.0.0.1 now, and hold it on ::1 as PuggleDB's does.
    static func isFree(_ port: UInt16) -> Bool {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return false }
        defer { close(socket) }
        var reuse: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = loopback(port: port)
        let isFreeOnIPv4 = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        return isFreeOnIPv4 && isFreeOnIPv6Loopback(port)
    }

    /// Whether `port` of ::1 is free, or this Mac has no ::1.
    private static func isFreeOnIPv6Loopback(_ port: UInt16) -> Bool {
        let socket = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard socket >= 0 else { return true }
        defer { close(socket) }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0 }
        }
        return bound || errno != EADDRINUSE
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        return address
    }

    // MARK: Serving

    /// Reads a request from `connection`, answers it and closes the connection.
    private static func serve(_ connection: NWConnection, buffered: Data, respond: OSAllocatedUnfairLock<Respond>,
                              kept: OSAllocatedUnfairLock<[Request]>) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            var buffer = buffered
            if let data { buffer.append(data) }
            guard let request = request(in: buffer) else {
                if error != nil || isComplete { connection.cancel() } else { serve(connection, buffered: buffer, respond: respond, kept: kept) }
                return
            }
            kept.withLock { $0.append(request) }
            let reply = respond.withLock { $0 }(request)
            let body = Data(reply.body.utf8)
            var head = "HTTP/1.1 \(reply.status) \(HTTPURLResponse.localizedString(forStatusCode: reply.status))\r\n"
            head += "Content-Type: \(reply.contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
            for (name, value) in reply.headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
            connection.send(content: Data((head + "\r\n").utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    /// The request in `buffer` once its head and its body (by Content-Length) are in; nil until then.
    private static func request(in buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count == 3 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = headers["content-length"].flatMap { Int($0) } ?? 0
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return nil }
        let path = URLComponents(string: "http://127.0.0.1" + first[1])?.path ?? String(first[1])
        return Request(method: String(first[0]), path: path, headers: headers, body: Data(body.prefix(length)))
    }
}

/// Stops the self-test's browser at each redirect, for it to follow the redirect itself, as `checkRedshiftLiveSignIn`'s
/// browser does to read localhost as 127.0.0.1. (The completion handler's form: the app's compiler fails on the async
/// one's Objective-C thunk.)
nonisolated final class RedshiftSelfTestRedirectStopper: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif

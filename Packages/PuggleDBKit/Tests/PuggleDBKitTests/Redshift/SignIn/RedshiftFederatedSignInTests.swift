import Foundation
import Testing
@testable import PuggleDBKit

private typealias Support = RedshiftSignInTestSupport
private typealias Person = RedshiftSignInTestPerson

@Suite("Redshift federated sign-ins, scripted", .serialized, .timeLimit(.minutes(1)))
struct RedshiftFederatedSignInTests {
    static let dbUser = RedshiftSAMLResponse.dbUserAttribute
    static let dbGroups = RedshiftSAMLResponse.dbGroupsAttribute
    static let loginURL = "https://idp.example.test/app/aws/sso"

    static func saml(port: Int, preferredRole: String = "") -> RedshiftSSOSettings {
        RedshiftSSOSettings(kind: .saml, loginURL: loginURL, preferredRole: preferredRole, listenPort: port)
    }

    // MARK: SAML

    @Test("SAML: the response comes back to the listener, the person picks one of two roles, AWS STS gets the assertion as posted, and the password is for the response's user and groups; later sessions reuse it: catches the browser opened for every session")
    func saml() async throws {
        let port = try Support.freePort()
        let posted = Support.samlResponse(roles: [Support.analyst, Support.admin],
                                          attributes: [Self.dbUser: ["alice"], Self.dbGroups: ["Analysts"], RedshiftSAMLResponse.autoCreateAttribute: ["true"]])
        let person = Person(browser: Person.postingSAML(posted, port: port), choose: { $0.first })
        let logins = RedshiftScriptedDatabaseLogins()
        let signIn = Support.signIn(Support.target(), .singleSignOn(Self.saml(port: port)), person: person, logins: logins)
        let calls = try await ScriptedAWSEndpoint.with({ call in Support.assumed(call.action) }) { endpoint in
            let first = try await signIn.credentials()
            #expect(first == .password(RedshiftPasswordCredential(user: "IAM:alice", password: "temporary-password", expiration: first.expiration)))
            #expect(try await signIn.credentials() == first)
            return endpoint.calls
        }
        let login = URL(string: Self.loginURL)!
        #expect(person.opened == [login] && person.waits == [.browser(login), nil])
        #expect(person.offeredRoles == [[Support.analyst, Support.admin]])
        let call = try #require(calls.first)
        #expect(calls.count == 1 && !call.isSigned && call.action == "AssumeRoleWithSAML" && call.form["Version"] == "2011-06-15")
        #expect(call.form["RoleArn"] == Support.analyst.roleARN && call.form["PrincipalArn"] == Support.analyst.principalARN)
        #expect(call.form["SAMLAssertion"] == posted)
        let asked = try #require(logins.requests.first)
        #expect(logins.requests.count == 1 && asked.keyID == "ASIAPUGGLEDBROLE0003")
        #expect(asked.request.dbUser == "alice" && asked.request.dbGroups == ["Analysts"] && asked.request.autoCreate == true)
        #expect(asked.request.durationSeconds == 900 && asked.request.action == "redshift:GetClusterCredentials")
    }

    @Test("Redshift refusing the password gets a new one with the role's credentials kept, without the browser; nobody at the Mac gets a sentence instead: catches a refused password retried as it was")
    func samlRefusedAndAlone() async throws {
        let port = try Support.freePort()
        let posted = Support.samlResponse(attributes: [Self.dbUser: ["alice"]])
        let person = Person(browser: Person.postingSAML(posted, port: port))
        let counter = LockedValue(0)
        let logins = RedshiftScriptedDatabaseLogins { request in
            let count = counter.withLock { value -> Int in
                value += 1
                return value
            }
            return RedshiftPasswordCredential(user: "IAM:alice", password: "password-\(count)", expiration: Date().addingTimeInterval(900))
        }
        let target = Support.target()
        let signIn = Support.signIn(target, .singleSignOn(Self.saml(port: port)), person: person, logins: logins)
        let calls = try await ScriptedAWSEndpoint.with({ call in Support.assumed(call.action) }) { endpoint in
            guard case .password(let first) = try await signIn.credentials() else { throw CancellationError() }
            signIn.refused()
            guard case .password(let second) = try await signIn.credentials() else { throw CancellationError() }
            #expect(first.password == "password-1" && second.password == "password-2")
            return endpoint.calls
        }
        #expect(calls.count == 1 && person.opened.count == 1 && logins.requests.count == 2)

        let alone = Support.signIn(Support.target(), .singleSignOn(Self.saml(port: port)), person: nil)
        let error = try await #require(throws: RedshiftSignInError.self) { try await alone.credentials() }
        #expect(error.reason == .needsPerson && error.message.contains("“Warehouse”"))
    }

    @Test("Refusals read for someone without AWS keys: the role's trust in STS, the role's permission for the password, and a preferred role the identity provider doesn't offer: catches “These AWS keys aren't allowed” shown to a federated user")
    func samlRefusals() async throws {
        let posted = Support.samlResponse(attributes: [Self.dbUser: ["alice"], Self.dbGroups: ["analysts"]])
        try await ScriptedAWSEndpoint.with({ _ in AWSReplies.xmlError("AccessDenied", "Not authorized to perform sts:AssumeRoleWithSAML", status: 403) }) { _ in
            let port = try Support.freePort()
            let signIn = Support.signIn(Support.target(), .singleSignOn(Self.saml(port: port)), person: Person(browser: Person.postingSAML(posted, port: port)))
            let error = try await #require(throws: AWSServiceError.self) { try await signIn.credentials() }
            #expect(error.localizedDescription.contains("trust policy"))
        }

        let denied = RedshiftScriptedDatabaseLogins { _ in
            throw AWSServiceError(code: "AccessDenied", message: "User is not authorized to perform redshift:GetClusterCredentials", status: 403,
                                  action: "redshift:GetClusterCredentials", region: "us-west-2")
        }
        try await ScriptedAWSEndpoint.with({ call in Support.assumed(call.action) }) { _ in
            let port = try Support.freePort()
            let signIn = Support.signIn(Support.target(), .singleSignOn(Self.saml(port: port)), person: Person(browser: Person.postingSAML(posted, port: port)),
                                        logins: denied)
            let error = try await #require(throws: RedshiftSignInError.self) { try await signIn.credentials() }
            #expect(error.message == "The IAM role Analyst isn’t allowed to call redshift:GetClusterCredentials and redshift:JoinGroup for this cluster and user. Ask whoever manages the AWS account to allow it.")
            #expect(error.detail == "AWS said: User is not authorized to perform redshift:GetClusterCredentials (AccessDenied)")
        }

        try await ScriptedAWSEndpoint.with({ call in Support.assumed(call.action) }) { endpoint in
            let port = try Support.freePort()
            let settings = Self.saml(port: port, preferredRole: "arn:aws:iam::123456789012:role/Missing")
            let signIn = Support.signIn(Support.target(), .singleSignOn(settings), person: Person(browser: Person.postingSAML(posted, port: port)))
            let error = try await #require(throws: RedshiftSignInError.self) { try await signIn.credentials() }
            #expect(error.reason == .configuration && error.message.contains(Support.analyst.roleARN))
            #expect(endpoint.calls.isEmpty)
        }
    }

    @Test("A preferred role is taken by ARN or by its name without asking, and the role chosen once is used again: catches the person asked at every sign-in")
    func roleChoice() async throws {
        let person = Person(choose: { $0.last })
        let signIn = Support.signIn(Support.target(), .singleSignOn(Self.saml(port: 0)), person: person)
        let tokens = signIn.tokens
        let roles = [Support.analyst, Support.admin]
        #expect(try await signIn.chooseRole(from: roles, settings: Self.saml(port: 0, preferredRole: "Admin"), tokens: tokens, interaction: person) == Support.admin)
        #expect(try await signIn.chooseRole(from: roles, settings: Self.saml(port: 0, preferredRole: Support.analyst.roleARN.uppercased()), tokens: tokens,
                                            interaction: person) == Support.analyst)
        #expect(try await signIn.chooseRole(from: [Support.analyst], settings: Self.saml(port: 0), tokens: tokens, interaction: person) == Support.analyst)
        #expect(person.offeredRoles.isEmpty)
        #expect(try await signIn.chooseRole(from: roles, settings: Self.saml(port: 0), tokens: tokens, interaction: person) == Support.admin)
        tokens.setRole(Support.admin)
        #expect(try await signIn.chooseRole(from: roles, settings: Self.saml(port: 0), tokens: tokens, interaction: person) == Support.admin)
        #expect(person.offeredRoles.count == 1)
    }

    @Test("The database user is the connection's unless the identity provider's may override it; groups are the connection's, else the response's, lowercased when asked; Serverless takes none: catches the connection's groups ignored")
    func databaseUser() throws {
        let saml = try RedshiftSAMLResponse(posted: Support.samlResponse(attributes: [Self.dbUser: ["alice"], Self.dbGroups: ["Analysts", "Ops"],
                                                                                      RedshiftSAMLResponse.forceLowercaseAttribute: ["true"]]))
        let bob = Support.target(user: "bob")
        let plain = try RedshiftDatabaseLoginRequest(target: bob, settings: RedshiftSSOSettings(), saml: saml, tokenUser: nil)
        #expect(plain.dbUser == "bob" && plain.dbGroups == ["analysts", "ops"] && plain.autoCreate == nil)
        #expect(try RedshiftDatabaseLoginRequest(target: bob, settings: RedshiftSSOSettings(prefersIdentityProviderUser: true), saml: saml, tokenUser: nil).dbUser == "alice")
        let overriding = try RedshiftSAMLResponse(posted: Support.samlResponse(attributes: [Self.dbUser: ["alice"],
                                                                                            RedshiftSAMLResponse.allowDbUserOverrideAttribute: ["true"]]))
        #expect(try RedshiftDatabaseLoginRequest(target: bob, settings: RedshiftSSOSettings(), saml: overriding, tokenUser: nil).dbUser == "alice")

        let own = try RedshiftDatabaseLoginRequest(target: Support.target(), settings: RedshiftSSOSettings(dbGroups: [" Finance "], autoCreate: false, durationSeconds: 7200),
                                                   saml: saml, tokenUser: nil)
        #expect(own.dbUser == "alice" && own.dbGroups == ["finance"] && own.autoCreate == false && own.durationSeconds == 3600)
        #expect(try RedshiftDatabaseLoginRequest(target: Support.target(), settings: RedshiftSSOSettings(), saml: nil, tokenUser: "carol@example.test").dbUser
            == "carol@example.test")

        let serverless = try RedshiftDatabaseLoginRequest(target: Support.target(user: "bob", serverless: true), settings: RedshiftSSOSettings(), saml: saml, tokenUser: nil)
        #expect(serverless.dbUser == nil && serverless.dbGroups.isEmpty && serverless.action == "redshift-serverless:GetCredentials")
        let nobody = try #require(throws: RedshiftSignInError.self) {
            try RedshiftDatabaseLoginRequest(target: Support.target(), settings: RedshiftSSOSettings(), saml: nil, tokenUser: nil)
        }
        #expect(nobody.reason == .configuration)
    }

    @Test("Sessions that sign in at once take turns, so the browser opens once and they share what it gave; cancelling the wait clears it and frees the port: catches two browser windows for one connection")
    func turnsAndCancel() async throws {
        let port = try Support.freePort()
        let posted = Support.samlResponse(attributes: [Self.dbUser: ["alice"]])
        let slow: Person.Browser = { url in
            try await Task.sleep(for: .milliseconds(200))
            try await Person.postingSAML(posted, port: port)(url)
        }
        let person = Person(browser: slow)
        let logins = RedshiftScriptedDatabaseLogins()
        let signIn = Support.signIn(Support.target(), .singleSignOn(Self.saml(port: port)), person: person, logins: logins)
        try await ScriptedAWSEndpoint.with({ call in Support.assumed(call.action) }) { _ in
            async let first = signIn.credentials()
            async let second = signIn.credentials()
            let (one, two) = try await (first, second)
            #expect(one == two)
        }
        #expect(person.opened.count == 1 && logins.requests.count == 1)

        let waitingPort = try Support.freePort()
        let idle = Person()
        let waiting = Support.signIn(Support.target(), .singleSignOn(Self.saml(port: waitingPort)), person: idle)
        let task = Task { try await waiting.credentials() }
        while idle.opened.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(idle.waits == [.browser(URL(string: Self.loginURL)!), nil])
        try await Task.sleep(for: .milliseconds(100))
        let again = RedshiftSignInListener(port: UInt16(waitingPort), expecting: .samlResponse)
        #expect(try await again.start() == UInt16(waitingPort))
        again.stop()
    }

    @Test("A connection with no host finds its cluster's or workgroup's endpoint with the IAM role's credentials the sign-in got, once a run; a role that may not look it up is told what to allow, and sign-ins without an IAM role have nothing to ask with: catches a single sign-on connection by identifier that can't connect")
    func endpointLookup() async throws {
        let posted = Support.samlResponse(attributes: [Self.dbUser: ["alice"]])
        let describe = LockedValue(true)
        try await ScriptedAWSEndpoint.with(credentials: [Support.roleCredentials], { call in
            switch call.action {
            case "DescribeClusters" where describe.value:
                return RedshiftAWSTestSupport.clusters([RedshiftAWSTestSupport.cluster(call.form["ClusterIdentifier"] ?? "",
                                                                                       address: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com", port: 5440)])
            case "DescribeClusters":
                return AWSReplies.xmlError("AccessDenied", "User is not authorized to perform: redshift:DescribeClusters", status: 403)
            case "GetWorkgroup":
                return AWSReplies.json(#"{"workgroup": \#(RedshiftAWSTestSupport.workgroup("analytics", port: 5441))}"#)
            default:
                return Support.assumed(call.action)
            }
        }) { endpoint in
            let port = try Support.freePort()
            let cluster = RedshiftSignInProvider(signIn: Support.signIn(Support.target(host: ""), .singleSignOn(Self.saml(port: port)),
                                                                        person: Person(browser: Person.postingSAML(posted, port: port))))
            _ = try await cluster.credential(for: "dev")
            let found = try #require(try await cluster.endpoint())
            #expect(found.host == "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com" && found.port == 5440)
            let again = try #require(try await cluster.endpoint())
            #expect(again.host == found.host && again.port == found.port)
            #expect(endpoint.calls.map(\.action) == ["AssumeRoleWithSAML", "DescribeClusters"])
            let lookup = try #require(endpoint.calls.last)
            #expect(lookup.isSigned && lookup.accessKeyID == Support.roleCredentials.accessKeyID && lookup.form["ClusterIdentifier"] == "examplecluster")

            let workgroupPort = try Support.freePort()
            let workgroup = RedshiftSignInProvider(signIn: Support.signIn(Support.target(serverless: true, host: ""), .singleSignOn(Self.saml(port: workgroupPort)),
                                                                          person: Person(browser: Person.postingSAML(posted, port: workgroupPort))))
            _ = try await workgroup.credential(for: "dev")
            let serverless = try #require(try await workgroup.endpoint())
            #expect(serverless.host == "analytics.123456789012.us-east-1.redshift-serverless.amazonaws.com" && serverless.port == 5441)
            #expect(endpoint.calls.last?.json == .object(["workgroupName": .string("analytics")]))

            describe.set(false)
            let deniedPort = try Support.freePort()
            let denied = RedshiftSignInProvider(signIn: Support.signIn(Support.target(host: ""), .singleSignOn(Self.saml(port: deniedPort)),
                                                                       person: Person(browser: Person.postingSAML(posted, port: deniedPort))))
            _ = try await denied.credential(for: "dev")
            let refusal = try await #require(throws: RedshiftSignInError.self) { try await denied.endpoint() }
            #expect(refusal.reason == .refused && refusal.message == "The IAM role Analyst isn’t allowed to call redshift:DescribeClusters, which finds the cluster’s endpoint. Enter the endpoint’s host in the connection’s settings, or ask whoever manages the AWS account to allow it.")
            #expect(refusal.detail == "AWS said: User is not authorized to perform: redshift:DescribeClusters (AccessDenied)")

            let calls = endpoint.calls.count
            let identityCenter = RedshiftSignInProvider(signIn: Support.signIn(Support.target(host: ""), .singleSignOn(RedshiftSSOSettings(kind: .identityCenter)),
                                                                               person: Person()))
            let token = RedshiftSignInProvider(signIn: Support.signIn(Support.target(host: ""), .identityProviderToken(RedshiftTokenSettings()), person: Person()))
            #expect(try await identityCenter.endpoint() == nil)
            #expect(try await token.endpoint() == nil)
            let unsignedIn = RedshiftSignInProvider(signIn: Support.signIn(Support.target(host: ""), .singleSignOn(Self.saml(port: try Support.freePort())),
                                                                           person: Person()))
            #expect(try await unsignedIn.endpoint() == nil)
            #expect(endpoint.calls.count == calls)
        }
    }

    @Test("Sessions waiting behind a sign-in that fails fail the same way without opening the browser again, and a sign-in that starts afterwards asks again: catches the browser opened once for each session waiting behind a refusal")
    func failureSharedWithWaiters() async throws {
        let port = try Support.freePort()
        let posted = Support.samlResponse(attributes: [Self.dbUser: ["alice"]])
        let slow: Person.Browser = { url in
            try await Task.sleep(for: .milliseconds(300))
            try await Person.postingSAML(posted, port: port)(url)
        }
        let person = Person(browser: slow)
        let signIn = Support.signIn(Support.target(), .singleSignOn(Self.saml(port: port)), person: person)
        func refusal(_ result: Result<RedshiftCredential, any Error>) -> String? {
            guard case .failure(let error) = result else { return nil }
            return (error as? AWSServiceError)?.code
        }
        try await ScriptedAWSEndpoint.with({ _ in AWSReplies.xmlError("AccessDenied", "Not authorized to perform sts:AssumeRoleWithSAML", status: 403) }) { endpoint in
            let first = Task { try await signIn.credentials() }
            while person.opened.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            let second = Task { try await signIn.credentials() }
            let third = Task { try await signIn.credentials() }
            let results = [await first.result, await second.result, await third.result]
            #expect(results.map(refusal) == ["AccessDenied", "AccessDenied", "AccessDenied"])
            #expect(person.opened.count == 1 && endpoint.calls.count == 1)

            await #expect(throws: AWSServiceError.self) { try await signIn.credentials() }
            #expect(person.opened.count == 2 && endpoint.calls.count == 2)
        }
    }

    @Test("A failure goes to the sign-ins that waited through it with the same settings, but not a cancelled sign-in's, one with nobody to ask, or one for other settings; a sign-in cancelled while it waits leaves the line at once: catches a Test Connection's mistake shown in the window")
    func failurePassedOnOnlyWhenItApplies() async throws {
        let target = Support.target()
        func tokens(_ settings: String = "saml") -> RedshiftSignInTokens {
            RedshiftSignInTokens(target: target, settings: settings, secrets: ConnectionSecrets())
        }
        /// A sign-in that takes the turn and fails with `error` once another has had time to join the line: what that
        /// other one then got.
        func waiter(behind error: any Error, settings: String = "saml") async throws -> Result<String, any Error> {
            let holding = LockedValue(false)
            let holder = Task {
                try await tokens().takingTurn { () async throws -> String in
                    holding.set(true)
                    try? await Task.sleep(for: .milliseconds(200))
                    throw error
                }
            }
            while !holding.value { try await Task.sleep(for: .milliseconds(10)) }
            let waiting = Task { try await tokens(settings).takingTurn { "signed in" } }
            _ = await holder.result
            return await waiting.result
        }

        let timedOut = RedshiftSignInError(.timedOut, "The sign-in in the browser didn’t finish within 2 minutes. Sign in again.")
        guard case .failure(let passedOn) = try await waiter(behind: timedOut) else {
            Issue.record("A sign-in that waited behind one that timed out asked again.")
            return
        }
        #expect(passedOn as? RedshiftSignInError == timedOut)
        #expect(try await waiter(behind: timedOut, settings: "edited").get() == "signed in")
        #expect(try await waiter(behind: RedshiftSignInError(.needsPerson, "Nobody is at the Mac.")).get() == "signed in")
        #expect(try await waiter(behind: CancellationError()).get() == "signed in")

        let holding = LockedValue(false)
        let held = LockedValue(false)
        let holder = Task {
            try await tokens().takingTurn { () async throws -> String in
                holding.set(true)
                try? await Task.sleep(for: .milliseconds(300))
                held.set(true)
                return "holder"
            }
        }
        while !holding.value { try await Task.sleep(for: .milliseconds(10)) }
        let cancelled = Task { try await tokens().takingTurn { "cancelled" } }
        try await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(!held.value)
        #expect(try await holder.value == "holder")
        #expect(try await tokens().takingTurn { "next" } == "next")
    }

    // MARK: OpenID Connect

    @Test("OpenID Connect: the issuer's endpoints from discovery, the code with PKCE and a nonce, the ID token to AWS STS with the person as the session, and the refresh token kept; a later run refreshes without the browser and keeps the new refresh token: catches the verifier missing from the token request")
    func openIDConnect() async throws {
        let nonce = LockedValue<String?>(nil)
        let challenge = LockedValue<String?>(nil)
        let tokenForms = LockedValue<[[String: String]]>([])
        let ownAddress = LockedValue("")
        let idp = try await TestHTTPServer.start { request in
            switch request.path {
            case "/.well-known/openid-configuration":
                let issuer = ownAddress.value
                return .json(#"{"issuer": "\#(issuer)", "authorization_endpoint": "\#(issuer)/authorize", "token_endpoint": "\#(issuer)/token"}"#)
            case "/token":
                let form = request.form
                tokenForms.withLock { $0.append(form) }
                if form["grant_type"] == "refresh_token" {
                    guard form["refresh_token"] == "rt-1" else { return .json(#"{"error": "invalid_grant", "error_description": "Token expired"}"#, status: 400) }
                    let token = Support.jwt(["email": "alice@example.test", "sub": "u1"])
                    return .json(#"{"access_token": "at-2", "id_token": "\#(token)", "refresh_token": "rt-2", "expires_in": 3600}"#)
                }
                guard form["code"] == "code-1", let verifier = form["code_verifier"], RedshiftPKCE.challenge(for: verifier) == challenge.value else {
                    return .json(#"{"error": "invalid_grant"}"#, status: 400)
                }
                let token = Support.jwt(["email": "alice@example.test", "sub": "u1", "nonce": nonce.value ?? ""])
                return .json(#"{"access_token": "at-1", "id_token": "\#(token)", "refresh_token": "rt-1", "expires_in": 3600, "token_type": "Bearer"}"#)
            default:
                return .notFound
            }
        }
        defer { idp.stop() }
        let issuer = idp.baseURL
        ownAddress.set(issuer)
        let discovery = try await TestHTTPServer.start { _ in
            .json(#"{"issuer": "\#(issuer)", "authorization_endpoint": "\#(issuer)/authorize", "token_endpoint": "\#(issuer)/token"}"#)
        }
        defer { discovery.stop() }

        let port = try Support.freePort()
        let roleARN = "arn:aws:iam::123456789012:role/WebAnalyst"
        // The endpoints are given, so discovery isn't asked; the second settings ask it.
        let given = RedshiftSSOSettings(kind: .oidc, authorizationURL: issuer + "/authorize", tokenURL: issuer + "/token", clientID: "puggledb-client",
                                        roleARN: roleARN, listenPort: port)
        let person = Person(browser: Person.redirecting(code: "code-1") { url in
            let query = Support.query(of: url)
            nonce.set(query["nonce"])
            challenge.set(query["code_challenge"])
        })
        let logins = RedshiftScriptedDatabaseLogins()
        let calls = try await ScriptedAWSEndpoint.with({ call in Support.assumed(call.action) }) { endpoint in
            let signIn = Support.signIn(Support.target(), .singleSignOn(given), person: person, logins: logins)
            _ = try await signIn.credentials()

            let later = Person()
            let kept = person.kept.first?.token
            let refreshing = Support.signIn(Support.target(), .singleSignOn(given), person: later, logins: logins,
                                            secrets: ConnectionSecrets(oauthRefreshToken: kept))
            _ = try await refreshing.credentials()
            #expect(later.opened.isEmpty && later.keptRefreshTokens.map { $0?.token } == ["rt-2"])
            return endpoint.calls
        }
        let opened = try #require(person.opened.first)
        let query = Support.query(of: opened)
        #expect(opened.absoluteString.hasPrefix(issuer + "/authorize?"))
        #expect(query["response_type"] == "code" && query["client_id"] == "puggledb-client" && query["code_challenge_method"] == "S256")
        #expect(query["redirect_uri"] == "http://localhost:\(port)/redshift/" && query["scope"] == "openid email profile offline_access")
        #expect(query["state"]?.isEmpty == false && query["nonce"]?.isEmpty == false && query["response_mode"] == nil)
        #expect(person.keptRefreshTokens.map { $0?.token } == ["rt-1"] && person.kept.allSatisfy { $0.kind == .oauthRefreshToken })
        #expect(person.keptRefreshTokens.first??.tokenURL == issuer + "/token")
        #expect(tokenForms.value.map { $0["grant_type"] } == ["authorization_code", "refresh_token"])
        #expect(tokenForms.value.first?["redirect_uri"] == "http://localhost:\(port)/redshift/" && tokenForms.value.first?["client_id"] == "puggledb-client")

        #expect(calls.count == 2 && calls.allSatisfy { $0.action == "AssumeRoleWithWebIdentity" && !$0.isSigned })
        #expect(calls.first?.form["RoleArn"] == roleARN && calls.first?.form["RoleSessionName"] == "alice@example.test")
        #expect(calls.first?.form["WebIdentityToken"]?.split(separator: ".").count == 3)
        #expect(logins.requests.map(\.request.dbUser) == ["alice@example.test", "alice@example.test"])

        // Discovery finds the endpoints from the issuer alone, and must name the same issuer.
        let found = try await RedshiftOAuthClient.openIDConnect(RedshiftSSOSettings(kind: .oidc, issuerURL: issuer, clientID: "c"), clientSecret: nil, port: 7890,
                                                                 http: RedshiftURLSessionHTTP())
        #expect(found.authorizationURL.absoluteString == issuer + "/authorize" && found.tokenURL.absoluteString == issuer + "/token")
        let elsewhere = try await #require(throws: RedshiftSignInError.self) {
            try await RedshiftOAuthClient.openIDConnect(RedshiftSSOSettings(kind: .oidc, issuerURL: discovery.baseURL, clientID: "c"), clientSecret: nil,
                                                        port: 7890, http: RedshiftURLSessionHTTP())
        }
        #expect(elsewhere.reason == .configuration && elsewhere.message.contains("another issuer"))
    }

    @Test("A refresh token the identity provider refuses is forgotten, here and in the keychain, and the person signs in again; one kept for another identity provider isn't sent; a declined sign-in says so in the provider's words: catches a dead refresh token tried at every connection")
    func openIDConnectRefusals() async throws {
        let refreshes = LockedValue<[String]>([])
        let idp = try await TestHTTPServer.start { request in
            let form = request.form
            if form["grant_type"] == "refresh_token" {
                refreshes.withLock { $0.append(form["refresh_token"] ?? "") }
                return .json(#"{"error": "invalid_grant", "error_description": "Refresh token revoked"}"#, status: 400)
            }
            return .json(#"{"access_token": "at-1", "id_token": "\#(Support.jwt(["preferred_username": "alice"]))", "expires_in": 3600}"#)
        }
        defer { idp.stop() }
        let port = try Support.freePort()
        let settings = RedshiftSSOSettings(kind: .oidc, authorizationURL: idp.baseURL + "/authorize", tokenURL: idp.baseURL + "/token", clientID: "c",
                                           roleARN: "arn:aws:iam::123456789012:role/Web", listenPort: port)
        let person = Person(browser: Person.redirecting(code: "code-9"))
        let moved = Person(browser: Person.redirecting(code: "code-9"))
        try await ScriptedAWSEndpoint.with({ call in Support.assumed(call.action) }) { _ in
            let stale = RedshiftOAuthGrant(refreshToken: "rt-old", tokenURL: idp.baseURL + "/token", clientID: "c").keptText
            let signIn = Support.signIn(Support.target(user: "bob"), .singleSignOn(settings), person: person, secrets: ConnectionSecrets(oauthRefreshToken: stale))
            _ = try await signIn.credentials()

            var elsewhere = settings
            elsewhere.listenPort = try Support.freePort()
            let other = RedshiftOAuthGrant(refreshToken: "rt-elsewhere", tokenURL: "https://login.elsewhere.example.test/token", clientID: "c").keptText
            let movedSignIn = Support.signIn(Support.target(user: "carol"), .singleSignOn(elsewhere), person: moved,
                                             secrets: ConnectionSecrets(oauthRefreshToken: other))
            _ = try await movedSignIn.credentials()
        }
        #expect(person.kept.count == 1 && person.kept.first?.token == nil && person.opened.count == 1)
        #expect(refreshes.value == ["rt-old"] && moved.opened.count == 1 && moved.kept.isEmpty)

        var declining = settings
        declining.listenPort = try Support.freePort()
        let declined = Person(browser: Person.redirecting(error: "access_denied"))
        let signIn = Support.signIn(Support.target(), .singleSignOn(declining), person: declined)
        let error = try await #require(throws: RedshiftSignInError.self) { try await signIn.credentials() }
        #expect(error.reason == .refused && error.message.contains("didn’t sign you in"))
        #expect(error.detail == "The identity provider said: The user declined. (access_denied)")
    }
}

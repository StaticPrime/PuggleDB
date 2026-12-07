import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// rs-signin's sign-ins end to end against the local Redshift stand-in: PuggleDB's listener, a browser with no one at
/// it, the test identity providers, and the fake AWS endpoint's AWS STS, IAM Identity Center and Redshift, until the
/// password or token a front would take. Nothing is scripted but the person's choice of role and what they paste.
@Suite("Redshift stand-in AWS: sign-ins end to end", .serialized, .timeLimit(.minutes(1)))
struct RedshiftStandInAWSSignInTests {
    typealias Support = RedshiftStandInAWSTestSupport
    typealias Person = RedshiftSignInTestPerson
    typealias Providers = RedshiftStandInIdentityProviders

    /// SAML settings whose sign-in page is `path` on the test providers, with the listener on `port`.
    static func saml(_ standIn: RedshiftStandInAWS, path: String = "/saml/start", query: String = "", port: Int) -> RedshiftSSOSettings {
        RedshiftSSOSettings(kind: .saml, loginURL: standIn.endpoints.identityProviderURL + path + "?port=\(port)" + query, listenPort: port)
    }

    /// The database password `credential` holds.
    static func password(_ credential: RedshiftCredential) throws -> RedshiftPasswordCredential {
        guard case .password(let login) = credential else { throw RedshiftSignInError(.invalidReply, "Not a password.") }
        return login
    }

    // MARK: SAML

    @Test("SAML: the provider posts its response to PuggleDB's listener from its own page, AWS STS takes it for the role it offers, and GetClusterCredentials gives the response's user, made on first use, in its groups; the next session reuses it: catches a SAML sign-in only scripted replies ever finished")
    func saml() async throws {
        try await Support.withStandIn { standIn, host in
            let port = try RedshiftSignInTestSupport.freePort()
            let browser = RedshiftStandInTestBrowser()
            let person = Person(browser: browser.opening)
            let settings = Self.saml(standIn, port: port)
            let signIn = Support.signIn(Support.target(standIn), .singleSignOn(settings), person: person)
            let login = try Self.password(try await signIn.credentials())
            #expect(login.user == "IAMA:alice" && !login.password.isEmpty)
            #expect(try Self.password(try await signIn.credentials()) == login)
            #expect(person.opened == [URL(string: settings.loginURL)!] && person.offeredRoles.isEmpty)
            #expect(browser.lastPage?.status == 200 && browser.lastPage?.page.contains("Signed in as alice@puggledb.test") == true)
            let issued = try #require(await host.credentials.last)
            #expect(await host.credentials.count == 1 && issued.password == login.password && issued.sessionUser == "alice" && issued.createsUser)
            #expect(issued.groups == ["puggle_readers"] && issued.requestedBy == "arn:aws:sts::123456789012:assumed-role/puggledb-saml/alice@puggledb.test")
            let requests = await Support.requests(host)
            #expect(requests == ["sts AssumeRoleWithSAML 200", "redshift GetClusterCredentials 200"])
        }
    }

    @Test("SAML as bob (/as/bob/) gets bob, who isn't made on first use; a refused sign-in (/deny/) says so in the provider's words: catches the provider's status ignored")
    func samlPeople() async throws {
        try await Support.withStandIn { standIn, host in
            let port = try RedshiftSignInTestSupport.freePort()
            let browser = RedshiftStandInTestBrowser()
            let bob = Support.signIn(Support.target(standIn), .singleSignOn(Self.saml(standIn, path: "/as/bob/saml/start", port: port)),
                                     person: Person(browser: browser.opening))
            #expect(try Self.password(try await bob.credentials()).user == "IAM:bob")
            let bobs = await host.credentials.last
            #expect(bobs?.createsUser == false && bobs?.groups == [] && bobs?.sessionUser == "bob")
            let denied = Support.signIn(Support.target(standIn), .singleSignOn(Self.saml(standIn, path: "/deny/saml/start", port: port)),
                                        person: Person(browser: browser.opening))
            do {
                _ = try await denied.credentials()
                Issue.record("A refused SAML sign-in signed in.")
            } catch let error as RedshiftSignInError {
                #expect(error.reason == .refused && error.message == "The identity provider didn’t sign you in (Responder, AuthnFailed).")
                #expect(error.detail == "The identity provider said: The user declined to sign in.")
            }
        }
    }

    @Test("SAML offering two roles lets the person choose: the role Redshift takes on for COPY is refused the password in AWS's words, and the SAML role signs in: catches the role chooser never tried with a real refusal")
    func samlTwoRoles() async throws {
        try await Support.withStandIn { standIn, _ in
            let port = try RedshiftSignInTestSupport.freePort()
            let browser = RedshiftStandInTestBrowser()
            let settings = Self.saml(standIn, query: "&roles=puggledb-saml,puggledb-copy", port: port)
            let copy = Person(browser: browser.opening, choose: { $0.last })
            do {
                _ = try await Support.signIn(Support.target(standIn), .singleSignOn(settings), person: copy).credentials()
                Issue.record("The COPY role got a database password.")
            } catch let error as RedshiftSignInError {
                #expect(error.reason == .refused && error.message.hasPrefix("The IAM role puggledb-copy isn’t allowed to call redshift:GetClusterCredentials"))
                #expect(error.detail?.contains("(AccessDenied)") == true)
            }
            let provider = standIn.endpoints.samlProviderARN
            #expect(copy.offeredRoles == [[RedshiftSAMLRole(roleARN: RedshiftStandInAWSSecurityTests.samlRole, principalARN: provider),
                                           RedshiftSAMLRole(roleARN: RedshiftStandInAWSSecurityTests.copyRole, principalARN: provider)]])
            let saml = Person(browser: browser.opening, choose: { $0.first })
            #expect(try Self.password(try await Support.signIn(Support.target(standIn), .singleSignOn(settings), person: saml).credentials()).user == "IAMA:alice")
        }
    }

    @Test("SAML to a Serverless workgroup gets the role's own user through GetCredentials: catches the Serverless half of federation never run")
    func samlServerless() async throws {
        try await Support.withStandIn { standIn, host in
            let port = try RedshiftSignInTestSupport.freePort()
            let browser = RedshiftStandInTestBrowser()
            let signIn = Support.signIn(Support.target(standIn, workgroup: "puggledb-wg"), .singleSignOn(Self.saml(standIn, port: port)),
                                        person: Person(browser: browser.opening))
            #expect(try Self.password(try await signIn.credentials()).user == "IAMR:puggledb-saml")
            let issued = try #require(await host.credentials.last)
            #expect(issued.source == .serverlessCredentials && issued.target == "puggledb-wg" && issued.deployment == .serverless)
            #expect(await Support.requests(host).last == "redshift-serverless GetCredentials 200")
        }
    }

    // MARK: OpenID Connect

    @Test("OpenID Connect: discovery at the provider's issuer, a code with PKCE and a nonce brought back by redirect, AWS STS taking the ID token for the role, and the password for the person the token names: catches an OpenID Connect sign-in only scripted replies ever finished")
    func openIDConnect() async throws {
        try await Support.withStandIn { standIn, host in
            let port = try RedshiftSignInTestSupport.freePort()
            let browser = RedshiftStandInTestBrowser()
            let person = Person(browser: browser.opening)
            let settings = RedshiftSSOSettings(kind: .oidc, issuerURL: standIn.endpoints.oidcIssuer, clientID: standIn.endpoints.oidcClientID,
                                               roleARN: standIn.endpoints.oidcRoleARN, listenPort: port)
            let signIn = Support.signIn(Support.target(standIn), .singleSignOn(settings), person: person)
            let login = try Self.password(try await signIn.credentials())
            #expect(login.user == "IAM:alice@puggledb.test")
            #expect(browser.visited.count == 2 && browser.visited[1].absoluteString.hasPrefix("http://127.0.0.1:\(port)/redshift/?code="))
            #expect(person.keptRefreshTokens.compactMap { $0?.tokenURL } == [standIn.endpoints.identityProviderURL + "/oauth2/token"])
            #expect(await host.credentials.last?.requestedBy.hasSuffix("/alice@puggledb.test") == true)
            #expect(await Support.requests(host) == ["sts AssumeRoleWithWebIdentity 200", "redshift GetClusterCredentials 200"])
        }
    }

    // MARK: IAM Identity Center

    @Test("IAM Identity Center: PuggleDB registers, the browser signs in at the fake AWS endpoint's /authorize and comes back to the listener, the code becomes an access token Redshift's check takes, and once refused the refresh token gets another without the browser: catches the IAM Identity Center sign-in never run end to end")
    func identityCenter() async throws {
        try await Support.withStandIn { standIn, host in
            let port = try RedshiftSignInTestSupport.freePort()
            let browser = RedshiftStandInTestBrowser()
            let person = Person(browser: browser.opening)
            let settings = RedshiftSSOSettings(kind: .identityCenter, issuerURL: standIn.endpoints.identityCenterIssuerURL,
                                               region: standIn.endpoints.identityCenterRegion, listenPort: port)
            let signIn = Support.signIn(Support.target(standIn), .singleSignOn(settings), person: person)
            let first = try await signIn.credentials()
            #expect(Support.verdict(first, standIn: standIn) == .accepted(user: "awsidc:alice@puggledb.test", roles: ["awsidc:puggledb-analysts"]))
            #expect(person.opened.first?.absoluteString.hasPrefix(standIn.endpoints.awsURL + "/authorize?") == true)
            #expect(browser.visited.last?.absoluteString.hasPrefix("http://127.0.0.1:\(port)/?code=") == true)
            signIn.refused()
            let second = try await signIn.credentials()
            #expect(second != first && Support.verdict(second, standIn: standIn) == .accepted(user: "awsidc:alice@puggledb.test", roles: ["awsidc:puggledb-analysts"]))
            #expect(person.opened.count == 1)
            #expect(await Support.requests(host) == ["sso-oauth RegisterClient 200", "sso-oauth Authorize 302", "sso-oauth CreateToken 200", "sso-oauth CreateToken 200"])
        }
    }

    // MARK: Microsoft Entra ID

    @Test("Entra-like tenant: the tenant posts the code to the listener itself (form_post), the access token is for Redshift's API and Redshift's check takes it, and once refused the refresh token gets another without the browser; a refused sign-in says so: catches the native identity provider sign-in never run end to end")
    func entra() async throws {
        try await Support.withStandIn { standIn, _ in
            let port = try RedshiftSignInTestSupport.freePort()
            let browser = RedshiftStandInTestBrowser()
            let person = Person(browser: browser.opening)
            let endpoints = standIn.endpoints
            let settings = RedshiftTokenSettings(source: .browser, providerName: "puggle_entra", tenantID: endpoints.entraTenantID, clientID: endpoints.entraClientID,
                                                 scope: endpoints.entraScope, authority: endpoints.entraAuthority, listenPort: port)
            let signIn = Support.signIn(Support.target(standIn), .identityProviderToken(settings), person: person)
            let first = try await signIn.credentials()
            #expect(Support.verdict(first, standIn: standIn) == .accepted(user: "aad:alice@puggledb.test", roles: ["aad:puggledb-analysts"]))
            #expect(browser.lastPage?.page.contains("Signed in as alice@puggledb.test") == true && browser.visited.count == 1)
            signIn.refused()
            let second = try await signIn.credentials()
            #expect(second != first && Support.verdict(second, standIn: standIn) == .accepted(user: "aad:alice@puggledb.test", roles: ["aad:puggledb-analysts"]))
            #expect(person.opened.count == 1)
            standIn.identityProviders.refuseNextSignIn()
            let declined = Support.signIn(Support.target(standIn), .identityProviderToken(settings), person: Person(browser: browser.opening))
            do {
                _ = try await declined.credentials()
                Issue.record("A declined Entra-like sign-in signed in.")
            } catch let error as RedshiftSignInError {
                #expect(error.reason == .refused && error.message.hasPrefix("Microsoft Entra ID didn’t sign you in"))
            }
        }
    }

    // MARK: Pasted tokens

    @Test("Each kind of pasted token, minted by the test providers, is one Redshift's check takes as the person it names: catches a pasted kind the fronts would refuse")
    func pastedTokens() async throws {
        try await Support.withStandIn { standIn, _ in
            let providers = standIn.identityProviders
            let kinds: [(RedshiftPastedTokenKind, String, RedshiftStandInTokenVerdict)] = [
                (.identityProviderJWT, providers.entraAccessToken(for: .bob), .accepted(user: "aad:bob@puggledb.test", roles: [])),
                (.identityCenterAccessToken, providers.identityCenterAccessToken(), .accepted(user: "awsidc:alice@puggledb.test", roles: ["awsidc:puggledb-analysts"])),
                (.identityCenterJWT, providers.oidcIDToken(), .accepted(user: "awsidc:alice@puggledb.test", roles: ["awsidc:puggledb-analysts"])),
            ]
            for (kind, token, verdict) in kinds {
                let settings = RedshiftTokenSettings(source: .pasted, pastedKind: kind, providerName: kind == .identityProviderJWT ? "puggle_entra" : "")
                let signIn = Support.signIn(Support.target(standIn), .identityProviderToken(settings), person: Person(pastes: [token]))
                let credential = try await signIn.credentials()
                #expect(Support.verdict(credential, standIn: standIn) == verdict)
            }
            let expired = providers.entraAccessToken(lifetime: 1, at: Date().addingTimeInterval(-60))
            let settings = RedshiftTokenSettings(source: .pasted, pastedKind: .identityProviderJWT, providerName: "puggle_entra")
            let late = Support.signIn(Support.target(standIn), .identityProviderToken(settings), person: Person(pastes: [expired]))
            let lateCredential = try await late.credentials()
            #expect(Support.verdict(lateCredential, standIn: standIn) == .refused("The identity provider token has expired."))
        }
    }
}

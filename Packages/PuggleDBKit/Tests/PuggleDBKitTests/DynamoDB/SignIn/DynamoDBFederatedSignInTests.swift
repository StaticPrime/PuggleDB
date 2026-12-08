import Foundation
import Testing
@testable import PuggleDBKit

/// A DynamoDB connection signing in through an identity provider: SAML (the identity provider posts its SAML response
/// to PuggleDB's listener, and AWS STS AssumeRoleWithSAML gives the chosen role's keys) and OpenID Connect (an
/// authorization code with PKCE and a nonce, then AssumeRoleWithWebIdentity). The person plays the browser's part
/// without opening one; AWS requests go to a scripted endpoint on 127.0.0.1, and the identity provider is another.
@Suite("DynamoDB federated sign-in", .timeLimit(.minutes(1)))
struct DynamoDBFederatedSignInTests {
    typealias Support = DynamoDBSignInTestSupport
    typealias Sign = RedshiftSignInTestSupport

    /// A browser where the identity provider signs the person in and posts `response` to the listener on `port`, at
    /// `path`.
    static func postingSAML(_ response: String, port: Int, path: String = AWSSAMLFederationSettings.defaultListenPath) -> DynamoDBSignInTestPerson.Browser {
        { _ in try await Sign.visit(URL(string: "http://127.0.0.1:\(port)\(path)")!, form: [("SAMLResponse", response), ("RelayState", "")]) }
    }

    @Test("SAML: the person picks one of the roles offered, AWS STS gets the assertion unsigned, the response's SessionDuration caps the duration, and the choice holds for the run")
    func saml() async throws {
        let response = Sign.samlResponse(roles: [Sign.analyst, Sign.admin], attributes: [AWSSAMLResponse.sessionDurationAttribute: ["1800"]])
        try await Sign.withFreePort { port in
            let settings = AWSSAMLFederationSettings(loginURL: "https://idp.example.com/app/aws/sso/saml", listenPort: port, responseTimeoutSeconds: 20,
                                                     durationSeconds: 3600)
            let person = DynamoDBSignInTestPerson(browser: Self.postingSAML(response, port: port), choose: { $0.first { $0 == Sign.admin } })
            try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in Sign.assumed(call.action) }) { endpoint in
                let provider = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(.saml(settings)), person: person))
                #expect(try await provider.credentials().accessKeyID == Support.roleKeys.accessKeyID)
                let call = try #require(endpoint.calls.first)
                #expect(call.action == "AssumeRoleWithSAML" && !call.isSigned && call.form["RoleArn"] == Sign.admin.roleARN)
                #expect(call.form["PrincipalArn"] == Sign.admin.principalARN && call.form["SAMLAssertion"] == response && call.form["DurationSeconds"] == "1800")
                #expect(person.opened.map(\.absoluteString) == [settings.loginURL] && person.offeredRoles.count == 1)

                await provider.refused()
                _ = try await provider.credentials()
                #expect(person.offeredRoles.count == 1 && endpoint.calls.last?.form["RoleArn"] == Sign.admin.roleARN)
            }
        }
    }

    @Test("SAML: the role the connection names is taken by ARN or by name; one the response doesn't offer gets a sentence naming those it does")
    func samlPreferredRole() async throws {
        let response = Sign.samlResponse(roles: [Sign.analyst, Sign.admin])
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in Sign.assumed(call.action) }) { _ in
            let flow = Support.flow(Support.context(Support.profile()))
            let person = DynamoDBSignInTestPerson()
            let roles = try AWSSAMLResponse(posted: response).roles
            #expect(try await flow.chooseRole(from: roles, settings: AWSSAMLFederationSettings(preferredRole: "Admin"), interaction: person) == Sign.admin)
            #expect(try await flow.chooseRole(from: roles, settings: AWSSAMLFederationSettings(preferredRole: Sign.analyst.roleARN), interaction: person)
                == Sign.analyst)
            await #expect {
                try await flow.chooseRole(from: roles, settings: AWSSAMLFederationSettings(preferredRole: "Owner"), interaction: person)
            } throws: {
                ($0 as? AWSSignInError)?.message.hasPrefix("The identity provider doesn’t offer the IAM role Owner to you. It offers \(Sign.analyst.roleARN)") == true
            }
            #expect(person.offeredRoles.isEmpty)
        }
    }

    @Test("OpenID Connect: the code with PKCE and a nonce, the ID token to AWS STS tried once more when AWS STS can't reach the identity provider, and the refresh token kept")
    func openIDConnect() async throws {
        let nonce = LockedValue<String?>(nil)
        let tokenForms = LockedValue<[[String: String]]>([])
        let idp = try await TestHTTPServer.start { request in
            guard request.path == "/token" else { return .notFound }
            let form = request.form
            tokenForms.withLock { $0.append(form) }
            let token = Sign.jwt(["email": "alice@example.test", "sub": "u1", "nonce": nonce.value ?? ""])
            return .json(#"{"access_token": "at-1", "id_token": "\#(token)", "refresh_token": "rt-1", "expires_in": 3600, "token_type": "Bearer"}"#)
        }
        defer { idp.stop() }
        let unreachable = LockedValue(true)
        try await Sign.withFreePort { port in
            let settings = AWSWebIdentitySettings(authorizationURL: idp.baseURL + "/authorize", tokenURL: idp.baseURL + "/token", clientID: "puggledb",
                                                  roleARN: Support.analystARN, listenPort: port, responseTimeoutSeconds: 20)
            let person = DynamoDBSignInTestPerson(browser: RedshiftSignInTestPerson.redirecting(code: "code-1") { url in
                nonce.set(Sign.query(of: url)["nonce"])
            })
            try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in
                if unreachable.value {
                    unreachable.set(false)
                    return AWSReplies.xmlError("IDPCommunicationError", "Couldn't reach the identity provider.", status: 400)
                }
                return Sign.assumed(call.action)
            }) { endpoint in
                let provider = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(.webIdentity(settings)), person: person))
                #expect(try await provider.credentials().accessKeyID == Support.roleKeys.accessKeyID)
                #expect(endpoint.calls.count == 2 && endpoint.calls.allSatisfy { $0.action == "AssumeRoleWithWebIdentity" && !$0.isSigned })
                #expect(endpoint.calls.last?.form["RoleArn"] == Support.analystARN && endpoint.calls.last?.form["WebIdentityToken"]?.split(separator: ".").count == 3)
                #expect(endpoint.calls.last?.form["RoleSessionName"] == "alice@example.test")
            }
            let query = Sign.query(of: try #require(person.opened.first))
            #expect(query["redirect_uri"] == "http://localhost:\(port)/dynamodb/" && query["client_id"] == "puggledb" && query["code_challenge_method"] == "S256")
            #expect(query["scope"] == "openid offline_access" && query["nonce"]?.isEmpty == false)
            #expect(tokenForms.value.first?["code"] == "code-1" && tokenForms.value.first?["code_verifier"]?.isEmpty == false)
            #expect(person.kept.count == 1 && person.kept.first?.kind == .oauthRefreshToken)
        }
    }

    @Test("OpenID Connect: an ID token from another sign-in (its nonce isn't this one's) is refused")
    func openIDConnectNonce() async throws {
        let idp = try await TestHTTPServer.start { request in
            guard request.path == "/token" else { return .notFound }
            return .json(#"{"access_token": "at-1", "id_token": "\#(Sign.jwt(["sub": "u1", "nonce": "someone-else"]))", "token_type": "Bearer"}"#)
        }
        defer { idp.stop() }
        try await Sign.withFreePort { port in
            let settings = AWSWebIdentitySettings(authorizationURL: idp.baseURL + "/authorize", tokenURL: idp.baseURL + "/token", clientID: "puggledb",
                                                  roleARN: Support.analystARN, listenPort: port, responseTimeoutSeconds: 20)
            let person = DynamoDBSignInTestPerson(browser: RedshiftSignInTestPerson.redirecting(code: "code-1"))
            try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in Sign.assumed(call.action) }) { endpoint in
                let provider = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(.webIdentity(settings)), person: person))
                await #expect { try await provider.credentials() } throws: {
                    ($0 as? AWSSignInError)?.message.hasPrefix("The identity provider’s ID token belongs to another sign-in") == true
                }
                #expect(endpoint.calls.isEmpty)
            }
        }
    }
}

import Foundation
import Testing
@testable import PuggleDBKit

/// A DynamoDB connection signing in with IAM Identity Center: PuggleDB registers itself with the start URL, the person
/// signs in in the browser (played here without opening one), the refresh token is kept with its registration, and the
/// AWS access portal lists the accounts and roles and gives the chosen role's keys. Every AWS request goes to a scripted
/// endpoint on 127.0.0.1.
@Suite("DynamoDB IAM Identity Center sign-in", .timeLimit(.minutes(1)))
struct DynamoDBIdentityCenterSignInTests {
    typealias Support = DynamoDBSignInTestSupport

    static let startURL = "https://corp.awsapps.com/start"

    /// The portal's lists: Production (Admin, Reader) and Staging (Reader).
    static func portal(_ call: ScriptedAWSEndpoint.Call) -> TestHTTPServer.Response? {
        switch call.action {
        case "/assignment/accounts":
            return AWSReplies.json(#"{"accountList": [{"accountId": "111111111111", "accountName": "Production", "emailAddress": "aws@example.com"}, "#
                + #"{"accountId": "222222222222", "accountName": "Staging"}]}"#)
        case "/assignment/roles":
            return call.query["account_id"] == "111111111111"
                ? AWSReplies.json(#"{"roleList": [{"roleName": "Reader", "accountId": "111111111111"}, {"roleName": "Admin", "accountId": "111111111111"}]}"#)
                : AWSReplies.json(#"{"roleList": [{"roleName": "Reader", "accountId": "222222222222"}]}"#)
        case "/federation/credentials":
            return Support.portalKeys()
        default:
            return nil
        }
    }

    @Test("Signing in in the browser registers PuggleDB for sso:account:access, sends the code with PKCE's verifier, keeps the refresh token with its registration, and gets the role's keys")
    func browserSignIn() async throws {
        try await RedshiftSignInTestSupport.withFreePort { port in
            let settings = AWSIdentityCenterSettings(startURL: Self.startURL, region: "us-east-1", accountID: "123456789012", roleName: "Reader",
                                                     listenPort: port, responseTimeoutSeconds: 20)
            let person = DynamoDBSignInTestPerson(browser: RedshiftSignInTestPerson.redirecting(code: "code-1"))
            let profile = Support.profile(.identityCenter(settings))
            try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in
                switch call.action {
                case "/client/register": Support.registered
                case "/token": Support.identityCenterTokens()
                default: Self.portal(call) ?? AWSReplies.jsonError("UnknownOperationException", "", status: 400)
                }
            }) { endpoint in
                let provider = try await DynamoDBSignIn.credentialsProvider(in: Support.context(profile, person: person))
                #expect(try await provider.credentials().accessKeyID == Support.roleKeys.accessKeyID)
                #expect(await provider.accountID() == "123456789012")

                let register = String(decoding: try #require(endpoint.calls.first { $0.action == "/client/register" }).body, as: UTF8.self)
                #expect(register.contains(#""issuerUrl":"https:\/\/corp.awsapps.com\/start""#) || register.contains(#""issuerUrl":"https://corp.awsapps.com/start""#))
                #expect(register.contains("sso:account:access") && register.contains("refresh_token") && register.contains("127.0.0.1:\(port)"))
                #expect(register.contains(#""clientName":"PuggleDB""#))
                let token = String(decoding: try #require(endpoint.calls.first { $0.action == "/token" }).body, as: UTF8.self)
                #expect(token.contains("authorization_code") && token.contains("code-1") && token.contains("codeVerifier"))
                let keys = try #require(endpoint.calls.first { $0.action == "/federation/credentials" })
                #expect(keys.headers["x-amz-sso_bearer_token"] == "access-1" && keys.query["account_id"] == "123456789012" && keys.query["role_name"] == "Reader")
                #expect(!keys.isSigned)

                let opened = try #require(person.opened.first)
                let query = RedshiftSignInTestSupport.query(of: opened)
                #expect(query["redirect_uri"] == "http://127.0.0.1:\(port)" && query["scopes"] == "sso:account:access" && query["code_challenge_method"] == "S256")
                #expect(person.waits.first == .browser(opened) && person.waits.last == .some(nil))
                let kept = try #require(person.kept.first)
                #expect(kept.kind == .oauthRefreshToken)
                let grant = try #require(kept.token.flatMap(AWSIdentityCenterGrant.init(kept:)))
                #expect(grant.refreshToken == "refresh-2" && grant.registration.clientID == "client-1" && grant.registration.issuerURL == Self.startURL)

                // A window opened later in this run shares the keys.
                let later = try await DynamoDBSignIn.credentialsProvider(in: Support.context(profile, person: person))
                _ = try await later.credentials()
                #expect(endpoint.calls.count == 3 && person.opened.count == 1)
            }
        }
    }

    @Test("The person chooses from every account's roles when the connection names none; the choice holds for the run, and a role the connection names is taken without asking")
    func choosesAccountRole() async throws {
        let person = DynamoDBSignInTestPerson(chooseAssignment: { $0.first { $0.accountID == "222222222222" } })
        let secrets = Support.secrets(refreshToken: Support.keptIdentityCenterGrant())
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in
            call.action == "/token" ? Support.identityCenterTokens() : Self.portal(call) ?? AWSReplies.jsonError("UnknownOperationException", "", status: 400)
        }) { endpoint in
            let any = Support.profile(.identityCenter(AWSIdentityCenterSettings(startURL: Self.startURL, region: "us-east-1")))
            let provider = try await DynamoDBSignIn.credentialsProvider(in: Support.context(any, secrets: secrets, person: person))
            _ = try await provider.credentials()
            #expect(person.offeredAssignments.first?.map(\.id) == ["111111111111/Admin", "111111111111/Reader", "222222222222/Reader"])
            #expect(person.offeredAssignments.first?.first?.accountTitle == "Production (111111111111)")
            #expect(endpoint.calls.last?.query["account_id"] == "222222222222" && endpoint.calls.last?.query["role_name"] == "Reader")
            #expect(await provider.accountID() == "222222222222")

            await provider.refused()
            _ = try await provider.credentials()
            #expect(person.offeredAssignments.count == 1 && endpoint.calls.filter { $0.action == "/token" }.count == 1)

            let admin = Support.profile(.identityCenter(AWSIdentityCenterSettings(startURL: Self.startURL, region: "us-east-1", roleName: "Admin")))
            let named = try await DynamoDBSignIn.credentialsProvider(in: Support.context(admin, secrets: secrets, person: person))
            _ = try await named.credentials()
            #expect(person.offeredAssignments.count == 1 && endpoint.calls.last?.query["account_id"] == "111111111111")

            let nope = Support.profile(.identityCenter(AWSIdentityCenterSettings(startURL: Self.startURL, region: "us-east-1", roleName: "Nope")))
            let refused = try await DynamoDBSignIn.credentialsProvider(in: Support.context(nope, secrets: secrets, person: person))
            await #expect { try await refused.credentials() } throws: {
                ($0 as? AWSSignInError)?.message.hasPrefix("IAM Identity Center doesn’t give you the role “Nope” in any account.") == true
            }
        }
    }

    @Test("An access token the portal no longer takes is forgotten and a new one fetched with the refresh token: catches the stale token sent again")
    func portalRefusesToken() async throws {
        let refusesFirst = LockedValue(false)
        let tokens = LockedValue(0)
        let settings = AWSIdentityCenterSettings(startURL: Self.startURL, region: "us-east-1", accountID: "123456789012", roleName: "Reader")
        let person = DynamoDBSignInTestPerson()
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in
            switch call.action {
            case "/token":
                let count = tokens.withLock { count -> Int in
                    count += 1
                    return count
                }
                return Support.identityCenterTokens(access: "access-\(count)", refresh: "refresh-\(count + 1)")
            case "/federation/credentials" where refusesFirst.value && call.headers["x-amz-sso_bearer_token"] == "access-1":
                return AWSReplies.jsonError("UnauthorizedException", "Session token not found or invalid", status: 401)
            default:
                return Self.portal(call) ?? AWSReplies.jsonError("UnknownOperationException", "", status: 400)
            }
        }) { endpoint in
            let context = Support.context(Support.profile(.identityCenter(settings)), secrets: Support.secrets(refreshToken: Support.keptIdentityCenterGrant()),
                                          person: person)
            let provider = try await DynamoDBSignIn.credentialsProvider(in: context)
            _ = try await provider.credentials()
            refusesFirst.set(true)
            await provider.refused()
            _ = try await provider.credentials()
            let refreshes = endpoint.calls.filter { $0.action == "/token" }.map { String(decoding: $0.body, as: UTF8.self) }
            #expect(refreshes.count == 2 && refreshes[0].contains("refresh-1") && refreshes[1].contains("refresh-2"))
            #expect(endpoint.calls.last?.headers["x-amz-sso_bearer_token"] == "access-2")
            #expect(person.kept.compactMap { $0.token.flatMap(AWSIdentityCenterGrant.init(kept:))?.refreshToken } == ["refresh-2", "refresh-3"])
            #expect(person.opened.isEmpty)
        }
    }

    @Test("A refresh token IAM Identity Center refuses is forgotten, here and in the keychain, and the person signs in again; with nobody to ask, a sentence says so")
    func refusedRefreshToken() async throws {
        try await RedshiftSignInTestSupport.withFreePort { port in
            let settings = AWSIdentityCenterSettings(startURL: Self.startURL, region: "us-east-1", accountID: "123456789012", roleName: "Reader",
                                                     listenPort: port, responseTimeoutSeconds: 20)
            try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in
                switch call.action {
                case "/token": RedshiftSignInTestSupport.identityCenterError("InvalidGrantException", "invalid_grant", "Refresh token has expired")
                case "/client/register": Support.registered
                default: Self.portal(call) ?? AWSReplies.jsonError("UnknownOperationException", "", status: 400)
                }
            }) { _ in
                let secrets = Support.secrets(refreshToken: Support.keptIdentityCenterGrant())
                let person = DynamoDBSignInTestPerson(browser: { _ in throw CancellationError() })
                let provider = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(.identityCenter(settings)), secrets: secrets,
                                                                                                person: person))
                await #expect(throws: (any Error).self) { try await provider.credentials() }
                #expect(person.kept.count == 1 && person.kept.first?.token == nil && person.kept.first?.kind == .oauthRefreshToken)
                #expect(person.opened.count == 1)
                #expect((provider as? DynamoDBCredentialsProvider)?.flow.memory.refreshToken == nil)

                let nobody = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(.identityCenter(settings)), secrets: secrets))
                await #expect { try await nobody.credentials() } throws: {
                    ($0 as? AWSSignInError)?.reason == .needsPerson && ($0 as? AWSSignInError)?.message.contains("needs someone at the Mac") == true
                }
            }
        }
    }
}

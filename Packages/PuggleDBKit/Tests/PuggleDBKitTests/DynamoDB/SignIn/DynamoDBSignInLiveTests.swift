@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// DynamoDB connections signing in as the app signs them in, against the local DynamoDB stand-in of a live run:
/// AWS STS's roles (an external ID, an MFA device, another account's role, chaining's hour), IAM Identity Center in the
/// browser and through an AWS profile's cached sign-in, OpenID Connect and SAML through the test identity providers,
/// and keys the stand-in expires fetched again without the request failing. The person is played by
/// `DynamoDBSignInTestPerson`, whose browser visits the addresses the sign-in opens; the identity providers and the
/// stand-in's IAM Identity Center send it back to PuggleDB's listener at once. Every AWS name goes to the stand-in
/// (`AWSServiceEndpoints.override`), shared with the other live suites.
@Suite("Live: DynamoDB sign-in", .enabled(if: DynamoDBLive.hasSignIn), .serialized, .timeLimit(.minutes(3)))
struct DynamoDBSignInLiveTests {
    typealias Person = DynamoDBSignInTestPerson

    /// Runs `body` with AWS's names sent to the stand-in's front.
    static func withStandIn<T>(fileID: String = #fileID, line: Int = #line, _ body: () async throws -> T) async throws -> T {
        try await AWSTestHooks.withShared(aws: DynamoDBLive.awsURL.flatMap(URL.init(string:)), hosts: [:], fileID: fileID, line: line, body)
    }

    /// A connection in the run's region signing with `keys` (the account's test access key unless given), taking on
    /// `role` when given.
    static func profile(_ keys: AWSKeySource? = nil, role: AWSAssumeRoleSettings? = nil) throws -> DynamoDBProfile {
        let base = try #require(DynamoDBLive.credentials)
        var profile = DynamoDBProfile(name: "Live sign-in", deployment: .aws, region: DynamoDBLive.region)
        profile.aws = AWSConnectionSettings(keys: keys ?? .accessKey(accessKeyID: base.accessKeyID), assumeRole: role)
        return profile
    }

    /// The test access key's secret, and a kept refresh token when given.
    static func secrets(refreshToken: String? = nil) -> ConnectionSecrets {
        var secrets = ConnectionSecrets(awsSecretAccessKey: DynamoDBLive.credentials?.secretAccessKey)
        secrets.oauthRefreshToken = refreshToken
        return secrets
    }

    /// The tables the connection lists, through a session as a window opens it.
    static func tables(_ profile: DynamoDBProfile, secrets: ConnectionSecrets = secrets(), person: Person? = nil,
                       files: (any AWSProfileFiles)? = nil) async throws -> (tables: [String], keys: AWSCredentials) {
        let connector = DynamoDBConnector(awsProfileFiles: files)
        let session = try await connector.connect(profile: profile, secrets: secrets, interaction: person)
        do {
            let keys = try await session.client.credentials.credentials()
            let listed = try await session.client.send(DynamoDBListTablesRequest())
            await session.close()
            return (listed.tableNames, keys)
        } catch {
            await session.close()
            throw error
        }
    }

    /// A person whose browser visits what the sign-in opens, as a browser would (following redirects).
    static func person(codes: [String] = [], chooseAssignment: @escaping @Sendable ([AWSIdentityCenterAssignment]) -> AWSIdentityCenterAssignment? = { $0.first },
                       choose: @escaping @Sendable ([AWSSAMLRole]) -> AWSSAMLRole? = { $0.first }) -> Person {
        Person(codes: codes, browser: { url in _ = try await RedshiftSignInTestSupport.visit(url) }, choose: choose, chooseAssignment: chooseAssignment)
    }

    /// IAM Identity Center's settings for the stand-in's instance: its issuer is the start URL.
    static func identityCenter() throws -> AWSIdentityCenterSettings {
        var center = AWSIdentityCenterSettings(startURL: try #require(DynamoDBLive.identityCenterIssuer), region: try #require(DynamoDBLive.identityCenterRegion))
        center.listenPort = try RedshiftSignInTestSupport.freePort()
        return center
    }

    /// AWS STS requests: their events, which name the service (AWS STS's actions travel in the form, not a target).
    static func stsRequests(in events: [DynamoDBStandInEvent] = DynamoDBLive.events()) -> Int {
        events.filter { $0.name == "awsRequest" && $0.text("service") == "sts" }.count
    }

    @Test("A role taken on with the access key lists the account's tables with the role's session; one that asks for an external ID refuses the connection without it, in AWS STS's words, and takes it with it: catches the role layer signing with the wrong keys or dropping the external ID")
    func roles() async throws {
        try await Self.withStandIn {
            let base = try #require(DynamoDBLive.credentials)
            let table = try await DynamoDBLive.makeTable("signin-role")
            let role = try #require(DynamoDBLive.roleARN)
            let read = try await Self.tables(try Self.profile(role: AWSAssumeRoleSettings(roleARN: role, durationSeconds: 7200)))
            #expect(read.tables.contains(table))
            #expect(read.keys.accessKeyID != base.accessKeyID && read.keys.sessionToken != nil)

            let external = try #require(DynamoDBLive.externalRoleARN)
            await #expect {
                try await Self.tables(try Self.profile(role: AWSAssumeRoleSettings(roleARN: external)))
            } throws: { error in
                guard let refused = error as? AWSServiceError else { return false }
                return refused.isAccessDenied && refused.message.contains("sts:AssumeRole")
            }
            let id = try #require(DynamoDBLive.externalID)
            #expect(try await Self.tables(try Self.profile(role: AWSAssumeRoleSettings(roleARN: external, externalID: id))).tables.contains(table))
            _ = try await DynamoDBStandInTestSupport.send(try #require(DynamoDBLive.awsURL), "DeleteTable", ["TableName": .string(table)], credentials: base)
        }
    }

    @Test("A role that asks for MFA asks the person for the device's code, asks again saying why when AWS STS refuses one, and takes the next: catches the code going unsent, or a refused code ending the sign-in")
    func mfa() async throws {
        try await Self.withStandIn {
            let role = try #require(DynamoDBLive.mfaRoleARN)
            let serial = try #require(DynamoDBLive.mfaSerial)
            let secret = try #require(DynamoDBLive.mfaSecret)
            let now = DynamoDBStandInMFA.counter(at: Date())
            // Each code is taken once: the step before, then the one after, in case another suite took one.
            let person = Self.person(codes: ["000000", DynamoDBStandInMFA.code(counter: now - 1, secret: secret), DynamoDBStandInMFA.code(counter: now + 1, secret: secret)])
            let read = try await Self.tables(try Self.profile(role: AWSAssumeRoleSettings(roleARN: role, mfaSerial: serial)), person: person)
            #expect(read.keys.sessionToken != nil)
            let asked = person.mfaRequests
            #expect(asked.count >= 2 && asked.allSatisfy { $0.serial == serial && $0.roleARN == role })
            #expect(asked.first?.problem == nil && asked[1].problem?.contains("didn’t take the code 000000") == true)
        }
    }

    @Test("Another account's role, taken on with the first account's key, lists that account's tables and not the first's: catches cross-account roles signing in to the wrong account")
    func crossAccount() async throws {
        try await Self.withStandIn {
            let extra = try #require(DynamoDBLive.extraCredentials)
            let theirs = try await DynamoDBLive.makeTable("signin-cross", credentials: extra)
            let ours = try await DynamoDBLive.makeTable("signin-ours")
            let role = try #require(DynamoDBLive.crossAccountRoleARN)
            let read = try await Self.tables(try Self.profile(role: AWSAssumeRoleSettings(roleARN: role)))
            #expect(read.tables.contains(theirs) && !read.tables.contains(ours))
            let url = try #require(DynamoDBLive.awsURL)
            _ = try await DynamoDBStandInTestSupport.send(url, "DeleteTable", ["TableName": .string(theirs)], credentials: extra)
            _ = try await DynamoDBStandInTestSupport.send(url, "DeleteTable", ["TableName": .string(ours)], credentials: try #require(DynamoDBLive.credentials))
        }
    }

    @Test("IAM Identity Center in the browser registers PuggleDB, comes back to its listener, offers both accounts' roles and lists the chosen account's tables; its refresh token is kept, and signs in again without the browser; a role taken on with its keys asks for an hour at most: catches the browser sign-in, the kept token or chaining's limit failing")
    func identityCenter() async throws {
        try await Self.withStandIn {
            let account = try #require(DynamoDBLive.account)
            let roleName = try #require(DynamoDBLive.identityCenterRole)
            let center = try Self.identityCenter()
            let person = Self.person(chooseAssignment: { offered in offered.first { $0.accountID == account && $0.roleName == roleName } })
            let profile = try Self.profile(.identityCenter(center))
            let read = try await Self.tables(profile, person: person)
            #expect(read.keys.sessionToken != nil && person.opened.count == 1)
            #expect(Set(person.offeredAssignments.first?.map(\.accountID) ?? []) == Set([DynamoDBLive.account, DynamoDBLive.extraAccount].compactMap { $0 }))
            let grant = try #require(person.kept.last?.token, "\(person.kept)")
            #expect(AWSIdentityCenterGrant(kept: grant) != nil)

            // In a new run, the kept refresh token signs in without the browser.
            DynamoDBSignInMemory.forget(profile.id)
            let again = Self.person(chooseAssignment: { offered in offered.first { $0.accountID == account && $0.roleName == roleName } })
            _ = try await Self.tables(profile, secrets: Self.secrets(refreshToken: grant), person: again)
            #expect(again.opened.isEmpty)

            // A role taken on with IAM Identity Center's keys: the stand-in refuses a chained session over an hour.
            let role = try #require(DynamoDBLive.roleARN)
            DynamoDBSignInMemory.forget(profile.id)
            var chained = profile
            chained.aws.assumeRole = AWSAssumeRoleSettings(roleARN: role, durationSeconds: 7200)
            let third = Self.person(chooseAssignment: { offered in offered.first { $0.accountID == account && $0.roleName == roleName } })
            #expect(try await Self.tables(chained, secrets: Self.secrets(refreshToken: grant), person: third).keys.sessionToken != nil)
            DynamoDBSignInMemory.forget(profile.id)
        }
    }

    @Test("An AWS profile signing in through IAM Identity Center uses the sign-in cached in the AWS folder while it lasts, and once it has expired offers PuggleDB's own sign-in for the profile's start URL, leaving the cache as it was: catches PuggleDB refreshing or writing another tool's cache")
    func profileCache() async throws {
        try await Self.withStandIn {
            let account = try #require(DynamoDBLive.account)
            let roleName = try #require(DynamoDBLive.identityCenterRole)
            let idp = try #require(DynamoDBLive.identityProviderURL)
            let token = try await DynamoDBStandInTestSupport.transfer(URLRequest(url: try #require(URL(string: idp + "/standin/token?kind=idc&user=alice")))).text
            let startURL = try #require(DynamoDBLive.identityCenterIssuer)
            let centerRegion = try #require(DynamoDBLive.identityCenterRegion)
            let config = """
                [profile live]
                sso_session = live
                sso_account_id = \(account)
                sso_role_name = \(roleName)
                region = \(DynamoDBLive.region)
                [sso-session live]
                sso_start_url = \(startURL)
                sso_region = \(centerRegion)
                sso_registration_scopes = sso:account:access
                """
            let cacheName = AWSProfileResolver.ssoCacheFileName(for: "live")
            func cache(expiresAt: Date) -> String {
                #"{"startUrl": "\#(startURL)", "region": "\#(centerRegion)", "accessToken": "\#(token)", "#
                    + #""expiresAt": "\#(expiresAt.formatted(Date.ISO8601FormatStyle()))"}"#
            }
            let fresh = cache(expiresAt: Date().addingTimeInterval(3600))
            let profile = try Self.profile(.profile(name: "live"))
            try await DynamoDBAWSProfileSignInTests.withFolder(config: config, ssoCache: [cacheName: fresh]) { folder, url in
                let person = Self.person()
                let read = try await Self.tables(profile, person: person, files: folder)
                #expect(read.keys.sessionToken != nil && person.opened.isEmpty)
                let left = try String(contentsOf: url.appending(path: "sso/cache/" + cacheName), encoding: .utf8)
                #expect(left == fresh)
            }
            // A new run: the role's keys from the cached sign-in are gone with it.
            DynamoDBSignIn.forgetSignIns(of: profile.id)
            let expired = cache(expiresAt: Date().addingTimeInterval(-60))
            try await DynamoDBAWSProfileSignInTests.withFolder(config: config, ssoCache: [cacheName: expired]) { folder, url in
                let person = Person(browser: { _ in throw CancellationError() })
                await #expect(throws: (any Error).self) {
                    try await Self.tables(profile, person: person, files: folder)
                }
                #expect(person.opened.count == 1 && person.opened.first?.path.hasSuffix("/authorize") == true)
                let left = try String(contentsOf: url.appending(path: "sso/cache/" + cacheName), encoding: .utf8)
                #expect(left == expired)
            }
        }
    }

    @Test("OpenID Connect through the test identity provider and SAML through its AWS app each give the federated role's keys, which list the tables: catches the browser's code or SAML response not reaching AWS STS")
    func federation() async throws {
        try await Self.withStandIn {
            var oidc = AWSWebIdentitySettings(issuerURL: try #require(DynamoDBLive.oidcIssuer), clientID: try #require(DynamoDBLive.oidcClientID), scope: "openid",
                                              roleARN: try #require(DynamoDBLive.oidcRoleARN))
            oidc.listenPort = try RedshiftSignInTestSupport.freePort()
            let oidcPerson = Self.person()
            #expect(try await Self.tables(try Self.profile(.webIdentity(oidc)), person: oidcPerson).keys.sessionToken != nil)
            #expect(oidcPerson.opened.count == 1)

            let samlRole = try #require(DynamoDBLive.samlRoleARN)
            let port = try RedshiftSignInTestSupport.freePort()
            let loginURL = try #require(DynamoDBLive.samlLoginURL)
            var login = try #require(URLComponents(string: loginURL))
            login.queryItems = [URLQueryItem(name: "port", value: String(port)), URLQueryItem(name: "roles", value: samlRole)]
            var saml = AWSSAMLFederationSettings(loginURL: try #require(login.url?.absoluteString))
            saml.listenPort = port
            saml.listenPath = "/redshift/"
            let samlPerson = Self.person(choose: { roles in roles.first { $0.roleARN == samlRole } })
            #expect(try await Self.tables(try Self.profile(.saml(saml)), person: samlPerson).keys.sessionToken != nil)
        }
    }

    @Test("Keys the stand-in expires are fetched again when AWS refuses them, and the request goes through: catches an expired role session failing the request instead of signing in again")
    func expiry() async throws {
        try await Self.withStandIn {
            let role = try #require(DynamoDBLive.roleARN)
            let connector = DynamoDBConnector()
            let session = try await connector.connect(profile: try Self.profile(role: AWSAssumeRoleSettings(roleARN: role)), secrets: Self.secrets())
            _ = try await session.client.send(DynamoDBListTablesRequest())
            let before = Self.stsRequests()
            // Only this session's keys: other suites' sessions run alongside and must not be expired.
            let keys = try await session.client.credentials.credentials()
            let expired = try await DynamoDBLive.control("POST expire", accessKeys: [keys.accessKeyID])
            #expect(expired.status == 200, "\(expired.text)")
            _ = try await session.client.send(DynamoDBListTablesRequest())
            let after = await DynamoDBLive.events(until: { Self.stsRequests(in: $0) > before })
            #expect(Self.stsRequests(in: after) == before + 1)
            await session.close()
        }
    }
}

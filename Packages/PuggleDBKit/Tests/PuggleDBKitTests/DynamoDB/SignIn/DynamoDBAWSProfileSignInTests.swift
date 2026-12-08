import Foundation
import Testing
@testable import PuggleDBKit

/// Named AWS profiles on a DynamoDB connection, with what DynamoDB adds to the way Amazon Redshift reads them: an MFA
/// code asked of the person for `mfa_serial`, roles chained through profiles held to an hour, `login_session`
/// profiles' unexpired keys, an `sso_session` that must agree with its profile, and PuggleDB's own IAM Identity Center
/// sign-in when the AWS folder's has expired, which never refreshes or writes the AWS folder's. The folders are
/// temporary, and every request goes to a scripted AWS endpoint on 127.0.0.1.
@Suite("DynamoDB AWS profiles", .timeLimit(.minutes(1)))
struct DynamoDBAWSProfileSignInTests {
    typealias Support = DynamoDBSignInTestSupport

    /// A temporary AWS folder holding `config`, `credentials`, `sso/cache` and `login/cache` files, removed when `body`
    /// ends.
    @discardableResult
    static func withFolder<T: Sendable>(config: String, ssoCache: [String: String] = [:], loginCache: [String: String] = [:],
                                        _ body: (AWSProfileFolder, URL) async throws -> T) async throws -> T {
        let url = FileManager.default.temporaryDirectory.appending(path: "PuggleDBTests-aws-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(config.utf8).write(to: url.appending(path: "config"))
        try Data(RedshiftAWSProfileTests.baseKeys.utf8).write(to: url.appending(path: "credentials"))
        for (folder, files) in [("sso/cache", ssoCache), ("login/cache", loginCache)] where !files.isEmpty {
            let cache = url.appending(path: folder, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            for (name, text) in files { try Data(text.utf8).write(to: cache.appending(path: name)) }
        }
        return try await body(AWSProfileFolder(url: url), url)
    }

    @Test("A profile's role with mfa_serial asks the person for the code and sends it with the device")
    func profileMFA() async throws {
        let config = "[profile analyst]\nrole_arn = \(Support.analystARN)\nsource_profile = base\nmfa_serial = \(Support.mfaSerial)\n"
        let person = DynamoDBSignInTestPerson(codes: ["123456"])
        try await Self.withFolder(config: config) { folder, _ in
            try await ScriptedAWSEndpoint.with(credentials: Support.taken, { _ in Support.assumedRole() }) { endpoint in
                let context = Support.context(Support.profile(.profile(name: "analyst")), person: person, files: folder)
                let provider = try await Support.provider(context)
                #expect(try await provider.credentials().accessKeyID == Support.roleKeys.accessKeyID)
                let call = try #require(endpoint.calls.first)
                #expect(call.form["SerialNumber"] == Support.mfaSerial && call.form["TokenCode"] == "123456" && call.accessKeyID == Support.keys.accessKeyID)
                #expect(person.mfaRequests.map(\.roleARN) == [Support.analystARN])
                #expect(await provider.accountID() == "123456789012")
            }
        }
    }

    @Test("A role taken on with another profile's role keys asks for at most an hour; the first role asks for what its profile says")
    func chainedProfiles() async throws {
        let config = """
            [profile first]
            role_arn = arn:aws:iam::123456789012:role/First
            source_profile = base
            duration_seconds = 7200
            [profile second]
            role_arn = \(Support.analystARN)
            source_profile = first
            duration_seconds = 7200
            """
        try await Self.withFolder(config: config) { folder, _ in
            try await ScriptedAWSEndpoint.with(credentials: Support.taken, { _ in Support.assumedRole() }) { endpoint in
                _ = try await Support.provider(Support.context(Support.profile(.profile(name: "second")), files: folder)).credentials()
                #expect(endpoint.calls.map { $0.form["DurationSeconds"] } == ["7200", "3600"])
                #expect(endpoint.calls.map(\.accessKeyID) == [Support.keys.accessKeyID, Support.roleKeys.accessKeyID])
            }
        }
    }

    @Test("A login_session profile's keys are read from login/cache while they last; expired ones get a sentence, since PuggleDB can't renew them")
    func loginSession() async throws {
        let session = "arn:aws:iam::123456789012:user/alice"
        let name = AWSProfileResolver.loginCacheFileName(for: session)
        func kept(_ expiresAt: String) -> String {
            #"{"accessToken": {"accessKeyId": "ASIALOGINSESSION0001", "secretAccessKey": "login-secret", "sessionToken": "login-token", "#
                + #""accountId": "123456789012", "expiresAt": "\#(expiresAt)"}}"#
        }
        let config = "[profile console]\nlogin_session = \(session)\nregion = us-east-1\n"
        try await Self.withFolder(config: config, loginCache: [name: kept(RedshiftAWSProfileTests.inAnHour)]) { folder, _ in
            let provider = try await Support.provider(Support.context(Support.profile(.profile(name: "console")), files: folder))
            let keys = try await provider.current()
            #expect(keys.credentials.accessKeyID == "ASIALOGINSESSION0001" && keys.credentials.sessionToken == "login-token" && keys.account == "123456789012")
        }
        try await Self.withFolder(config: config, loginCache: [name: kept("2020-01-01T00:00:00Z")]) { folder, _ in
            let provider = try await Support.provider(Support.context(Support.profile(.profile(name: "console")), files: folder))
            await #expect { try await provider.current() } throws: {
                ($0 as? DatabaseError)?.localizedDescription.contains("(login_session) has expired, and PuggleDB can’t renew it.") == true
            }
        }
    }

    @Test("A profile whose start URL or region differs from its sso_session's gets a sentence: catches the profile's own start URL used")
    func ssoSessionAgreement() async throws {
        let config = """
            [profile sso]
            sso_session = corp
            sso_start_url = https://other.awsapps.com/start
            sso_account_id = 123456789012
            sso_role_name = Reader
            [sso-session corp]
            sso_start_url = https://corp.awsapps.com/start
            sso_region = us-east-1
            """
        try await Self.withFolder(config: config) { folder, _ in
            await #expect {
                try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(.profile(name: "sso")), files: folder))
            } throws: {
                ($0 as? DatabaseError)?.localizedDescription.contains("names a different sso_start_url than its [sso-session corp] section") == true
            }
        }
    }

    @Test("A profile whose IAM Identity Center sign-in in the AWS folder has expired signs in with PuggleDB's own, its refresh token kept in the connection's keychain item; the AWS folder's isn't refreshed or written")
    func expiredFolderSignIn() async throws {
        let config = """
            [profile sso]
            sso_session = corp
            sso_account_id = 123456789012
            sso_role_name = Reader
            [sso-session corp]
            sso_start_url = https://corp.awsapps.com/start
            sso_region = us-east-1
            sso_registration_scopes = sso:account:access
            """
        let cacheName = AWSProfileResolver.ssoCacheFileName(for: "corp")
        let expired = #"{"startUrl": "https://corp.awsapps.com/start", "region": "us-east-1", "accessToken": "folder-token", "#
            + #""expiresAt": "2020-01-01T00:00:00Z", "refreshToken": "folder-refresh", "clientId": "c", "clientSecret": "s"}"#
        let person = DynamoDBSignInTestPerson()
        try await Self.withFolder(config: config, ssoCache: [cacheName: expired]) { folder, url in
            try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in
                switch call.action {
                case "/token": Support.identityCenterTokens(access: "own-access")
                case "/federation/credentials": Support.portalKeys()
                default: AWSReplies.jsonError("UnknownOperationException", "", status: 400)
                }
            }) { endpoint in
                let secrets = Support.secrets(refreshToken: Support.keptIdentityCenterGrant())
                let provider = try await Support.provider(Support.context(Support.profile(.profile(name: "sso")), secrets: secrets, person: person,
                                                                          files: folder))
                #expect(try await provider.credentials().accessKeyID == Support.roleKeys.accessKeyID)
                let token = String(decoding: try #require(endpoint.calls.first { $0.action == "/token" }).body, as: UTF8.self)
                #expect(token.contains("refresh-1") && !token.contains("folder-refresh"))
                #expect(endpoint.calls.last?.headers["x-amz-sso_bearer_token"] == "own-access")
                #expect(person.kept.compactMap { $0.token.flatMap(AWSIdentityCenterGrant.init(kept:))?.refreshToken } == ["refresh-2"])
            }
            let file = try String(contentsOf: url.appending(path: "sso/cache/" + cacheName), encoding: .utf8)
            #expect(file == expired)
        }
        // With nobody to ask and no refresh token, the sentence says why and where to sign in.
        try await Self.withFolder(config: config, ssoCache: [cacheName: expired]) { folder, _ in
            let provider = try await Support.provider(Support.context(Support.profile(.profile(name: "sso")), files: folder))
            await #expect { try await provider.credentials() } throws: { error in
                guard let error = error as? AWSSignInError else { return false }
                return error.reason == .needsPerson && error.message.contains("has expired") && error.message.contains("Connect from “Orders”’s window")
            }
        }
    }
}

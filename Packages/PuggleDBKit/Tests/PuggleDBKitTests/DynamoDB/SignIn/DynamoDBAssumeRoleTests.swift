import Foundation
import Testing
@testable import PuggleDBKit

/// The IAM role a DynamoDB connection takes on with its source's keys (AWS STS AssumeRole): the external ID, session
/// name and duration as the settings give them, an MFA code asked of the person when the role needs one, and the hour a
/// role taken on with another role's keys is held to. Every request goes to a scripted AWS endpoint on 127.0.0.1.
@Suite("DynamoDB assume role", .timeLimit(.minutes(1)))
struct DynamoDBAssumeRoleTests {
    typealias Support = DynamoDBSignInTestSupport

    @Test("The role is taken on with the access key, with its external ID, session name and duration, and its keys are kept")
    func takesOnRole() async throws {
        let role = AWSAssumeRoleSettings(roleARN: Support.analystARN, externalID: "ext-42", roleSessionName: "pug", durationSeconds: 1800)
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in Support.assumedRole(session: call.form["RoleSessionName"] ?? "") }) { endpoint in
            let provider = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(role: role)))
            #expect(await provider.accountID() == nil)
            #expect(try await provider.credentials().accessKeyID == Support.roleKeys.accessKeyID)
            let call = try #require(endpoint.calls.first)
            #expect(call.service == "sts" && call.region == "us-east-1" && call.action == "AssumeRole" && call.signatureMatches)
            #expect(call.accessKeyID == Support.keys.accessKeyID)
            #expect(call.form["RoleArn"] == Support.analystARN && call.form["ExternalId"] == "ext-42" && call.form["RoleSessionName"] == "pug")
            #expect(call.form["DurationSeconds"] == "1800" && call.form["SerialNumber"] == nil && call.form["TokenCode"] == nil)
            #expect(await provider.accountID() == "123456789012")
            _ = try await provider.credentials()
            #expect(endpoint.calls.count == 1)
        }
    }

    @Test("A role session gets a name of its own when the settings give none")
    func sessionName() async throws {
        let role = AWSAssumeRoleSettings(roleARN: Support.analystARN)
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { _ in Support.assumedRole() }) { endpoint in
            _ = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(role: role))).credentials()
            let call = try #require(endpoint.calls.first)
            #expect(call.form["RoleSessionName"]?.hasPrefix("PuggleDB-") == true && call.form["ExternalId"] == nil && call.form["DurationSeconds"] == nil)
        }
    }

    @Test("An MFA code is asked of the person and sent with the device; six digits are asked for again, and a code AWS refuses is asked for again saying why")
    func mfaCode() async throws {
        let role = AWSAssumeRoleSettings(roleARN: "arn:aws:iam::123456789012:role/team/Analyst", mfaSerial: Support.mfaSerial)
        let person = DynamoDBSignInTestPerson(codes: ["12 34", "111111", "222 333"])
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in
            call.form["TokenCode"] == "111111" ? Support.refusedCode : Support.assumedRole()
        }) { endpoint in
            let provider = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(role: role), person: person))
            #expect(try await provider.credentials().accessKeyID == Support.roleKeys.accessKeyID)
            #expect(endpoint.calls.map { $0.form["TokenCode"] } == ["111111", "222333"])
            #expect(endpoint.calls.allSatisfy { $0.form["SerialNumber"] == Support.mfaSerial })
        }
        let requests = person.mfaRequests
        #expect(requests.map(\.problem) == [nil, "Enter the six digits the MFA device shows.",
                                            "AWS didn’t take the code 111111. Enter the code the MFA device shows now; each code works once."])
        #expect(requests.first?.message == "Enter the code from the MFA device \(Support.mfaSerial) to take on the role Analyst.")
    }

    @Test("After three codes AWS refuses, its refusal is shown; a person who cancels stops the sign-in; nobody to ask gets a sentence")
    func mfaEnds() async throws {
        let role = AWSAssumeRoleSettings(roleARN: Support.analystARN, mfaSerial: Support.mfaSerial)
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { _ in Support.refusedCode }) { endpoint in
            let person = DynamoDBSignInTestPerson(codes: ["111111", "222222", "333333", "444444"])
            let provider = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(role: role), person: person))
            await #expect { try await provider.credentials() } throws: { ($0 as? AWSServiceError)?.code == "AccessDenied" }
            #expect(person.mfaRequests.count == 3 && endpoint.calls.count == 3)

            let cancelling = DynamoDBSignInTestPerson()
            let cancelled = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(role: role), person: cancelling))
            await #expect(throws: CancellationError.self) { try await cancelled.credentials() }

            let nobody = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(role: role)))
            await #expect { try await nobody.credentials() } throws: { ($0 as? AWSSignInError)?.reason == .needsPerson }
            #expect(endpoint.calls.count == 3)
        }
    }

    @Test("A role taken on with IAM Identity Center's role keys asks for at most an hour; one taken on with an access key asks for what the settings say")
    func chainedRoleHour() async throws {
        let settings = AWSIdentityCenterSettings(startURL: "https://corp.awsapps.com/start", region: "us-east-1", accountID: "123456789012",
                                                 roleName: "Reader")
        let role = AWSAssumeRoleSettings(roleARN: Support.analystARN, durationSeconds: 7200)
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in
            switch call.action {
            case "/token": Support.identityCenterTokens()
            case "/federation/credentials": Support.portalKeys()
            default: Support.assumedRole()
            }
        }) { endpoint in
            let chained = Support.context(Support.profile(.identityCenter(settings), role: role), secrets: Support.secrets(refreshToken: Support.keptIdentityCenterGrant()))
            _ = try await DynamoDBSignIn.credentialsProvider(in: chained).credentials()
            let assume = try #require(endpoint.calls.last)
            #expect(assume.action == "AssumeRole" && assume.form["DurationSeconds"] == "3600" && assume.accessKeyID == Support.roleKeys.accessKeyID)

            _ = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(role: role))).credentials()
            #expect(endpoint.calls.last?.form["DurationSeconds"] == "7200")
        }
    }

    @Test("A FIPS connection asks AWS STS at its FIPS host and signs for it: catches the request signed for sts.us-east-1.amazonaws.com")
    func fipsHost() async throws {
        var profile = Support.profile(role: AWSAssumeRoleSettings(roleARN: Support.analystARN))
        profile.usesFIPS = true
        let flow = Support.flow(Support.context(profile))
        let sts = flow.securityTokenService(signed: true)
        // The test hook sends every AWS request to the scripted endpoint, so the FIPS host is only chosen without it.
        #expect(AWSServiceEndpoints.override != nil || sts.http.endpoint?.absoluteString == "https://sts-fips.us-east-1.amazonaws.com")
        #expect(AWSServiceEndpoints.override != nil || sts.http.signsSentHost)
    }
}

/// When a DynamoDB connection's keys are fetched again: kept while they have five minutes to go, fetched again without
/// asking within those five minutes (the old ones serving if that fails), fetched again asking the person in their last
/// minute or once AWS refused them, one fetch at a time.
@Suite("DynamoDB credentials provider", .timeLimit(.minutes(1)))
struct DynamoDBCredentialsProviderTests {
    typealias Support = DynamoDBSignInTestSupport

    /// A clock the test moves.
    final class Clock: Sendable {
        private let time = LockedValue(Date())
        var now: @Sendable () -> Date { { [time] in time.value } }
        func advance(_ seconds: TimeInterval) { time.withLock { $0 += seconds } }
    }

    @Test("Within five minutes of their end the keys are fetched again without asking; when that needs the person, the old ones serve until their last minute")
    func refreshesEarly() async throws {
        let clock = Clock()
        let role = AWSAssumeRoleSettings(roleARN: Support.analystARN, mfaSerial: Support.mfaSerial)
        let person = DynamoDBSignInTestPerson(codes: ["111111", "222222"])
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { _ in Support.assumedRole() }) { endpoint in
            let provider = try await Support.provider(Support.context(Support.profile(role: role), person: person), now: clock.now)
            let first = try await provider.current()
            #expect(endpoint.calls.count == 1 && person.mfaRequests.count == 1)

            clock.advance(first.expiration.timeIntervalSince(clock.now()) - 200)
            #expect(try await provider.current() == first)
            #expect(endpoint.calls.count == 1 && person.mfaRequests.count == 1 && provider.flow.memory.quietRefreshFailedAt != nil)

            clock.advance(10)
            #expect(try await provider.current() == first)

            clock.advance(150)
            _ = try await provider.current()
            #expect(endpoint.calls.count == 2 && person.mfaRequests.count == 2)
        }
    }

    @Test("Keys a role gives without MFA are fetched again quietly within their last five minutes, and again after AWS refused them")
    func refetches() async throws {
        let clock = Clock()
        // Each answer's keys last an hour from the test's clock.
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { _ in Support.assumedRole(seconds: clock.now().timeIntervalSinceNow + 3600) }) { endpoint in
            let provider = try await Support.provider(Support.context(Support.profile(role: AWSAssumeRoleSettings(roleARN: Support.analystARN))),
                                                      now: clock.now)
            let first = try await provider.current()
            clock.advance(first.expiration.timeIntervalSince(clock.now()) - 200)
            _ = try await provider.current()
            #expect(endpoint.calls.count == 2 && provider.flow.memory.quietRefreshFailedAt == nil)
            _ = try await provider.current()
            #expect(endpoint.calls.count == 2)
            await provider.refused()
            _ = try await provider.current()
            #expect(endpoint.calls.count == 3)
        }
    }

    @Test("Requests that need keys at once share one fetch, and one AWS refuses fails them all without asking again")
    func oneFetchAtATime() async throws {
        let refuses = LockedValue(true)
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { _ in
            try? await Task.sleep(for: .milliseconds(200))
            return refuses.value ? AWSReplies.xmlError("AccessDenied", "User is not authorized to perform: sts:AssumeRole", status: 403) : Support.assumedRole()
        }) { endpoint in
            let provider = try await Support.provider(Support.context(Support.profile(role: AWSAssumeRoleSettings(roleARN: Support.analystARN))))
            let failures = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<4 { group.addTask { (try? await provider.credentials()) == nil } }
                return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
            }
            #expect(failures == 4 && endpoint.calls.count == 1)

            refuses.set(false)
            let keys = await withTaskGroup(of: String?.self) { group in
                for _ in 0..<4 { group.addTask { try? await provider.credentials().accessKeyID } }
                return await group.reduce(into: [String?]()) { $0.append($1) }
            }
            #expect(keys == Array(repeating: Support.roleKeys.accessKeyID, count: 4) && endpoint.calls.count == 2)
        }
    }

    @Test("A request AWS refuses for expired keys is sent once more with keys fetched again: catches the old keys sent twice")
    func retriesWithNewKeys() async throws {
        let expired = LockedValue(true)
        let issued = LockedValue(0)
        try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in
            if call.service == "sts" {
                issued.withLock { $0 += 1 }
                return Support.assumedRole()
            }
            if expired.value {
                expired.set(false)
                return AWSReplies.json10Error("ExpiredTokenException", "The security token included in the request is expired")
            }
            return AWSReplies.json10(#"{"TableNames":["orders"]}"#)
        }) { endpoint in
            var profile = Support.profile(role: AWSAssumeRoleSettings(roleARN: Support.analystARN))
            profile.maxAttempts = 1
            let client = try await DynamoDBConnector().client(profile: profile, secrets: Support.secrets(), interaction: nil)
            #expect(try await client.send(DynamoDBListTablesRequest()).tableNames == ["orders"])
            #expect(issued.value == 2)
            #expect(endpoint.calls.filter { $0.service == "dynamodb" }.map(\.accessKeyID) == Array(repeating: Support.roleKeys.accessKeyID, count: 2))
        }
    }
}

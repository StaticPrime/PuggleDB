import AuroraStandIn
import CryptoKit
@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
@testable import RedshiftStandIn
import Testing

private typealias Support = DynamoDBStandInTestSupport

@Suite("DynamoDB stand-in sign-in")
struct DynamoDBStandInIdentityTests {
    @Test("GetCallerIdentity names each account's user, and AssumeRole's keys sign DynamoDB requests that reach the role's account, the second account's role included; GetCallerIdentity with them names the session, and each AWS STS request's awsRequest event names its Action: catches role sessions landing in the wrong account's tables")
    func assumeRole() async throws {
        try await Support.withFront { standIn, local in
            let summary = standIn.summary
            let main = try await Support.sts(standIn.awsURL, ["Action": "GetCallerIdentity"], credentials: Support.keys)
            #expect(main.status == 200 && main.xml("Arn") == "arn:aws:iam::123456789012:user/puggledb-dynamodb-tester" && main.xml("Account") == "123456789012")
            #expect(main.xml("UserId")?.hasPrefix("AIDA") == true && main.xml("UserId")?.count == 21)
            let extra = try await Support.sts(standIn.awsURL, ["Action": "GetCallerIdentity"], credentials: Support.extraKeys, signedHost: "sts.amazonaws.com")
            #expect(extra.xml("Account") == "210987654321")

            let role = try #require(summary.roleARN)
            let assumed = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "tester"], credentials: Support.keys)
            let keys = try #require(assumed.credentials, "\(assumed.text)")
            #expect(keys.accessKeyID.hasPrefix("ASIA") && assumed.xml("Arn") == "arn:aws:sts::123456789012:assumed-role/puggledb-dynamodb/tester")
            #expect(assumed.xml("AssumedRoleId")?.hasSuffix(":tester") == true && assumed.xml("PackedPolicySize") == "0")
            let actions = standIn.events.recorded.filter { $0.name == "awsRequest" && $0.text("service") == "sts" }.compactMap { $0.text("action") }
            #expect(actions == ["GetCallerIdentity", "GetCallerIdentity", "AssumeRole"])
            let listed = try await Support.send(standIn.awsURL, "ListTables", credentials: keys)
            #expect(listed.status == 200 && local.received.last?.accessKeyID == "P123456789012")
            let who = try await Support.sts(standIn.awsURL, ["Action": "GetCallerIdentity"], credentials: keys)
            #expect(who.xml("Arn") == "arn:aws:sts::123456789012:assumed-role/puggledb-dynamodb/tester" && who.xml("UserId")?.hasPrefix("AROA") == true)

            let crossRole = try #require(summary.crossAccountRoleARN)
            let cross = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": crossRole, "RoleSessionName": "across"],
                                              credentials: Support.keys)
            let crossKeys = try #require(cross.credentials, "\(cross.text)")
            #expect(cross.xml("Arn") == "arn:aws:sts::210987654321:assumed-role/puggledb-dynamodb-cross/across")
            _ = try await Support.send(standIn.awsURL, "ListTables", credentials: crossKeys, signedHost: "210987654321.ddb.us-east-1.amazonaws.com")
            #expect(local.received.last?.accessKeyID == "P210987654321")
            #expect(Support.requests(standIn).last?.text("hostKind") == "account" && Support.requests(standIn).last?.text("account") == "210987654321")

            let forged = AWSCredentials(accessKeyID: keys.accessKeyID, secretAccessKey: keys.secretAccessKey, sessionToken: "IQoJforged")
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: forged).code == "UnrecognizedClientException")
        }
    }

    @Test("Sessions last as the role and role chaining allow: 12 hours from the user's keys on a role that allows it, at most an hour from a session's keys, and never past a role's maximum; parameters outside AssumeRole's limits are ValidationError: catches a chained session asked for longer than AWS gives")
    func durations() async throws {
        try await Support.withFront { standIn, _ in
            let role = try #require(standIn.summary.roleARN)
            let external = try #require(standIn.summary.externalRoleARN)
            let externalID = try #require(standIn.summary.externalID)
            let long = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "long", "DurationSeconds": "43200"],
                                             credentials: Support.keys)
            let keys = try #require(long.credentials, "\(long.text)")
            let expiration = try #require(long.xml("Expiration").flatMap { try? Date($0, strategy: .iso8601) })
            #expect(abs(expiration.timeIntervalSinceNow - 43200) < 60)
            let chained = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "chain", "DurationSeconds": "7200"],
                                                credentials: keys)
            #expect(chained.status == 400 && chained.xml("Code") == "ValidationError"
                && chained.xml("Message") == "The requested DurationSeconds exceeds the 1 hour session limit for roles assumed by role chaining.")
            let hour = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "chain", "DurationSeconds": "3600"],
                                             credentials: keys)
            #expect(hour.credentials != nil)
            let tooLong = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": external, "RoleSessionName": "x1", "ExternalId": externalID,
                                                                 "DurationSeconds": "7200"], credentials: Support.keys)
            #expect(tooLong.xml("Message") == "The requested DurationSeconds exceeds the MaxSessionDuration set for this role.")
            let short = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "x1", "DurationSeconds": "899"],
                                              credentials: Support.keys)
            #expect(short.xml("Message") == "1 validation error detected: Value '899' at 'durationSeconds' failed to satisfy constraint: Member must have value greater than or equal to 900")
            let name = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "has space"], credentials: Support.keys)
            #expect(name.xml("Code") == "ValidationError" && name.xml("Message")?.hasSuffix("Member must satisfy regular expression pattern: [\\w+=,.@-]*") == true)
            let missing = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": role], credentials: Support.keys)
            #expect(missing.xml("Code") == "MissingParameter" && missing.xml("Message") == "The request must contain the parameter RoleSessionName.")
            let unknown = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": "arn:aws:iam::123456789012:role/nobody",
                                                                 "RoleSessionName": "x1"], credentials: Support.keys)
            #expect(unknown.status == 403 && unknown.xml("Code") == "AccessDenied"
                && unknown.xml("Message") == "User: arn:aws:iam::123456789012:user/puggledb-dynamodb-tester is not authorized to perform: sts:AssumeRole on resource: arn:aws:iam::123456789012:role/nobody")
            let other = try await Support.sts(standIn.awsURL, ["Action": "GetSessionToken"], credentials: Support.keys)
            #expect(other.xml("Code") == "InvalidAction" && other.xml("Message") == "The local DynamoDB stand-in doesn't answer sts:GetSessionToken.")
            #expect(standIn.events.recorded.contains { $0.name == "gap" && $0.text("what") == "sts:GetSessionToken" })
        }
    }

    @Test("A role that asks for an external ID takes only that one, and a role that asks for MFA takes only the device's current code, each step's once; a code without a serial number is refused: catches MFA and external ID checks that wave anything through")
    func externalIDAndMFA() async throws {
        try await Support.withFront { standIn, _ in
            let summary = standIn.summary
            let external = try #require(summary.externalRoleARN)
            let mfaRole = try #require(summary.mfaRoleARN)
            let serial = try #require(summary.mfaSerial)
            func assume(_ parameters: [String: String]) async throws -> Support.STSReply {
                try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleSessionName": "mfa-test"].merging(parameters) { $1 }, credentials: Support.keys)
            }
            #expect(try await assume(["RoleArn": external]).xml("Code") == "AccessDenied")
            #expect(try await assume(["RoleArn": external, "ExternalId": "someone-else"]).xml("Code") == "AccessDenied")
            #expect(try await assume(["RoleArn": external, "ExternalId": "has space"]).xml("Code") == "ValidationError")
            let externalID = try #require(summary.externalID)
            #expect(try await assume(["RoleArn": external, "ExternalId": externalID]).credentials != nil)

            #expect(try await assume(["RoleArn": mfaRole]).xml("Code") == "AccessDenied")
            let incomplete = try await assume(["RoleArn": mfaRole, "SerialNumber": serial])
            #expect(incomplete.xml("Message") == "MultiFactorAuthentication failed, must provide both MFA serial number and one time pass code.")
            let now = DynamoDBStandInMFA.counter(at: Date())
            let near = Set([now - 1, now, now + 1].map { DynamoDBStandInMFA.code(counter: $0) })
            let wrong = try #require(["000000", "111111", "222222", "333333"].first { !near.contains($0) })
            #expect(try await assume(["RoleArn": mfaRole, "SerialNumber": serial, "TokenCode": wrong]).xml("Message")
                == "MultiFactorAuthentication failed with invalid MFA one time pass code.")
            #expect(try await assume(["RoleArn": mfaRole, "SerialNumber": serial, "TokenCode": "12345"]).xml("Code") == "ValidationError")
            #expect(try await assume(["RoleArn": mfaRole, "SerialNumber": "short", "TokenCode": DynamoDBStandInMFA.code(counter: now)]).xml("Code")
                == "ValidationError")
            let code = DynamoDBStandInMFA.code(counter: now)
            #expect(try await assume(["RoleArn": mfaRole, "SerialNumber": serial, "TokenCode": code]).credentials != nil)
            #expect(try await assume(["RoleArn": mfaRole, "SerialNumber": serial, "TokenCode": code]).xml("Code") == "AccessDenied")
            #expect(try await assume(["RoleArn": mfaRole, "SerialNumber": serial, "TokenCode": DynamoDBStandInMFA.code(counter: now + 1)]).credentials != nil)
            let otherSerial = "arn:aws:iam::123456789012:mfa/someone"
            #expect(try await assume(["RoleArn": mfaRole, "SerialNumber": otherSerial, "TokenCode": DynamoDBStandInMFA.code(counter: now - 1)]).xml("Code")
                == "AccessDenied")
        }
    }

    @Test("The MFA device's codes are RFC 6238's: the RFC's SHA-1 test vectors, cut to six digits: catches codes an authenticator app wouldn't show")
    func totp() {
        let rfc = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
        #expect(DynamoDBStandInMFA.base32(rfc) == Array("12345678901234567890".utf8))
        #expect(DynamoDBStandInMFA.code(at: Date(timeIntervalSince1970: 59), secret: rfc) == "287082")
        #expect(DynamoDBStandInMFA.code(at: Date(timeIntervalSince1970: 1_111_111_109), secret: rfc) == "081804")
        #expect(DynamoDBStandInMFA.code(at: Date(timeIntervalSince1970: 2_000_000_000), secret: rfc) == "279037")
        #expect(DynamoDBStandInMFA.base32(DynamoDBStandInMFA.secret)?.count == 20 && DynamoDBStandInMFA.base32("not base32!") == nil)
    }

    @Test("IAM Identity Center's portal lists both accounts and their permission sets a page at a time, gives role credentials that reach the chosen account's tables, refuses what isn't assigned and tokens it didn't give or that signed out: catches a portal that hands any account's keys to anyone")
    func portal() async throws {
        try await Support.withFront { standIn, local in
            let token = standIn.front.identity.aws.identityProviders.identityCenterAccessToken(for: .alice)
            let accounts = try await Support.portal(standIn.awsURL, "/assignment/accounts", token: token)
            #expect(accounts.status == 200 && accounts.json["accountList"]?.array?.compactMap { $0["accountId"]?.string } == ["123456789012", "210987654321"])
            #expect(accounts.json["accountList"]?.array?.first?["emailAddress"]?.string?.hasSuffix("@puggledb.test") == true)
            let first = try await Support.portal(standIn.awsURL, "/assignment/accounts", ["max_result": "1"], token: token)
            let next = try #require(first.json["nextToken"]?.string)
            let second = try await Support.portal(standIn.awsURL, "/assignment/accounts", ["max_result": "1", "next_token": next], token: token)
            #expect(second.json["accountList"]?.array?.first?["accountId"]?.string == "210987654321" && second.json["nextToken"] == .null)
            #expect(try await Support.portal(standIn.awsURL, "/assignment/accounts", ["max_result": "101"], token: token).headers["x-amzn-errortype"]
                == "InvalidRequestException")
            let roles = try await Support.portal(standIn.awsURL, "/assignment/roles", ["account_id": "123456789012"], token: token)
            #expect(roles.json["roleList"]?.array?.compactMap { $0["roleName"]?.string } == ["PuggleDBDynamoDBAccess", "PuggleDBDynamoDBAdmin"])
            let notAssigned = try await Support.portal(standIn.awsURL, "/assignment/roles", ["account_id": "999999999999"], token: token)
            #expect(notAssigned.status == 403 && notAssigned.headers["x-amzn-errortype"] == "ForbiddenException")

            let credentials = try await Support.portal(standIn.awsURL, "/federation/credentials", ["account_id": "210987654321",
                                                                                                  "role_name": "PuggleDBDynamoDBAccess"], token: token)
            let role = try #require(credentials.json["roleCredentials"])
            let keys = AWSCredentials(accessKeyID: role["accessKeyId"]?.string ?? "", secretAccessKey: role["secretAccessKey"]?.string ?? "",
                                      sessionToken: role["sessionToken"]?.string)
            let expiration = try #require(role["expiration"]?.int)
            #expect(abs(Double(expiration) / 1000 - Date().timeIntervalSince1970 - 3600) < 60)
            _ = try await Support.send(standIn.awsURL, "ListTables", credentials: keys)
            #expect(local.received.last?.accessKeyID == "P210987654321")
            let who = try await Support.sts(standIn.awsURL, ["Action": "GetCallerIdentity"], credentials: keys)
            #expect(who.xml("Arn")?.hasPrefix("arn:aws:sts::210987654321:assumed-role/AWSReservedSSO_PuggleDBDynamoDBAccess_") == true
                && who.xml("Arn")?.hasSuffix("/alice@puggledb.test") == true)
            let admin = try await Support.portal(standIn.awsURL, "/federation/credentials", ["account_id": "210987654321", "role_name": "PuggleDBDynamoDBAdmin"],
                                                 token: token)
            #expect(admin.status == 403)
            #expect(try await Support.portal(standIn.awsURL, "/federation/credentials", ["account_id": "123456789012"], token: token).status == 400)
            #expect(try await Support.portal(standIn.awsURL, "/assignment/accounts", token: "not-a-token").status == 401)
            #expect(try await Support.portal(standIn.awsURL, "/assignment/accounts", token: nil).headers["x-amzn-errortype"] == "UnauthorizedException")
            #expect(try await Support.portal(standIn.awsURL, "/logout", token: token, method: "POST").status == 200)
            #expect(try await Support.portal(standIn.awsURL, "/assignment/accounts", token: token).status == 401)
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: keys).status == 200)
            let events = Support.requests(standIn).filter { $0.text("service") == "portal.sso" }.compactMap { $0.text("action") }
            #expect(events.contains("ListAccounts") && events.contains("GetRoleCredentials") && events.contains("Logout"))
        }
    }

    @Test("The embedded endpoint answers what the front passes it: an OpenID Connect sign-in's unsigned AssumeRoleWithWebIdentity gives keys the front takes, IAM Identity Center's RegisterClient answers, and Amazon S3 serves the front's own store to the test keys and to role sessions; expire ends every session: catches sign-in keys DynamoDB refuses, or a second S3 store")
    func embedded() async throws {
        try await Support.withFront { standIn, local in
            let summary = standIn.summary
            let providers = standIn.front.identity.aws.identityProviders
            let oidcRole = try #require(summary.oidcRoleARN)
            let federated = try await Support.unsignedForm(standIn.awsURL, ["Action": "AssumeRoleWithWebIdentity", "Version": "2011-06-15",
                                                                            "RoleArn": oidcRole, "RoleSessionName": "alice",
                                                                            "WebIdentityToken": providers.oidcIDToken(for: .alice)])
            let keys = try #require(federated.credentials, "\(federated.text)")
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: keys).status == 200)
            #expect(local.received.last?.accessKeyID == "P123456789012")
            let who = try await Support.sts(standIn.awsURL, ["Action": "GetCallerIdentity"], credentials: keys)
            #expect(who.xml("Arn") == "arn:aws:sts::123456789012:assumed-role/puggledb-oidc/alice")

            var register = URLRequest(url: URL(string: standIn.awsURL + "/client/register")!)
            register.httpMethod = "POST"
            register.setValue("application/json", forHTTPHeaderField: "Content-Type")
            register.httpBody = DynamoDBStandInJSON.object(["clientName": "puggledb-tests", "clientType": "public", "scopes": ["sso:account:access"],
                                                            "grantTypes": ["authorization_code", "refresh_token"],
                                                            "redirectUris": ["http://127.0.0.1:7890/"]]).data
            let registered = try await Support.transfer(register)
            #expect(registered.status == 200 && registered.json["clientId"]?.string?.isEmpty == false, "\(registered.text)")

            let put = try await Support.s3(standIn.awsURL, "PUT", "/puggledb-test-data/puggledb/hello.txt", body: Data("hello".utf8), credentials: Support.keys)
            #expect(put.status == 200, "\(put.text)")
            #expect(standIn.front.objectStore.object(bucket: "puggledb-test-data", key: "puggledb/hello.txt")?.data == Data("hello".utf8))
            let roleARN = try #require(summary.roleARN)
            let role = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": roleARN, "RoleSessionName": "s3"], credentials: Support.keys)
            let roleKeys = try #require(role.credentials)
            let got = try await Support.s3(standIn.awsURL, "GET", "/puggledb-test-data/puggledb/hello.txt", credentials: roleKeys)
            #expect(got.status == 200 && got.text == "hello", "\(got.text)")
            let buckets = try await Support.s3(standIn.awsURL, "GET", "/", credentials: keys)
            #expect(buckets.text.contains("<Name>puggledb-test-data</Name>"))
            #expect(Support.requests(standIn).contains { $0.text("service") == "s3" && $0.text("action") == "GetObject" && $0.number("status") == 200 })

            let control = try #require(summary.controlURL)
            var expire = URLRequest(url: URL(string: control + "/expire")!)
            expire.httpMethod = "POST"
            expire.setValue(summary.controlToken, forHTTPHeaderField: "X-PuggleDB-Control")
            #expect(try await Support.transfer(expire).status == 200)
            let expired = try await Support.send(standIn.awsURL, "ListTables", credentials: roleKeys)
            #expect(expired.status == 400 && expired.type == "com.amazon.coral.service#ExpiredTokenException")
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: keys).code == "ExpiredTokenException")
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys).status == 200)
        }
    }

    @Test("The summary names the roles, the external ID, the MFA device and the identity providers, and the environment file carries them: catches live tests that can't find a role to assume")
    func summary() async throws {
        try await Support.withFront { standIn, _ in
            let environment = standIn.summary.environment
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_ROLE_ARN"] == "arn:aws:iam::123456789012:role/puggledb-dynamodb")
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_CROSS_ACCOUNT_ROLE_ARN"] == "arn:aws:iam::210987654321:role/puggledb-dynamodb-cross")
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_MFA_SERIAL"] == "arn:aws:iam::123456789012:mfa/puggledb-dynamodb-tester")
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_MFA_SECRET"] == DynamoDBStandInMFA.secret)
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_EXTERNAL_ID"] == "puggledb-external-id-0001")
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_OIDC_ROLE_ARN"] == "arn:aws:iam::123456789012:role/puggledb-oidc")
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_SAML_ROLE_ARN"] == "arn:aws:iam::123456789012:role/puggledb-saml")
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_IDP"]?.hasPrefix("http://127.0.0.1:") == true)
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_ROLE"] == "PuggleDBDynamoDBAccess")
            #expect(environment["PUGGLEDB_LIVE_DYNAMODB_S3_LOCATION"] == "s3://puggledb-test-data/puggledb/")
        }
    }
}

extension DynamoDBStandInTestSupport {
    /// An AWS STS reply: its XML and the values a test reads.
    struct STSReply: Sendable {
        var status: Int
        var text: String

        /// The text of the first element `name`; nil when there's none.
        func xml(_ name: String) -> String? {
            guard let start = text.range(of: "<\(name)>"), let end = text.range(of: "</\(name)>", range: start.upperBound..<text.endIndex) else { return nil }
            return String(text[start.upperBound..<end.lowerBound]).replacingOccurrences(of: "&apos;", with: "'").replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
        }

        /// The keys in `<Credentials>`; nil when there are none.
        var credentials: AWSCredentials? {
            guard let id = xml("AccessKeyId"), let secret = xml("SecretAccessKey") else { return nil }
            return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: xml("SessionToken"))
        }
    }

    /// The form body of `parameters`, encoded as AWS's Query protocol sends it.
    static func form(_ parameters: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(parameters.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").utf8)
    }

    /// Posts `parameters` to AWS STS (with Version 2011-06-15), signed by `credentials` for `signedHost`.
    static func sts(_ url: String, _ parameters: [String: String], credentials: AWSCredentials,
                    signedHost: String = "sts.us-east-1.amazonaws.com") async throws -> STSReply {
        let body = form(parameters.merging(["Version": "2011-06-15"]) { first, _ in first })
        let date = Date()
        var headers: [(name: String, value: String)] = [("content-type", "application/x-www-form-urlencoded; charset=utf-8"), ("host", signedHost),
                                                        ("x-amz-date", AWSSignatureV4.amzDate(date))]
        if let token = credentials.sessionToken { headers.append(("x-amz-security-token", token)) }
        let signing = AWSSignatureV4.Request(method: "POST", headers: headers, body: Array(body))
        let authorization = AWSSignatureV4.authorization(for: signing, accessKeyID: credentials.accessKeyID, secretAccessKey: credentials.secretAccessKey,
                                                         scope: AWSSignatureV4.Scope(date: date, region: "us-east-1", service: "sts"))
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        for header in headers where header.name != "host" { request.setValue(header.value, forHTTPHeaderField: header.name) }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.httpBody = body
        let reply = try await transfer(request)
        return STSReply(status: reply.status, text: reply.text)
    }

    /// Posts `parameters` unsigned, as AWS STS's federation calls go.
    static func unsignedForm(_ url: String, _ parameters: [String: String]) async throws -> STSReply {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = form(parameters)
        let reply = try await transfer(request)
        return STSReply(status: reply.status, text: reply.text)
    }

    /// A call to IAM Identity Center's portal with the access token in `x-amz-sso_bearer_token`.
    static func portal(_ url: String, _ path: String, _ query: [String: String] = [:], token: String?, method: String = "GET") async throws -> Reply {
        var components = URLComponents(string: url + path)!
        if !query.isEmpty { components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        if let token { request.setValue(token, forHTTPHeaderField: "x-amz-sso_bearer_token") }
        return try await transfer(request)
    }

    /// An Amazon S3 request (path-style) signed by `credentials` for `s3.us-east-1.amazonaws.com`.
    static func s3(_ url: String, _ method: String, _ path: String, body: Data = Data(), credentials: AWSCredentials) async throws -> Reply {
        let date = AWSSignatureV4.amzDate(Date())
        let payload = RedshiftStandInS3Signature.hex(SHA256.hash(data: body))
        var headers: [(name: String, value: String)] = [("host", "s3.us-east-1.amazonaws.com"), ("x-amz-content-sha256", payload), ("x-amz-date", date)]
        if let token = credentials.sessionToken { headers.append(("x-amz-security-token", token)) }
        let authorization = RedshiftStandInS3Signature.authorization(method: method, path: path, headers: headers, payloadHash: payload,
                                                                     credentials: credentials, region: "us-east-1", amzDate: date)
        var request = URLRequest(url: URL(string: url + path)!)
        request.httpMethod = method
        for header in headers where header.name != "host" { request.setValue(header.value, forHTTPHeaderField: header.name) }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        if method == "PUT" { request.httpBody = body }
        return try await transfer(request)
    }
}

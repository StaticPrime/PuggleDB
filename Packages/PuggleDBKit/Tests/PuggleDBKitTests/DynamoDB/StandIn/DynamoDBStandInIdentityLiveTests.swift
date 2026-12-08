import CryptoKit
@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// The stand-in's sign-in services as a live run runs them: AWS STS's roles, the MFA device, IAM Identity Center's
/// sign-in and portal, an OpenID Connect sign-in and Amazon S3, each giving keys DynamoDB requests are taken with.
@Suite("Live: DynamoDB stand-in sign-in", .enabled(if: DynamoDBLive.hasSignIn), .serialized, .timeLimit(.minutes(2)))
struct DynamoDBStandInIdentityLiveTests {
    typealias Support = DynamoDBStandInTestSupport

    static var url: String { DynamoDBLive.awsURL ?? "" }
    static var keys: AWSCredentials { DynamoDBLive.credentials ?? AWSCredentials(accessKeyID: "", secretAccessKey: "") }

    @Test("A session of the first account's role works on that account's tables, a session of the second account's role on the second account's (seen with its own keys), MFA and external-ID roles take the run's device code and ID, and a chained session can't last past an hour: catches the run's roles failing the way PuggleDB signs in")
    func roles() async throws {
        let role = try #require(DynamoDBLive.roleARN)
        let session = try await Support.sts(Self.url, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "live", "DurationSeconds": "7200"],
                                            credentials: Self.keys)
        let keys = try #require(session.credentials, "\(session.text)")
        let table = DynamoDBLive.tableName("role")
        let create = try await Support.send(Self.url, "CreateTable", [
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
        ], credentials: keys)
        #expect(create.status == 200 && create.json["TableDescription"]?["TableArn"]?.string?.contains(":\(DynamoDBLive.account ?? ""):table/") == true)
        #expect(try await Support.send(Self.url, "DescribeTable", ["TableName": .string(table)], credentials: Self.keys).status == 200)
        let chained = try await Support.sts(Self.url, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "chain", "DurationSeconds": "7200"],
                                            credentials: keys)
        #expect(chained.xml("Code") == "ValidationError")
        try await DynamoDBLive.waitUntilActive(table: table, credentials: keys)
        _ = try await Support.send(Self.url, "DeleteTable", ["TableName": .string(table)], credentials: keys)

        let crossRole = try #require(DynamoDBLive.crossAccountRoleARN)
        let extraKeys = try #require(DynamoDBLive.extraCredentials)
        let cross = try await Support.sts(Self.url, ["Action": "AssumeRole", "RoleArn": crossRole, "RoleSessionName": "across"], credentials: Self.keys)
        let crossKeys = try #require(cross.credentials, "\(cross.text)")
        let crossTable = DynamoDBLive.tableName("cross")
        let made = try await Support.send(Self.url, "CreateTable", [
            "TableName": .string(crossTable), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
        ], credentials: crossKeys)
        #expect(made.status == 200)
        #expect(try await Support.send(Self.url, "DescribeTable", ["TableName": .string(crossTable)], credentials: extraKeys).status == 200)
        #expect(try await Support.send(Self.url, "DescribeTable", ["TableName": .string(crossTable)], credentials: Self.keys).code == "ResourceNotFoundException")
        try await DynamoDBLive.waitUntilActive(table: crossTable, credentials: extraKeys)
        _ = try await Support.send(Self.url, "DeleteTable", ["TableName": .string(crossTable)], credentials: extraKeys)

        let mfaRole = try #require(DynamoDBLive.mfaRoleARN)
        let serial = try #require(DynamoDBLive.mfaSerial)
        let secret = try #require(DynamoDBLive.mfaSecret)
        let code = DynamoDBStandInMFA.code(counter: DynamoDBStandInMFA.counter(at: Date()) + 1, secret: secret)
        let mfa = try await Support.sts(Self.url, ["Action": "AssumeRole", "RoleArn": mfaRole, "RoleSessionName": "mfa", "SerialNumber": serial,
                                                   "TokenCode": code], credentials: Self.keys)
        #expect(mfa.credentials != nil, "\(mfa.text)")
        let externalRole = try #require(DynamoDBLive.externalRoleARN)
        let externalID = try #require(DynamoDBLive.externalID)
        let external = try await Support.sts(Self.url, ["Action": "AssumeRole", "RoleArn": externalRole, "RoleSessionName": "ext", "ExternalId": externalID],
                                             credentials: Self.keys)
        #expect(external.credentials != nil, "\(external.text)")
    }

    @Test("IAM Identity Center's sign-in through the front (RegisterClient, the browser's authorize, CreateToken with PKCE) gives a token the portal lists both accounts for, and its role credentials reach the chosen account; an OpenID Connect ID token from the test provider gives keys too: catches the sign-in flows PuggleDB runs ending without keys DynamoDB takes")
    func identityCenterAndOIDC() async throws {
        var register = URLRequest(url: URL(string: Self.url + "/client/register")!)
        register.httpMethod = "POST"
        register.setValue("application/json", forHTTPHeaderField: "Content-Type")
        register.httpBody = DynamoDBStandInJSON.object(["clientName": "puggledb-live", "clientType": "public", "scopes": ["sso:account:access"],
                                                        "grantTypes": ["authorization_code", "refresh_token"],
                                                        "redirectUris": ["http://127.0.0.1:7890/"]]).data
        let client = try await Support.transfer(register)
        let clientID = try #require(client.json["clientId"]?.string, "\(client.text)")
        let clientSecret = try #require(client.json["clientSecret"]?.string)
        let verifier = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        var authorize = URLComponents(string: Self.url + "/authorize")!
        authorize.queryItems = [URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: clientID),
                                URLQueryItem(name: "redirect_uri", value: "http://127.0.0.1:7890/"), URLQueryItem(name: "scopes", value: "sso:account:access"),
                                URLQueryItem(name: "state", value: "live"), URLQueryItem(name: "code_challenge", value: challenge),
                                URLQueryItem(name: "code_challenge_method", value: "S256")]
        let redirected = try await Support.redirect(authorize.url!)
        let location = try #require(redirected)
        let code = try #require(URLComponents(string: location)?.queryItems?.first { $0.name == "code" }?.value, "\(location)")
        var token = URLRequest(url: URL(string: Self.url + "/token")!)
        token.httpMethod = "POST"
        token.setValue("application/json", forHTTPHeaderField: "Content-Type")
        token.httpBody = DynamoDBStandInJSON.object(["clientId": .string(clientID), "clientSecret": .string(clientSecret), "grantType": "authorization_code",
                                                     "code": .string(code), "redirectUri": "http://127.0.0.1:7890/", "codeVerifier": .string(verifier)]).data
        let tokens = try await Support.transfer(token)
        let accessToken = try #require(tokens.json["accessToken"]?.string, "\(tokens.text)")
        let accounts = try await Support.portal(Self.url, "/assignment/accounts", token: accessToken)
        #expect(accounts.json["accountList"]?.array?.compactMap { $0["accountId"]?.string } == [DynamoDBLive.account, DynamoDBLive.extraAccount].compactMap { $0 })
        let roleName = try #require(DynamoDBLive.identityCenterRole)
        let credentials = try await Support.portal(Self.url, "/federation/credentials", ["account_id": DynamoDBLive.account ?? "", "role_name": roleName],
                                                   token: accessToken)
        let role = try #require(credentials.json["roleCredentials"], "\(credentials.text)")
        let keys = AWSCredentials(accessKeyID: role["accessKeyId"]?.string ?? "", secretAccessKey: role["secretAccessKey"]?.string ?? "",
                                  sessionToken: role["sessionToken"]?.string)
        #expect(try await Support.send(Self.url, "ListTables", credentials: keys).status == 200)

        let idp = try #require(DynamoDBLive.identityProviderURL)
        let idToken = try await Support.transfer(URLRequest(url: URL(string: idp + "/standin/token?kind=oidc&user=bob")!)).text
        let oidcRole = try #require(DynamoDBLive.oidcRoleARN)
        let federated = try await Support.unsignedForm(Self.url, ["Action": "AssumeRoleWithWebIdentity", "Version": "2011-06-15", "RoleArn": oidcRole,
                                                                  "RoleSessionName": "bob", "WebIdentityToken": idToken])
        let federatedKeys = try #require(federated.credentials, "\(federated.text)")
        let who = try await Support.sts(Self.url, ["Action": "GetCallerIdentity"], credentials: federatedKeys)
        #expect(who.xml("Arn")?.hasSuffix(":assumed-role/puggledb-oidc/bob") == true)
        #expect(try await Support.send(Self.url, "ListTables", credentials: federatedKeys).status == 200)
    }

    @Test("Amazon S3 at the front's address keeps objects for the test keys and a role session alike: catches export and import paths PuggleDB can't browse with role keys")
    func s3() async throws {
        let role = try #require(DynamoDBLive.roleARN)
        let session = try await Support.sts(Self.url, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "s3"], credentials: Self.keys)
        let keys = try #require(session.credentials)
        let key = "/puggledb-test-data/puggledb/live-\(UUID().uuidString.prefix(8)).json"
        #expect(try await Support.s3(Self.url, "PUT", key, body: Data(#"{"ok":true}"#.utf8), credentials: Self.keys).status == 200)
        let read = try await Support.s3(Self.url, "GET", key, credentials: keys)
        #expect(read.status == 200 && read.text == #"{"ok":true}"#)
        #expect(try await Support.s3(Self.url, "DELETE", key, credentials: keys).status == 204)
    }
}

extension DynamoDBStandInTestSupport {
    /// Refuses every redirect, so a test reads where the server sends the browser.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }

    /// Where `url` sends the browser (its `Location`); nil when it doesn't redirect.
    static func redirect(_ url: URL) async throws -> String? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(from: url)
        return (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location")
    }
}

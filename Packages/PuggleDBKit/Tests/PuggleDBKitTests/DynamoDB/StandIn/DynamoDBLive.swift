@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit

/// DynamoDB local and the local DynamoDB stand-in a live run uses, as its `PUGGLEDB_LIVE_DYNAMODB…` variables describe
/// them. Outside such a run every value is nil, so live suites gate on `isAvailable` (the stand-in) or `hasLocal`
/// (DynamoDB local alone, for a run without the stand-in and the DynamoDB local deployment) with `.enabled(if:)`, and
/// are skipped rather than failed.
///
/// The README's Tests section says how to start DynamoDB local and the stand-in and set the variables, then run
/// `swift test --package-path Packages/PuggleDBKit --filter 'DynamoDB.*LiveTests'`.
/// Name live suites `DynamoDB…LiveTests`, so that filter finds them and the unit filter `DynamoDB|DAX` runs them as
/// skipped outside a run.
///
/// What a run gives:
/// - DynamoDB local itself (`localURL`), which checks no signatures and takes any secret with an access key ID of
///   letters and digits (`localAccessKeyID`);
/// - the stand-in's front (`awsURL`), which checks signatures the way AWS does: send requests there signed for the real
///   host (`AWSServiceEndpoints.override`), or for its own address as a custom endpoint;
/// - the same front by AWS's own names over TLS (`tlsAddress`), reached through its HTTPS proxy (`proxyAddress`): set a
///   profile's proxy to it (HTTP CONNECT) and its CA certificate to the run's (`caPath`), and the profile connects as
///   it would to AWS, while nothing leaves the Mac;
/// - the test accounts and keys (`credentials`, `extraCredentials`), the region and the replica regions;
/// - the stand-in's JSON line (`standIn`), its events as JSON lines (`events()`), the run's CA (`caPath`) and TLS
///   identity (`identityPath`), for suites that start a stand-in of their own in the test process
///   (`startStandIn(_:)`).
/// Tests make their own tables with a run prefix (`tableName(_:)`) and delete them; DynamoDB local is in memory and
/// goes with the run. The run's tables take a second to be made, changed and deleted (the README's run starts the
/// stand-in with `--create-seconds 1 --update-seconds 1 --delete-seconds 1 --index-seconds 2`), and reads and writes on a table
/// that's still CREATING are refused, as on AWS: make tables with `makeTable(_:)` or `createTable(_:)`, which wait for
/// ACTIVE, or wait with `waitUntilActive(table:)` before writing.
enum DynamoDBLive {
    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    private static func value(_ name: String) -> String? {
        guard let value = environment[name], !value.isEmpty else { return nil }
        return value
    }

    /// `PUGGLEDB_LIVE_DYNAMODB_LOCAL`: DynamoDB local, http://127.0.0.1:P.
    static var localURL: String? { value("PUGGLEDB_LIVE_DYNAMODB_LOCAL") }
    /// `PUGGLEDB_LIVE_DYNAMODB_LOCAL_ACCESS_KEY_ID`: PUGGLEDBLOCAL.
    static var localAccessKeyID: String { value("PUGGLEDB_LIVE_DYNAMODB_LOCAL_ACCESS_KEY_ID") ?? DynamoDBStandInConfiguration.localAccessKeyID }
    /// Keys for DynamoDB local itself: its access key ID and any secret.
    static var localCredentials: AWSCredentials { AWSCredentials(accessKeyID: localAccessKeyID, secretAccessKey: "local") }
    /// `PUGGLEDB_LIVE_DYNAMODB_AWS`: the stand-in's front, http://127.0.0.1:P.
    static var awsURL: String? { value("PUGGLEDB_LIVE_DYNAMODB_AWS") }
    /// `PUGGLEDB_LIVE_DYNAMODB_REGION`: us-east-1.
    static var region: String { value("PUGGLEDB_LIVE_DYNAMODB_REGION") ?? "us-east-1" }
    /// `PUGGLEDB_LIVE_DYNAMODB_ACCOUNT`: 123456789012.
    static var account: String? { value("PUGGLEDB_LIVE_DYNAMODB_ACCOUNT") }
    /// `PUGGLEDB_LIVE_DYNAMODB_ACCESS_KEY_ID` and `…_SECRET_ACCESS_KEY`: the account's test keys.
    static var credentials: AWSCredentials? {
        guard let id = value("PUGGLEDB_LIVE_DYNAMODB_ACCESS_KEY_ID"), let secret = value("PUGGLEDB_LIVE_DYNAMODB_SECRET_ACCESS_KEY") else { return nil }
        return AWSCredentials(accessKeyID: id, secretAccessKey: secret)
    }
    /// `PUGGLEDB_LIVE_DYNAMODB_EXTRA_ACCOUNT`: the second account, 210987654321.
    static var extraAccount: String? { value("PUGGLEDB_LIVE_DYNAMODB_EXTRA_ACCOUNT") }
    /// `PUGGLEDB_LIVE_DYNAMODB_EXTRA_ACCESS_KEY_ID` and `…_EXTRA_SECRET_ACCESS_KEY`: its test keys.
    static var extraCredentials: AWSCredentials? {
        guard let id = value("PUGGLEDB_LIVE_DYNAMODB_EXTRA_ACCESS_KEY_ID"), let secret = value("PUGGLEDB_LIVE_DYNAMODB_EXTRA_SECRET_ACCESS_KEY") else {
            return nil
        }
        return AWSCredentials(accessKeyID: id, secretAccessKey: secret)
    }
    /// `PUGGLEDB_LIVE_DYNAMODB_REPLICA_REGIONS`: us-west-2 and eu-west-1.
    static var replicaRegions: [String] { (value("PUGGLEDB_LIVE_DYNAMODB_REPLICA_REGIONS") ?? "").split(separator: ",").map(String.init) }
    /// `PUGGLEDB_LIVE_DYNAMODB_CA`: the path of the run's CA certificate (PEM).
    static var caPath: String? { value("PUGGLEDB_LIVE_DYNAMODB_CA") }
    /// `PUGGLEDB_LIVE_DYNAMODB_IDENTITY`: the run's TLS identity (PKCS #12, password puggledb).
    static var identityPath: String? { value("PUGGLEDB_LIVE_DYNAMODB_IDENTITY") }
    /// `PUGGLEDB_LIVE_DYNAMODB_EVENTS`: the file the stand-in writes its events to while the run lasts.
    static var eventsPath: String? { value("PUGGLEDB_LIVE_DYNAMODB_EVENTS") }
    /// `PUGGLEDB_LIVE_DYNAMODB_DAX`: the DAX front's endpoint, once there is one.
    static var daxEndpoint: String? { value("PUGGLEDB_LIVE_DYNAMODB_DAX") }

    /// `PUGGLEDB_LIVE_DYNAMODB_TLS`: the stand-in's TLS listener, 127.0.0.1:P, which shows the run's identity for every
    /// AWS name it plays.
    static var tlsAddress: String? { value("PUGGLEDB_LIVE_DYNAMODB_TLS") }
    /// `PUGGLEDB_LIVE_DYNAMODB_PROXY`: its HTTPS proxy, 127.0.0.1:P, which tunnels `CONNECT <AWS name>:443` into the TLS
    /// listener and refuses every other name; `…_PROXY_USER` is the "user:password" it asks for, when it asks.
    static var proxyAddress: String? { value("PUGGLEDB_LIVE_DYNAMODB_PROXY") }
    static var proxyUser: String? { value("PUGGLEDB_LIVE_DYNAMODB_PROXY_USER") }

    /// `PUGGLEDB_LIVE_DYNAMODB_CONTROL` and `…_CONTROL_TOKEN`: the control endpoint and the token its requests carry in
    /// `X-PuggleDB-Control`.
    static var controlURL: String? { value("PUGGLEDB_LIVE_DYNAMODB_CONTROL") }
    static var controlToken: String? { value("PUGGLEDB_LIVE_DYNAMODB_CONTROL_TOKEN") }

    // MARK: Sign-in

    /// `PUGGLEDB_LIVE_DYNAMODB_ROLE_ARN`: the role any caller may assume, for up to 12 hours.
    static var roleARN: String? { value("PUGGLEDB_LIVE_DYNAMODB_ROLE_ARN") }
    /// `PUGGLEDB_LIVE_DYNAMODB_EXTERNAL_ROLE_ARN` and `…_EXTERNAL_ID`: the role that asks for an external ID, and the ID.
    static var externalRoleARN: String? { value("PUGGLEDB_LIVE_DYNAMODB_EXTERNAL_ROLE_ARN") }
    static var externalID: String? { value("PUGGLEDB_LIVE_DYNAMODB_EXTERNAL_ID") }
    /// `PUGGLEDB_LIVE_DYNAMODB_MFA_ROLE_ARN`, `…_MFA_SERIAL` and `…_MFA_SECRET`: the role that asks for MFA, the test
    /// user's device and its base32 TOTP secret (`DynamoDBStandInMFA.code(at:secret:)` makes its codes).
    static var mfaRoleARN: String? { value("PUGGLEDB_LIVE_DYNAMODB_MFA_ROLE_ARN") }
    static var mfaSerial: String? { value("PUGGLEDB_LIVE_DYNAMODB_MFA_SERIAL") }
    static var mfaSecret: String? { value("PUGGLEDB_LIVE_DYNAMODB_MFA_SECRET") }
    /// `PUGGLEDB_LIVE_DYNAMODB_CROSS_ACCOUNT_ROLE_ARN`: the second account's role, which the first account may assume.
    static var crossAccountRoleARN: String? { value("PUGGLEDB_LIVE_DYNAMODB_CROSS_ACCOUNT_ROLE_ARN") }
    /// `PUGGLEDB_LIVE_DYNAMODB_IDP`: the test identity providers (SAML, OpenID Connect, tenant-style), with the hook
    /// `/standin/token?kind=oidc|idc&user=` that hands a test an OpenID Connect ID token or an IAM Identity Center access
    /// token.
    static var identityProviderURL: String? { value("PUGGLEDB_LIVE_DYNAMODB_IDP") }
    /// `PUGGLEDB_LIVE_DYNAMODB_OIDC_ROLE_ARN` and `…_SAML_ROLE_ARN`: the roles federated sign-ins take on.
    static var oidcRoleARN: String? { value("PUGGLEDB_LIVE_DYNAMODB_OIDC_ROLE_ARN") }
    static var samlRoleARN: String? { value("PUGGLEDB_LIVE_DYNAMODB_SAML_ROLE_ARN") }
    /// `PUGGLEDB_LIVE_DYNAMODB_OIDC_ISSUER` and `…_OIDC_CLIENT_ID`: the OpenID Connect provider's issuer and the client
    /// PuggleDB signs in as.
    static var oidcIssuer: String? { value("PUGGLEDB_LIVE_DYNAMODB_OIDC_ISSUER") }
    static var oidcClientID: String? { value("PUGGLEDB_LIVE_DYNAMODB_OIDC_CLIENT_ID") }
    /// `PUGGLEDB_LIVE_DYNAMODB_SAML_LOGIN_URL`: the SAML provider's sign-in page.
    static var samlLoginURL: String? { value("PUGGLEDB_LIVE_DYNAMODB_SAML_LOGIN_URL") }
    /// `PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_ISSUER` and `…_IDENTITY_CENTER_REGION`: IAM Identity Center's issuer
    /// (start) URL and its region.
    static var identityCenterIssuer: String? { value("PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_ISSUER") }
    static var identityCenterRegion: String? { value("PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_REGION") }
    /// `PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_ROLE`: the permission set every account assigns.
    static var identityCenterRole: String? { value("PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_ROLE") }
    /// `PUGGLEDB_LIVE_DYNAMODB_S3_LOCATION`: s3://puggledb-test-data/puggledb/.
    static var s3Location: String? { value("PUGGLEDB_LIVE_DYNAMODB_S3_LOCATION") }

    /// The stand-in's sign-in services run.
    static var hasSignIn: Bool { isAvailable && roleARN != nil && identityProviderURL != nil }

    /// `PUGGLEDB_LIVE_DYNAMODB_STANDIN`: the stand-in's own description (its JSON line).
    static var standIn: DynamoDBStandInSummary? {
        guard let text = value("PUGGLEDB_LIVE_DYNAMODB_STANDIN"), let data = Data(base64Encoded: text) else { return nil }
        return try? JSONDecoder().decode(DynamoDBStandInSummary.self, from: data)
    }

    /// The stand-in runs: what most live suites need.
    static var isAvailable: Bool { awsURL != nil && credentials != nil }
    /// DynamoDB local runs.
    static var hasLocal: Bool { localURL != nil }

    /// The stand-in's events so far, oldest first; empty outside a run.
    static func events() -> [DynamoDBStandInEvent] {
        guard let path = eventsPath, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let object = DynamoDBStandInJSON(data: Data(line.utf8))?.object, let name = object["event"]?.string else { return nil }
            var fields: [String: DynamoDBStandInEvent.Value] = [:]
            for (key, value) in object where key != "event" {
                switch value {
                case .string(let text): fields[key] = .text(text)
                case .number(let text): fields[key] = Int(text).map(DynamoDBStandInEvent.Value.number) ?? .text(text)
                case .bool(let flag): fields[key] = .flag(flag)
                case .array(let values): fields[key] = .list(values.compactMap(\.string))
                default: fields[key] = .null
                }
            }
            return DynamoDBStandInEvent(name, fields)
        }
    }

    /// The stand-in's events once `done` holds for them (it writes them a moment after it answers), at most `seconds`.
    static func events(until done: ([DynamoDBStandInEvent]) -> Bool, seconds: Double = 5) async -> [DynamoDBStandInEvent] {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let events = events()
            if done(events) || Date() > deadline { return events }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A table name for this test run: "puggledb-<label>-<8 random characters>", so runs and tests never meet.
    static func tableName(_ label: String) -> String {
        "puggledb-\(label)-" + UUID().uuidString.prefix(8).lowercased()
    }

    // MARK: Tables

    /// Why a live helper couldn't do what it was asked.
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    /// Waits until `table` is ACTIVE, with every global secondary index ACTIVE, as DescribeTable through the front says
    /// with `credentials` (the account's test keys unless given) in `region` (the run's unless given); at most
    /// `seconds`, then throws.
    static func waitUntilActive(table: String, credentials: AWSCredentials? = nil, region: String? = nil, seconds: Double = 30) async throws {
        guard let url = awsURL, let keys = credentials ?? self.credentials else { throw Failure(description: "No stand-in runs.") }
        let deadline = Date().addingTimeInterval(seconds)
        var last = ""
        repeat {
            let reply = try await DynamoDBStandInTestSupport.send(url, "DescribeTable", ["TableName": .string(table)], credentials: keys,
                                                                  region: region ?? DynamoDBLive.region)
            let described = reply.json["Table"]
            if reply.status == 200, described?["TableStatus"]?.string == "ACTIVE",
               (described?["GlobalSecondaryIndexes"]?.array ?? []).allSatisfy({ $0["IndexStatus"]?.string == "ACTIVE" }) {
                return
            }
            last = reply.text
            try await Task.sleep(for: .milliseconds(100))
        } while Date() < deadline
        throw Failure(description: "\(table) wasn't ACTIVE after \(seconds) seconds: \(last)")
    }

    /// Waits until `table` is gone (DescribeTable says ResourceNotFoundException); at most `seconds`, then throws.
    static func waitUntilGone(table: String, credentials: AWSCredentials? = nil, region: String? = nil, seconds: Double = 30) async throws {
        guard let url = awsURL, let keys = credentials ?? self.credentials else { throw Failure(description: "No stand-in runs.") }
        let deadline = Date().addingTimeInterval(seconds)
        var last = ""
        repeat {
            let reply = try await DynamoDBStandInTestSupport.send(url, "DescribeTable", ["TableName": .string(table)], credentials: keys,
                                                                  region: region ?? DynamoDBLive.region)
            if reply.code == "ResourceNotFoundException" { return }
            last = reply.text
            try await Task.sleep(for: .milliseconds(100))
        } while Date() < deadline
        throw Failure(description: "\(table) was still there after \(seconds) seconds: \(last)")
    }

    /// Sends CreateTable with `body` through the front with `credentials` (the account's test keys unless given) in
    /// `region`, then waits until the table is ACTIVE; returns CreateTable's reply, and throws when it isn't a success.
    @discardableResult
    static func createTable(_ body: DynamoDBStandInJSON, credentials: AWSCredentials? = nil, region: String? = nil) async throws
        -> DynamoDBStandInTestSupport.Reply {
        guard let url = awsURL, let keys = credentials ?? self.credentials else { throw Failure(description: "No stand-in runs.") }
        guard let table = body["TableName"]?.string else { throw Failure(description: "CreateTable needs a TableName.") }
        let reply = try await DynamoDBStandInTestSupport.send(url, "CreateTable", body, credentials: keys, region: region ?? DynamoDBLive.region)
        guard reply.status == 200 else { throw Failure(description: "CreateTable \(table) failed: \(reply.text)") }
        try await waitUntilActive(table: table, credentials: keys, region: region)
        return reply
    }

    /// Makes an on-demand table for this run, "puggledb-<label>-…" keyed by the string `pk`, with `credentials` in
    /// `region`, waits until it's ACTIVE, and returns its name.
    static func makeTable(_ label: String, credentials: AWSCredentials? = nil, region: String? = nil) async throws -> String {
        let table = tableName(label)
        try await createTable([
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
        ], credentials: credentials, region: region)
        return table
    }

    /// Sends `METHOD /_puggledb/<command>` to the control endpoint with the run's token: "POST settle", "GET state".
    ///
    /// The run's stand-in is shared by every live suite, which run side by side, so a test names what it acts on:
    /// `tables` (its own tables), `accounts`, and for "POST expire" `accessKeys` (its own sessions' keys). Then
    /// settle, replicate, refresh-counts, faults and expire act only there (`DynamoDBStandInScope`); with nothing
    /// named they act on the whole run, which ends other suites' pending statuses and fault rules: don't.
    static func control(_ command: String, tables: [String] = [], accounts: [String] = [], accessKeys: [String] = [], body: Data? = nil) async throws
        -> DynamoDBStandInTestSupport.Reply {
        guard let base = controlURL, let token = controlToken else { throw Failure(description: "No stand-in runs.") }
        let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, var components = URLComponents(string: base + "/" + parts[1]) else {
            throw Failure(description: "“\(command)” isn't a command.")
        }
        let items = tables.map { URLQueryItem(name: "table", value: $0) } + accounts.map { URLQueryItem(name: "account", value: $0) }
            + accessKeys.map { URLQueryItem(name: "accessKeyId", value: $0) }
        components.queryItems = items.isEmpty ? nil : items
        guard let url = components.url else { throw Failure(description: "“\(command)” isn't a command.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = parts[0]
        request.setValue(token, forHTTPHeaderField: "X-PuggleDB-Control")
        request.httpBody = body
        return try await DynamoDBStandInTestSupport.transfer(request)
    }

    /// Starts a stand-in of the test's own over the run's DynamoDB local, configured by `configure`; nil outside a run.
    static func startStandIn(_ configure: (inout DynamoDBStandInConfiguration) -> Void = { _ in }) async throws -> DynamoDBStandIn? {
        guard let localURL else { return nil }
        var configuration = DynamoDBStandInConfiguration(localURL: localURL, identity: identityPath.map { .init(pkcs12Path: $0) })
        configure(&configuration)
        return try await DynamoDBStandIn.start(configuration: configuration)
    }
}

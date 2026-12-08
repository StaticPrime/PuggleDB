#if DEBUG
import Foundation
import os
import PuggleDBKit

/// A made-up Amazon DynamoDB account in us-west-2, for the self-test and sample DynamoDB windows
/// (`-DBWindowKind dynamodb -DBConnect 1`). It answers at the wire, where AWS would: the Kit's connector sends it each
/// signed request (`SampleDynamoDBExchange`, the connector's `DynamoDBExchange`), so every Kit code path above the HTTP
/// exchange runs on it as it would on AWS.
///
/// `answer(service:target:body:)` asks each area in turn (`<area>Answer`, in `SampleDynamoDB+<Area>.swift`); the first
/// answer that isn't nil is DynamoDB's. Then come the base answers here (ListTables and DescribeTable), then
/// UnknownOperationException. An answer is the reply's JSON body; one with a `__type` is an error, sent with the HTTP
/// status DynamoDB gives it (`status(of:)`). Each area keeps what it needs in `SampleDynamoDBState` (the tables and their
/// items, and `areaState`).
///
/// A connection to `unreachableEndpoint` can't be reached; `account.expireCredentials()` makes every request fail as
/// expired credentials do until the connection signs in again.
nonisolated enum SampleDynamoDB {
    /// The made-up account's region and ID.
    static let region = "us-west-2"
    static let accountID = "123456789012"
    /// The made-up access key the sample connections sign with.
    static let accessKeyID = "AKIAIOSFODNN7EXAMPLE"
    static let secretAccessKey = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
    /// The endpoint a connection can't reach.
    static let unreachableHost = "unreachable.example"
    /// DynamoDB local's address in a live run (`PUGGLEDB_LIVE_DYNAMODB_LOCAL`, as the README's Tests set it):
    /// the made-up account's connector passes a DynamoDB local connection to this address on to the network. Nil outside
    /// a live run.
    static var liveLocalEndpoint: String? {
        ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_DYNAMODB_LOCAL"].flatMap { $0.isEmpty ? nil : $0 }
    }

    static let unreachableMessage = "Couldn’t reach \(unreachableHost):8000: the server couldn’t be reached."

    static var connector: any DynamoDBConnecting { SampleDynamoDBConnector() }

    /// The made-up account's tables, and what was sent to it.
    static let account = SampleDynamoDBAccount()

    /// A connection to the made-up account in us-west-2 (or, with `.local`, a made-up DynamoDB local), signing with the
    /// made-up access key (its secret is `secrets`).
    static func connection(_ name: String = "Pug Shop (DynamoDB)", deployment: DynamoDBDeployment = .aws, endpoint: String = "",
                           readOnly: Bool = false) -> SavedConnection {
        let keys: AWSKeySource = deployment == .local ? .localPlaceholder(accessKeyID: "pugshop") : .accessKey(accessKeyID: accessKeyID)
        return SavedConnection(dynamoDB: DynamoDBProfile(name: name, color: .orange, deployment: deployment, region: region,
                                                         endpointURL: deployment == .local && endpoint.isEmpty ? "http://localhost:8000" : endpoint,
                                                         aws: AWSConnectionSettings(keys: keys), isReadOnly: readOnly))
    }

    /// The secrets the sample connections are saved with.
    static var secrets: ConnectionSecrets {
        ConnectionSecrets(awsSecretAccessKey: secretAccessKey)
    }

    // MARK: Answering

    /// What an area answers with: the service the request went to, its `X-Amz-Target` ("DynamoDB_20120810.Query"), its
    /// JSON body, and the account's state, which it may change; nil for a request that isn't the area's.
    typealias AreaAnswer = (_ service: DynamoDBService, _ target: String, _ body: Data, _ state: inout SampleDynamoDBState) -> Data?

    /// The areas' answers, in the order they're asked.
    private static var areaAnswers: [AreaAnswer] {
        [connectAnswer, itemsAnswer, consoleAnswer, dataAnswer, tablesAnswer, opsAnswer, daxAnswer]
    }

    /// The reply to one signed request: its HTTP status, headers and body.
    static func answer(service: DynamoDBService, target: String, body: Data) -> (status: Int, headers: [String: String], body: Data) {
        let reply: Data = account.withState { state in
            state.sent.append(target)
            if state.expiresCredentials {
                return error("ExpiredTokenException", "The security token included in the request is expired")
            }
            for area in areaAnswers {
                if let reply = area(service, target, body, &state) { return reply }
            }
            return baseAnswer(service: service, target: target, body: body, state: &state)
                ?? coralError("UnknownOperationException", nil)
        }
        let headers = [
            "content-type": service.contentType,
            "x-amzn-requestid": UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased(),
            "x-amz-crc32": String(SampleDynamoDBCRC32.checksum(reply)),
        ]
        return (status(of: reply), headers, reply)
    }

    /// The HTTP status DynamoDB sends a reply with: 200, or for an error 400, 500 (InternalServerError) or 503
    /// (ServiceUnavailable, ThrottlingException from a control-plane service).
    static func status(of reply: Data) -> Int {
        guard let type = json(reply)["__type"] as? String else { return 200 }
        let code = type.split(separator: "#").last.map(String.init) ?? type
        switch code {
        case "InternalServerError", "InternalFailure": return 500
        case "ServiceUnavailable": return 503
        default: return 400
        }
    }

    // MARK: The base answers

    /// ListTables (by name, `Limit` at most 100, from `ExclusiveStartTableName`) and DescribeTable.
    private static func baseAnswer(service: DynamoDBService, target: String, body: Data, state: inout SampleDynamoDBState) -> Data? {
        guard service == .dynamoDB else { return nil }
        let request = json(body)
        switch operation(target) {
        case "ListTables":
            let limit = (request["Limit"] as? Int) ?? 100
            guard (1...100).contains(limit) else {
                return validation("1 validation error detected: Value '\(limit)' at 'limit' failed to satisfy constraint: Member must have value "
                    + (limit < 1 ? "greater than or equal to 1" : "less than or equal to 100"))
            }
            var names = state.tableNames
            if let start = request["ExclusiveStartTableName"] as? String { names = names.filter { $0 > start } }
            let page = Array(names.prefix(limit))
            var reply: [String: Any] = ["TableNames": page]
            if names.count > limit, let last = page.last { reply["LastEvaluatedTableName"] = last }
            return SampleDynamoDB.reply(reply)
        case "DescribeTable":
            guard let name = request["TableName"] as? String, let table = state.tables[name] else {
                return error("ResourceNotFoundException", "Requested resource not found: Table: \(request["TableName"] as? String ?? "") not found")
            }
            return SampleDynamoDB.reply(["Table": table.describe()])
        default:
            return nil
        }
    }

    // MARK: Helpers for every area's answers

    /// The operation a target names: "Query" for "DynamoDB_20120810.Query".
    static func operation(_ target: String) -> String {
        target.split(separator: ".").last.map(String.init) ?? target
    }

    /// A request's JSON body as a dictionary (empty when it isn't one).
    static func json(_ body: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }

    /// A reply's JSON body.
    static func reply(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    /// A DynamoDB error as DynamoDB writes it: `{"__type":"com.amazonaws.dynamodb.v20120810#Code","message":"…"}`.
    static func error(_ code: String, _ message: String) -> Data {
        reply(["__type": "com.amazonaws.dynamodb.v20120810#" + code, "message": message])
    }

    /// An error from AWS's front door rather than DynamoDB (an unknown operation, a bad signature):
    /// `{"__type":"com.amazon.coral.service#Code","Message":"…"}`.
    static func coralError(_ code: String, _ message: String?) -> Data {
        var object: [String: Any] = ["__type": "com.amazon.coral.service#" + code]
        if let message { object["Message"] = message }
        return reply(object)
    }

    /// A ValidationException.
    static func validation(_ message: String) -> Data {
        coralError("ValidationException", message)
    }

    /// A table's ARN in the made-up account.
    static func tableARN(_ table: String) -> String {
        "arn:aws:dynamodb:\(region):\(accountID):table/\(table)"
    }
}

// MARK: The account's state

/// What the made-up account holds: its tables (with their items), every request's target since the last `clearSent()`,
/// whether its credentials have expired, and what each area keeps.
nonisolated struct SampleDynamoDBState {
    /// The tables, by name.
    var tables: [String: SampleDynamoDBTable]
    /// Each request's `X-Amz-Target`, in order.
    var sent: [String] = []
    /// Every request fails with ExpiredTokenException until the connection signs in again.
    var expiresCredentials = false
    /// What an area keeps between requests, by keys starting with the area's name ("ops.metricsAsked").
    var areaState: [String: String] = [:]

    /// The tables' names in ListTables's order.
    var tableNames: [String] { tables.keys.sorted() }
}

/// One of the made-up account's tables: its description as DescribeTable gives it (without the counts, which follow the
/// items), and its items in DynamoDB JSON.
nonisolated struct SampleDynamoDBTable {
    var description: [String: Any]
    var items: [[String: Any]]

    var name: String { description["TableName"] as? String ?? "" }

    /// DescribeTable's `Table`: the description with ItemCount and TableSizeBytes (and each index's) from the items.
    func describe() -> [String: Any] {
        var table = description
        table["ItemCount"] = items.count
        table["TableSizeBytes"] = items.reduce(0) { $0 + SampleDynamoDBTable.size(of: $1) }
        for key in ["GlobalSecondaryIndexes", "LocalSecondaryIndexes"] {
            guard let indexes = table[key] as? [[String: Any]] else { continue }
            table[key] = indexes.map { index in
                var index = index
                let keyNames = (index["KeySchema"] as? [[String: Any]] ?? []).compactMap { $0["AttributeName"] as? String }
                let covered = items.filter { item in keyNames.allSatisfy { item[$0] != nil } }
                index["ItemCount"] = covered.count
                index["IndexSizeBytes"] = covered.reduce(0) { $0 + SampleDynamoDBTable.size(of: $1) }
                return index
            }
        }
        return table
    }

    /// About what DynamoDB counts for an item: its attributes' names and values, as JSON text.
    static func size(of item: [String: Any]) -> Int {
        (try? JSONSerialization.data(withJSONObject: item))?.count ?? 0
    }
}

/// The made-up account's state behind a lock: the exchange answers from any thread.
nonisolated final class SampleDynamoDBAccount: Sendable {
    private let state = OSAllocatedUnfairLock(uncheckedState: SampleDynamoDBAccount.initialState())

    /// Reads or changes the state.
    func withState<T>(_ body: (inout SampleDynamoDBState) -> T) -> T {
        state.withLockUnchecked(body)
    }

    /// The made-up tables again, as they were at first.
    func reset() {
        withState { $0 = Self.initialState() }
    }

    /// Each request's target since the last `clearSent()`.
    var sent: [String] { withState { $0.sent } }

    func clearSent() {
        withState { $0.sent = [] }
    }

    /// Every request fails as expired credentials do, until the connection signs in again.
    func expireCredentials() {
        withState { $0.expiresCredentials = true }
    }

    /// A table's items, in DynamoDB JSON.
    func items(of table: String) -> [[String: Any]] {
        withState { $0.tables[table]?.items ?? [] }
    }

    /// The account as it starts: `orders` (a partition and sort key, a global index on status and a local one on total),
    /// `customers` (provisioned capacity), `events` (a stream) and `products` (deletion protection, Standard-IA).
    static func initialState() -> SampleDynamoDBState {
        SampleDynamoDBState(tables: Dictionary(uniqueKeysWithValues: SampleDynamoDBTables.all.map { ($0.name, $0) }))
    }
}

/// What the Kit's connector sends its signed requests to in the self-test: the made-up account.
nonisolated struct SampleDynamoDBExchange: DynamoDBExchange {
    func answer(_ request: DynamoDBExchangeRequest) async throws -> DynamoDBExchangeReply {
        let reply = SampleDynamoDB.answer(service: request.service, target: request.target, body: request.body)
        return DynamoDBExchangeReply(status: reply.status, headers: reply.headers, body: reply.body)
    }
}

// MARK: Connecting

/// Connects to the made-up account (after a moment, as AWS would), through the Kit's connector with the made-up
/// exchange and sign-ins (`SampleDynamoDB.signInConnector`), signing in and asking the person as the app's own connector
/// does (`DynamoDBAppConnector.connect`: an MFA code, a role, the browser), unless the endpoint is `unreachableHost`.
/// Signing in again ends the made-up expiry.
nonisolated private struct SampleDynamoDBConnector: DynamoDBConnecting {
    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> DynamoDBSession {
        try await Task.sleep(for: .milliseconds(40))
        guard let profile = saved.dynamoDB else {
            throw DatabaseError.configuration(message: "“\(saved.displayName)” isn’t an Amazon DynamoDB connection.")
        }
        if let live = SampleDynamoDB.liveLocalEndpoint, profile.deployment == .local, profile.endpointURL == live {
            // The live run's DynamoDB local: reached over the network, as the app's own connector reaches it.
            return try await DynamoDBAppConnector.connect(saved, secrets: secrets, with: DynamoDBConnector())
        }
        if profile.effectiveEndpointURL?.host == SampleDynamoDB.unreachableHost {
            throw DatabaseError.connection(message: SampleDynamoDB.unreachableMessage)
        }
        SampleDynamoDB.account.withState { $0.expiresCredentials = false }
        return try await DynamoDBAppConnector.connect(saved, secrets: secrets, with: SampleDynamoDB.signInConnector())
    }
}

/// CRC32 (IEEE), as DynamoDB sends in `x-amz-crc32`.
nonisolated enum SampleDynamoDBCRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}
#endif

import AuroraStandIn
@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit

/// A small in-memory DynamoDB local for the protection and replication areas' own tests, so they run without Docker:
/// tables and items kept apart by the access key ID and region each request was signed with, as DynamoDB local keeps
/// them, with ddblocal ARNs. It plays only what those areas send it: CreateTable, DescribeTable, DeleteTable, ListTables,
/// UpdateTable (streams, provisioned throughput and index changes), DescribeTimeToLive, UpdateTimeToLive, PutItem (with `attribute_not_exists`
/// conditions), DeleteItem, GetItem, BatchWriteItem and Scan, which it pages two items at a time so callers must follow
/// LastEvaluatedKey, and PartiQL's `INSERT INTO "T" VALUE ?` (the item as an M parameter) and `DELETE FROM "T" WHERE …`
/// (the key's values as parameters, in key schema order) by ExecuteStatement, BatchExecuteStatement and
/// ExecuteTransaction. Asked for ConsumedCapacity INDEXES, it reports a unit for each read or write of the table and of
/// each global secondary index a write touches. A table with a stream keeps a record of every put and delete, read with
/// DescribeStream (one shard), GetShardIterator and GetRecords.
final class DynamoDBStandInMiniLocal: Sendable {
    /// One request it got: the target, the key ID and region it was signed with, and the body.
    struct Received: Sendable {
        var target: String
        var accessKeyID: String
        var region: String
        var body: DynamoDBStandInJSON

        var operation: String { String(target.split(separator: ".").last ?? "") }
    }

    /// One table: its description and its items in the order they were first written.
    struct Table: Sendable {
        var description: [String: DynamoDBStandInJSON]
        var items: [(key: String, item: DynamoDBStandInJSON)] = []
        /// The stream's records, oldest first, when the table has a stream.
        var records: [DynamoDBStandInJSON] = []

        var hasStream: Bool { description["StreamSpecification"]?["StreamEnabled"]?.bool == true }

        var keyNames: [String] { DynamoDBStandInTableSnapshot.keyNames(of: .object(description)) }

        /// An item's key as text, for finding it again.
        func keyText(of item: DynamoDBStandInJSON) -> String {
            DynamoDBStandInJSON.object(Dictionary(uniqueKeysWithValues: keyNames.compactMap { name in item[name].map { (name, $0) } })).text
        }
    }

    /// Tables by partition ("P123456789012 us-east-1") and name.
    private let tables: LockedValue<[String: [String: Table]]>
    private let log: LockedValue<[Received]>
    let server: StandInHTTPServer

    var url: String { "http://127.0.0.1:\(server.port)" }
    /// Every request but the stand-in's readiness checks, in order.
    var received: [Received] { log.value.filter { $0.accessKeyID != DynamoDBStandInLocalLink.scratchAccessKeyID } }

    private init(server: StandInHTTPServer, tables: LockedValue<[String: [String: Table]]>, log: LockedValue<[Received]>) {
        self.server = server
        self.tables = tables
        self.log = log
    }

    static func start() async throws -> DynamoDBStandInMiniLocal {
        let tables = LockedValue<[String: [String: Table]]>([:])
        let log = LockedValue<[Received]>([])
        let server = try await StandInHTTPServer.start(label: "mini-dynamodb-local") { request in
            let target = request.header("X-Amz-Target") ?? ""
            let scope = (request.header("Authorization") ?? "").components(separatedBy: "Credential=").last?.split(separator: "/") ?? []
            let received = Received(target: target, accessKeyID: scope.first.map(String.init) ?? "", region: scope.count > 2 ? String(scope[2]) : "",
                                    body: DynamoDBStandInJSON(data: request.body) ?? .null)
            log.withLock { $0.append(received) }
            let (status, body) = tables.withLock { all in
                var partition = all[received.accessKeyID + " " + received.region] ?? [:]
                let answer = Self.answer(received, tables: &partition)
                all[received.accessKeyID + " " + received.region] = partition
                return answer
            }
            return StandInHTTPServer.Response(status: status, headers: [("Content-Type", "application/x-amz-json-1.0")], body: body.data)
        }
        return DynamoDBStandInMiniLocal(server: server, tables: tables, log: log)
    }

    /// The items of `table` in `account`'s partition for `region`, in the order they were first written.
    func items(_ table: String, account: String = "123456789012", region: String = "us-east-1") -> [DynamoDBStandInJSON] {
        tables.value["P\(account) \(region)"]?[table]?.items.map(\.item) ?? []
    }

    /// Removes an item as DynamoDB local's Time to Live does, without a request.
    func expire(_ key: DynamoDBStandInJSON, from table: String, account: String = "123456789012", region: String = "us-east-1") {
        tables.withLock { all in
            guard let found = all["P\(account) \(region)"]?[table] else { return }
            let text = found.keyText(of: key)
            all["P\(account) \(region)"]?[table]?.items.removeAll { $0.key == text }
        }
    }

    /// Whether `account`'s partition for `region` has `table`.
    func hasTable(_ table: String, account: String = "123456789012", region: String = "us-east-1") -> Bool {
        tables.value["P\(account) \(region)"]?[table] != nil
    }

    static func error(_ code: String, _ message: String) -> (Int, DynamoDBStandInJSON) {
        (400, ["__type": .string("com.amazonaws.dynamodb.v20120810#" + code), "Message": .string(message)])
    }

    /// The reply to one request.
    private static func answer(_ request: Received, tables: inout [String: Table]) -> (Int, DynamoDBStandInJSON) {
        let body = request.body
        let name = body["TableName"]?.string ?? ""
        let missing = error("ResourceNotFoundException", "Cannot do operations on a non-existent table")
        if let answer = stream(request, tables: &tables) { return answer }
        switch request.operation {
        case "ListTables":
            return (200, ["TableNames": .array(tables.keys.sorted().map(DynamoDBStandInJSON.string))])
        case "CreateTable":
            guard tables[name] == nil else { return error("ResourceInUseException", "Cannot create preexisting table") }
            let billing = body["BillingMode"]?.string ?? "PROVISIONED"
            var description: [String: DynamoDBStandInJSON] = [
                "TableName": .string(name), "TableArn": .string("arn:aws:dynamodb:ddblocal:000000000000:table/" + name), "TableStatus": "ACTIVE",
                "KeySchema": body["KeySchema"] ?? [], "AttributeDefinitions": body["AttributeDefinitions"] ?? [],
                "BillingModeSummary": ["BillingMode": .string(billing)], "CreationDateTime": 1_765_000_000,
                "ProvisionedThroughput": ["ReadCapacityUnits": body["ProvisionedThroughput"]?["ReadCapacityUnits"] ?? 0,
                                          "WriteCapacityUnits": body["ProvisionedThroughput"]?["WriteCapacityUnits"] ?? 0, "NumberOfDecreasesToday": 0],
            ]
            for member in ["LocalSecondaryIndexes", "GlobalSecondaryIndexes"] {
                guard let indexes = body[member]?.array else { continue }
                description[member] = .array(indexes.map { index in
                    var entry = index.object ?? [:]
                    entry["IndexArn"] = .string("arn:aws:dynamodb:ddblocal:000000000000:table/\(name)/index/" + (index["IndexName"]?.string ?? ""))
                    if member == "GlobalSecondaryIndexes" { entry["IndexStatus"] = "ACTIVE" }
                    return .object(entry)
                })
            }
            if let onDemand = body["OnDemandThroughput"] { description["OnDemandThroughput"] = onDemand }
            if let stream = body["StreamSpecification"], stream["StreamEnabled"]?.bool == true {
                description["StreamSpecification"] = stream
                description["LatestStreamArn"] = .string("arn:aws:dynamodb:ddblocal:000000000000:table/\(name)/stream/2026-12-07T00:00:00.000")
            }
            tables[name] = Table(description: description)
            return (200, ["TableDescription": .object(description)])
        case "DescribeTable":
            guard let table = tables[name] else { return missing }
            var description = table.description
            description["ItemCount"] = .number(String(table.items.count))
            return (200, ["Table": .object(description)])
        case "DeleteTable":
            guard let table = tables.removeValue(forKey: name) else { return missing }
            return (200, ["TableDescription": .object(table.description)])
        case "DescribeTimeToLive":
            guard let table = tables[name] else { return missing }
            return (200, ["TimeToLiveDescription": table.description["TimeToLiveDescription"] ?? ["TimeToLiveStatus": "DISABLED"]])
        case "UpdateTimeToLive":
            guard tables[name] != nil, let specification = body["TimeToLiveSpecification"] else { return missing }
            let enabled = specification["Enabled"]?.bool == true
            tables[name]?.description["TimeToLiveDescription"] = ["TimeToLiveStatus": enabled ? "ENABLED" : "DISABLED",
                                                                  "AttributeName": specification["AttributeName"] ?? ""]
            return (200, ["TimeToLiveSpecification": specification])
        case "UpdateTable":
            guard tables[name] != nil else { return missing }
            if let stream = body["StreamSpecification"] {
                tables[name]?.description["StreamSpecification"] = stream
                if stream["StreamEnabled"]?.bool == true, tables[name]?.description["LatestStreamArn"] == nil {
                    tables[name]?.description["LatestStreamArn"] = .string("arn:aws:dynamodb:ddblocal:000000000000:table/\(name)/stream/2026-12-07T00:00:00.000")
                }
            }
            for (member, value) in body["ProvisionedThroughput"]?.object ?? [:] {
                tables[name]?.description["ProvisionedThroughput"]?[member] = value
            }
            if let billing = body["BillingMode"]?.string { tables[name]?.description["BillingModeSummary"] = ["BillingMode": .string(billing)] }
            for definition in body["AttributeDefinitions"]?.array ?? [] {
                var definitions = tables[name]?.description["AttributeDefinitions"]?.array ?? []
                if !definitions.contains(where: { $0["AttributeName"] == definition["AttributeName"] }) { definitions.append(definition) }
                tables[name]?.description["AttributeDefinitions"] = .array(definitions)
            }
            for update in body["GlobalSecondaryIndexUpdates"]?.array ?? [] {
                var current = tables[name]?.description["GlobalSecondaryIndexes"]?.array ?? []
                if var created = update["Create"]?.object, let index = created["IndexName"]?.string {
                    created["IndexArn"] = .string("arn:aws:dynamodb:ddblocal:000000000000:table/\(name)/index/" + index)
                    created["IndexStatus"] = "ACTIVE"
                    current.append(.object(created))
                    tables[name]?.description["GlobalSecondaryIndexes"] = .array(current)
                }
                if let index = update["Delete"]?["IndexName"]?.string {
                    current.removeAll { $0["IndexName"]?.string == index }
                    tables[name]?.description["GlobalSecondaryIndexes"] = current.isEmpty ? nil : .array(current)
                }
                guard let index = update["Update"]?["IndexName"]?.string, let throughput = update["Update"]?["ProvisionedThroughput"],
                      var indexes = tables[name]?.description["GlobalSecondaryIndexes"]?.array,
                      let position = indexes.firstIndex(where: { $0["IndexName"]?.string == index }) else { continue }
                indexes[position]["ProvisionedThroughput"] = throughput
                tables[name]?.description["GlobalSecondaryIndexes"] = .array(indexes)
            }
            return (200, ["TableDescription": .object(tables[name]?.description ?? [:])])
        case "PutItem":
            guard let table = tables[name], let item = body["Item"] else { return missing }
            if body["ConditionExpression"]?.string?.hasPrefix("attribute_not_exists") == true,
               table.items.contains(where: { $0.key == table.keyText(of: item) }) {
                return error("ConditionalCheckFailedException", "The conditional request failed")
            }
            put(item, in: name, tables: &tables)
            return (200, capacity(body, table: table, write: true))
        case "GetItem":
            guard let table = tables[name], let key = body["Key"] else { return missing }
            let text = table.keyText(of: key)
            var reply = capacity(body, table: table, write: false)
            if let found = table.items.first(where: { $0.key == text }) { reply["Item"] = found.item }
            return (200, reply)
        case "DeleteItem":
            guard let table = tables[name], let key = body["Key"] else { return missing }
            delete(key, in: name, tables: &tables)
            return (200, capacity(body, table: table, write: true))
        case "BatchWriteItem":
            for (table, writes) in body["RequestItems"]?.object ?? [:] {
                guard tables[table] != nil else { return missing }
                for write in writes.array ?? [] {
                    if let item = write["PutRequest"]?["Item"] { put(item, in: table, tables: &tables) }
                    if let key = write["DeleteRequest"]?["Key"] { delete(key, in: table, tables: &tables) }
                }
            }
            return (200, ["UnprocessedItems": [:]])
        case "Scan":
            guard let table = tables[name] else { return missing }
            var start = 0
            if let after = body["ExclusiveStartKey"] {
                let text = table.keyText(of: after)
                start = (table.items.firstIndex { $0.key == text } ?? -1) + 1
            }
            let page = Array(table.items.dropFirst(start).prefix(2))
            var reply: [String: DynamoDBStandInJSON] = ["Items": .array(page.map(\.item)), "Count": .number(String(page.count))]
            reply.merge(capacity(body, table: table, write: false).object ?? [:]) { first, _ in first }
            if start + page.count < table.items.count, let last = page.last {
                reply["LastEvaluatedKey"] = DynamoDBStandInJSON(data: Data(last.key.utf8))
            }
            return (200, .object(reply))
        case "ExecuteStatement":
            return partiQL(body["Statement"]?.string ?? "", parameters: body["Parameters"]?.array ?? [], tables: &tables)
        case "BatchExecuteStatement":
            let responses = (body["Statements"]?.array ?? []).map { statement -> DynamoDBStandInJSON in
                let (status, reply) = partiQL(statement["Statement"]?.string ?? "", parameters: statement["Parameters"]?.array ?? [], tables: &tables)
                return status == 200 ? [:] : ["Error": ["Code": reply["__type"] ?? "", "Message": reply["Message"] ?? ""]]
            }
            return (200, ["Responses": .array(responses)])
        case "ExecuteTransaction":
            for statement in body["TransactStatements"]?.array ?? [] {
                let (status, reply) = partiQL(statement["Statement"]?.string ?? "", parameters: statement["Parameters"]?.array ?? [], tables: &tables)
                if status != 200 { return (status, reply) }
            }
            return (200, [:])
        default:
            return error("UnknownOperationException", "An unknown operation was requested.")
        }
    }

    /// One PartiQL statement: an INSERT of the item an M parameter holds, or a DELETE of the key the parameters give.
    private static func partiQL(_ statement: String, parameters: [DynamoDBStandInJSON], tables: inout [String: Table]) -> (Int, DynamoDBStandInJSON) {
        guard let name = DynamoDBStandInCapacity.statementTarget(statement)?.table, let table = tables[name] else {
            return error("ResourceNotFoundException", "Requested resource not found")
        }
        let words = statement.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if words.hasPrefix("INSERT"), let item = parameters.first?["M"] {
            put(item, in: name, tables: &tables)
            return (200, [:])
        }
        if words.hasPrefix("DELETE"), parameters.count == table.keyNames.count {
            delete(.object(Dictionary(uniqueKeysWithValues: zip(table.keyNames, parameters))), in: name, tables: &tables)
            return (200, [:])
        }
        if words.hasPrefix("SELECT") { return (200, ["Items": .array(table.items.map(\.item))]) }
        return error("ValidationException", "The mini DynamoDB local plays only INSERT … VALUE ?, DELETE … WHERE with parameters, and SELECT")
    }

    /// The ConsumedCapacity of one read (half a unit) or write (a unit for the table and each global secondary index),
    /// when the request asked for INDEXES.
    private static func capacity(_ body: DynamoDBStandInJSON, table: Table, write: Bool) -> DynamoDBStandInJSON {
        guard body["ReturnConsumedCapacity"]?.string == "INDEXES" else { return [:] }
        let unit = write ? 1.0 : 0.5
        let side = write ? "WriteCapacityUnits" : "ReadCapacityUnits"
        let indexes = write ? (table.description["GlobalSecondaryIndexes"]?.array ?? []).compactMap { $0["IndexName"]?.string } : []
        var shares: [String: DynamoDBStandInJSON] = [:]
        for index in indexes {
            shares[index] = ["CapacityUnits": .number(String(unit)), side: .number(String(unit))]
        }
        var consumed: [String: DynamoDBStandInJSON] = [
            "TableName": table.description["TableName"] ?? "", "CapacityUnits": .number(String(unit * Double(1 + indexes.count))),
            "Table": ["CapacityUnits": .number(String(unit)), side: .number(String(unit))],
        ]
        if !shares.isEmpty { consumed["GlobalSecondaryIndexes"] = .object(shares) }
        return ["ConsumedCapacity": .object(consumed)]
    }

    private static func put(_ item: DynamoDBStandInJSON, in name: String, tables: inout [String: Table]) {
        guard let table = tables[name] else { return }
        let text = table.keyText(of: item)
        let old = table.items.first { $0.key == text }?.item
        if let index = table.items.firstIndex(where: { $0.key == text }) {
            tables[name]?.items[index].item = item
        } else {
            tables[name]?.items.append((text, item))
        }
        record(old == nil ? "INSERT" : "MODIFY", key: text, new: item, old: old, in: name, tables: &tables)
    }

    /// Deletes the item with `key` from `name`, recording it in the stream.
    private static func delete(_ key: DynamoDBStandInJSON, in name: String, tables: inout [String: Table]) {
        guard let table = tables[name] else { return }
        let text = table.keyText(of: key)
        guard let old = table.items.first(where: { $0.key == text })?.item else { return }
        tables[name]?.items.removeAll { $0.key == text }
        record("REMOVE", key: text, new: nil, old: old, in: name, tables: &tables)
    }

    /// The next sequence number, shared by every table, as DynamoDB local's are.
    private static let sequence = LockedValue(0)

    /// Adds a stream record of a change to `name`, when it has a stream.
    private static func record(_ event: String, key: String, new: DynamoDBStandInJSON?, old: DynamoDBStandInJSON?, in name: String,
                               tables: inout [String: Table]) {
        guard tables[name]?.hasStream == true else { return }
        let number = sequence.withLock { value -> Int in
            value += 1
            return value
        }
        var data: [String: DynamoDBStandInJSON] = ["Keys": DynamoDBStandInJSON(data: Data(key.utf8)) ?? [:],
                                                    "SequenceNumber": .string(String(format: "%021d", number)),
                                                    "ApproximateCreationDateTime": .number(String(Int(Date().timeIntervalSince1970))),
                                                    "StreamViewType": "NEW_AND_OLD_IMAGES", "SizeBytes": 10]
        data["NewImage"] = new
        data["OldImage"] = old
        tables[name]?.records.append(["eventID": .string(UUID().uuidString), "eventName": .string(event), "eventVersion": "1.1",
                                      "eventSource": "aws:dynamodb", "awsRegion": "ddblocal", "dynamodb": .object(data)])
    }

    /// The stream operations: one shard per table, an iterator of the stream's ARN and the next record's place.
    private static func stream(_ request: Received, tables: inout [String: Table]) -> (Int, DynamoDBStandInJSON)? {
        let body = request.body
        func table(ofARN arn: String?) -> String? {
            guard let arn, let match = arn.firstMatch(of: /table\/([^\/]+)\/stream\//) else { return nil }
            return String(match.output.1)
        }
        let shard = "shardId-00000001765000000000-00000001"
        switch request.operation {
        case "DescribeStream":
            guard let name = table(ofARN: body["StreamArn"]?.string), tables[name] != nil else {
                return error("ResourceNotFoundException", "Requested resource not found: Stream not found")
            }
            return (200, ["StreamDescription": ["StreamArn": body["StreamArn"] ?? "", "StreamStatus": "ENABLED", "TableName": .string(name),
                                                "Shards": [["ShardId": .string(shard), "SequenceNumberRange": ["StartingSequenceNumber": "000000000000000000001"]]]]])
        case "GetShardIterator":
            guard let arn = body["StreamArn"]?.string, let name = table(ofARN: arn), let records = tables[name]?.records else {
                return error("ResourceNotFoundException", "Requested resource not found: Stream not found")
            }
            var place = 0
            if body["ShardIteratorType"]?.string == "AFTER_SEQUENCE_NUMBER", let after = body["SequenceNumber"]?.string {
                place = (records.firstIndex { $0["dynamodb"]?["SequenceNumber"]?.string == after } ?? -1) + 1
            } else if body["ShardIteratorType"]?.string == "LATEST" {
                place = records.count
            }
            return (200, ["ShardIterator": .string("\(arn)|\(place)")])
        case "GetRecords":
            guard let iterator = body["ShardIterator"]?.string, let bar = iterator.lastIndex(of: "|"),
                  let place = Int(iterator[iterator.index(after: bar)...]), let name = table(ofARN: String(iterator[..<bar])),
                  let records = tables[name]?.records else {
                return error("ValidationException", "Invalid ShardIterator")
            }
            let page = Array(records.dropFirst(place).prefix(body["Limit"]?.int ?? 1000))
            return (200, ["Records": .array(page), "NextShardIterator": .string("\(iterator[..<bar])|\(place + page.count)")])
        default:
            return nil
        }
    }
}

/// Starting a stand-in over the mini DynamoDB local, and a clock tests move by hand.
enum DynamoDBStandInProtectionTestSupport {
    typealias Support = DynamoDBStandInTestSupport

    /// A clock that stays where a test puts it.
    final class TestClock: Sendable {
        private let date: LockedValue<Date>

        init(_ start: Date = Date(timeIntervalSince1970: 1_765_100_000)) {
            date = LockedValue(start)
        }

        var now: Date { date.value }

        func advance(_ seconds: Double) {
            date.withLock { $0 = $0.addingTimeInterval(seconds) }
        }
    }

    /// Runs `body` with a stand-in over a fresh mini DynamoDB local, its protection area on `clock` and its configuration
    /// as `configure` leaves it; stops both after.
    static func withStandIn<T: Sendable>(clock: TestClock = TestClock(), configure: (inout DynamoDBStandInConfiguration) -> Void = { _ in },
                                         _ body: (DynamoDBStandIn, DynamoDBStandInMiniLocal) async throws -> T) async throws -> T {
        let local = try await DynamoDBStandInMiniLocal.start()
        defer { local.server.stop() }
        var configuration = DynamoDBStandInConfiguration(localURL: local.url)
        configure(&configuration)
        let standIn = try await DynamoDBStandIn.start(configuration: configuration, localTimeout: .seconds(5))
        standIn.front.protection.setClock { clock.now }
        standIn.front.replication.setClock { clock.now }
        standIn.front.registry.setClock { clock.now }
        do {
            let result = try await body(standIn, local)
            await standIn.stop()
            return result
        } catch {
            await standIn.stop()
            throw error
        }
    }

    /// Sends `operation` with `body` to the stand-in, signed with the first account's keys for `region`.
    static func send(_ standIn: DynamoDBStandIn, _ operation: String, _ body: DynamoDBStandInJSON = [:], region: String = "us-east-1",
                     credentials: AWSCredentials = Support.keys) async throws -> Support.Reply {
        try await Support.send(standIn.awsURL, operation, body, credentials: credentials, region: region)
    }

    /// Makes "Music" (pk Artist S, sk SongTitle S, the GSI GenreIndex and, unless `localIndexes` is false, the LSI
    /// ByYear) through the stand-in with `count` items, and returns the items as written.
    @discardableResult
    static func makeMusic(_ standIn: DynamoDBStandIn, name: String = "Music", count: Int = 5, region: String = "us-east-1",
                          billing: String = "PAY_PER_REQUEST", localIndexes: Bool = true) async throws -> [DynamoDBStandInJSON] {
        var create: [String: DynamoDBStandInJSON] = [
            "TableName": .string(name), "BillingMode": .string(billing),
            "AttributeDefinitions": [["AttributeName": "Artist", "AttributeType": "S"], ["AttributeName": "SongTitle", "AttributeType": "S"],
                                     ["AttributeName": "Genre", "AttributeType": "S"], ["AttributeName": "Year", "AttributeType": "N"]],
            "KeySchema": [["AttributeName": "Artist", "KeyType": "HASH"], ["AttributeName": "SongTitle", "KeyType": "RANGE"]],
            "GlobalSecondaryIndexes": [["IndexName": "GenreIndex", "KeySchema": [["AttributeName": "Genre", "KeyType": "HASH"]],
                                        "Projection": ["ProjectionType": "ALL"]]],
            "LocalSecondaryIndexes": [["IndexName": "ByYear", "KeySchema": [["AttributeName": "Artist", "KeyType": "HASH"],
                                                                            ["AttributeName": "Year", "KeyType": "RANGE"]],
                                       "Projection": ["ProjectionType": "KEYS_ONLY"]]],
        ]
        if !localIndexes { create["LocalSecondaryIndexes"] = nil }
        if billing == "PROVISIONED" {
            create["ProvisionedThroughput"] = ["ReadCapacityUnits": 5, "WriteCapacityUnits": 4]
            create["GlobalSecondaryIndexes"] = [["IndexName": "GenreIndex", "KeySchema": [["AttributeName": "Genre", "KeyType": "HASH"]],
                                                 "Projection": ["ProjectionType": "ALL"],
                                                 "ProvisionedThroughput": ["ReadCapacityUnits": 3, "WriteCapacityUnits": 2]]]
        }
        let created = try await send(standIn, "CreateTable", .object(create), region: region)
        precondition(created.status == 200, created.text)
        var items: [DynamoDBStandInJSON] = []
        for index in 0..<count {
            let item: DynamoDBStandInJSON = ["Artist": .object(["S": .string("Artist \(index % 2)")]), "SongTitle": .object(["S": .string("Song \(index)")]),
                                             "Genre": ["S": "Jazz"], "Year": .object(["N": .string("19\(60 + index)")]),
                                             "Plays": ["N": "12345678901234567890123456789012345678"], "Cover": ["B": "AAEC"],
                                             "Tags": ["SS": ["a", "b"]]]
            let put = try await send(standIn, "PutItem", ["TableName": .string(name), "Item": item], region: region)
            precondition(put.status == 200, put.text)
            items.append(item)
        }
        return items
    }
}

extension DynamoDBStandInJSON {
    /// A number as a Double: a time in seconds since 1970, as DynamoDB's JSON 1.0 writes it.
    var double: Double? {
        if case .number(let text) = self { return Double(text) }
        return nil
    }
}

@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// The statuses the stand-in plays over DynamoDB local's instant ones, and the errors it gives for DynamoDB local's own
/// failures, against a fake DynamoDB local that keeps one table's description, on a clock the test moves.
@Suite("DynamoDB stand-in table statuses")
struct DynamoDBStandInTableStatusTests {
    typealias Support = DynamoDBStandInTestSupport

    /// A fake DynamoDB local that keeps tables' descriptions (made, changed, deleted at once, as DynamoDB local does)
    /// and counts the items put in each.
    final class Tables: Sendable {
        let tables = LockedValue<[String: [String: DynamoDBStandInJSON]]>([:])
        let made = LockedValue(0)

        func answer(_ target: String, _ body: DynamoDBStandInJSON) -> (Int, String) {
            let operation = String(target.split(separator: ".").last ?? "")
            let name = body["TableName"]?.string ?? body["RequestItems"]?.object?.keys.first ?? ""
            let notFound = (400, #"{"__type":"com.amazonaws.dynamodb.v20120810#ResourceNotFoundException","Message":"Cannot do operations on a non-existent table"}"#)
            return tables.withLock { tables in
                switch operation {
                case "CreateTable":
                    if tables[name] != nil {
                        return (400, #"{"__type":"com.amazonaws.dynamodb.v20120810#ResourceInUseException","Message":"Cannot create preexisting table"}"#)
                    }
                    let count = made.withLock { made in
                        made += 1
                        return made
                    }
                    var table: [String: DynamoDBStandInJSON] = [
                        "TableName": .string(name), "TableStatus": "ACTIVE", "CreationDateTime": .number("17650000\(count).5"),
                        "TableArn": .string("arn:aws:dynamodb:ddblocal:000000000000:table/" + name), "ItemCount": 0, "TableSizeBytes": 0,
                    ]
                    if let indexes = body["GlobalSecondaryIndexes"]?.array {
                        table["GlobalSecondaryIndexes"] = .array(indexes.map { index in
                            ["IndexName": index["IndexName"] ?? .null, "IndexStatus": "ACTIVE", "ItemCount": 0, "IndexSizeBytes": 0]
                        })
                    }
                    tables[name] = table
                    return (200, DynamoDBStandInJSON.object(["TableDescription": .object(table)]).text)
                case "DescribeTable":
                    guard let table = tables[name] else { return notFound }
                    return (200, DynamoDBStandInJSON.object(["Table": .object(table)]).text)
                case "UpdateTable":
                    guard var table = tables[name] else { return notFound }
                    var indexes = table["GlobalSecondaryIndexes"]?.array ?? []
                    for update in body["GlobalSecondaryIndexUpdates"]?.array ?? [] {
                        if let created = update["Create"]?["IndexName"] {
                            indexes.append(["IndexName": created, "IndexStatus": "ACTIVE", "ItemCount": 0, "IndexSizeBytes": 0])
                        }
                        if let deleted = update["Delete"]?["IndexName"] { indexes.removeAll { $0["IndexName"] == deleted } }
                    }
                    table["GlobalSecondaryIndexes"] = .array(indexes)
                    tables[name] = table
                    return (200, DynamoDBStandInJSON.object(["TableDescription": .object(table)]).text)
                case "DeleteTable":
                    guard let table = tables.removeValue(forKey: name) else { return notFound }
                    return (200, DynamoDBStandInJSON.object(["TableDescription": .object(table)]).text)
                case "PutItem":
                    guard tables[name] != nil else { return notFound }
                    let count = (tables[name]?["ItemCount"]?.int ?? 0) + 1
                    tables[name]?["ItemCount"] = .number(String(count))
                    tables[name]?["TableSizeBytes"] = .number(String(count * 10))
                    return (200, "{}")
                default:
                    return (200, "{}")
                }
            }
        }
    }

    /// Runs `body` with a stand-in over a fake DynamoDB local that keeps tables, its registry on a clock that moves only
    /// when the test says, and the timings `configure` sets.
    static func withTables(_ configure: @escaping (inout DynamoDBStandInConfiguration) -> Void,
                           _ body: (DynamoDBStandIn, Support.FakeLocal, LockedValue<Date>) async throws -> Void) async throws {
        let tables = Tables()
        let clock = LockedValue(Date(timeIntervalSince1970: 1_765_000_000))
        try await Support.withFront(configure, answer: { tables.answer($0, $1) }) { standIn, local in
            standIn.front.registry.setClock { clock.value }
            try await body(standIn, local, clock)
        }
    }

    static func send(_ standIn: DynamoDBStandIn, _ operation: String, _ body: DynamoDBStandInJSON = [:]) async throws -> Support.Reply {
        try await Support.send(standIn.awsURL, operation, body, credentials: Support.keys)
    }

    static let music: DynamoDBStandInJSON = [
        "TableName": "Music", "BillingMode": "PAY_PER_REQUEST",
        "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"], ["AttributeName": "g", "AttributeType": "S"]],
        "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
        "GlobalSecondaryIndexes": [["IndexName": "byG", "KeySchema": [["AttributeName": "g", "KeyType": "HASH"]], "Projection": ["ProjectionType": "ALL"]]],
    ]

    static func index(_ name: String, in description: DynamoDBStandInJSON?) -> DynamoDBStandInJSON? {
        description?["GlobalSecondaryIndexes"]?.array?.first { $0["IndexName"]?.string == name }
    }

    @Test("A new table is CREATING with its indexes for createSeconds: reads and writes on it are refused as on a table that isn't there, before DynamoDB local sees them, UpdateTable and DeleteTable are refused as in use, and its TableId stays the same once it's ACTIVE: catches PuggleDB writing before a table is ready")
    func creating() async throws {
        try await Self.withTables({ $0.createSeconds = 10 }) { standIn, local, clock in
            let created = try await Self.send(standIn, "CreateTable", Self.music)
            let description = created.json["TableDescription"]
            #expect(description?["TableStatus"] == "CREATING" && Self.index("byG", in: description)?["IndexStatus"] == "CREATING", "\(created.text)")
            #expect(Self.index("byG", in: description)?["Backfilling"] == nil)
            let tableID = try #require(description?["TableId"]?.string)
            #expect(UUID(uuidString: tableID) != nil)
            let item: DynamoDBStandInJSON = ["pk": ["S": "a"]]
            for (operation, body) in [("PutItem", ["TableName": "Music", "Item": item]),
                                      ("GetItem", ["TableName": "arn:aws:dynamodb:us-east-1:123456789012:table/Music", "Key": item]),
                                      ("BatchWriteItem", ["RequestItems": ["Music": [["PutRequest": ["Item": item]]]]]),
                                      ("TransactWriteItems", ["TransactItems": [["Put": ["TableName": "Music", "Item": item]]]])] as [(String, DynamoDBStandInJSON)] {
                let refused = try await Self.send(standIn, operation, body)
                #expect(refused.status == 400 && refused.code == "ResourceNotFoundException" && refused.message == "Requested resource not found",
                        "\(operation): \(refused.text)")
            }
            #expect(!local.received.contains { received in
                ["PutItem", "GetItem", "BatchWriteItem", "TransactWriteItems"].contains { received.target.hasSuffix("." + $0) }
            })
            for operation in ["UpdateTable", "DeleteTable"] {
                let inUse = try await Self.send(standIn, operation, ["TableName": "Music", "BillingMode": "PAY_PER_REQUEST"])
                #expect(inUse.code == "ResourceInUseException"
                    && inUse.message == "Attempt to change a resource which is still in use: Table is being created: Music", "\(inUse.text)")
            }
            #expect(try await Self.send(standIn, "DescribeTable", ["TableName": "Music"]).json["Table"]?["TableStatus"] == "CREATING")

            clock.withLock { $0 += 10 }
            let described = try await Self.send(standIn, "DescribeTable", ["TableName": "Music"])
            #expect(described.json["Table"]?["TableStatus"] == "ACTIVE" && Self.index("byG", in: described.json["Table"])?["IndexStatus"] == "ACTIVE")
            #expect(described.json["Table"]?["TableId"]?.string == tableID)
            #expect(try await Self.send(standIn, "PutItem", ["TableName": "Music", "Item": item]).status == 200)
        }
    }

    @Test("A changed table is UPDATING; an index added is CREATING, backfilling after a third of indexSeconds, and refused to Query and Scan; another index change waits; an index deleted is still described, DELETING, until indexSeconds pass: catches PuggleDB reading an index before it's ready")
    func indexes() async throws {
        try await Self.withTables({ $0.updateSeconds = 5; $0.indexSeconds = 9 }) { standIn, _, clock in
            #expect(try await Self.send(standIn, "CreateTable", Self.music).json["TableDescription"]?["TableStatus"] == "ACTIVE")
            let update = try await Self.send(standIn, "UpdateTable", [
                "TableName": "Music", "AttributeDefinitions": [["AttributeName": "n", "AttributeType": "S"]],
                "GlobalSecondaryIndexUpdates": [["Create": ["IndexName": "byN", "KeySchema": [["AttributeName": "n", "KeyType": "HASH"]],
                                                            "Projection": ["ProjectionType": "KEYS_ONLY"]]]],
            ])
            let description = update.json["TableDescription"]
            #expect(description?["TableStatus"] == "UPDATING", "\(update.text)")
            #expect(Self.index("byN", in: description)?["IndexStatus"] == "CREATING" && Self.index("byN", in: description)?["Backfilling"] == .bool(false))
            #expect(Self.index("byG", in: description)?["IndexStatus"] == "ACTIVE")
            clock.withLock { $0 += 3 }
            let backfilling = try await Self.send(standIn, "DescribeTable", ["TableName": "Music"])
            #expect(Self.index("byN", in: backfilling.json["Table"])?["Backfilling"] == .bool(true))
            for operation in ["Query", "Scan"] {
                let refused = try await Self.send(standIn, operation, ["TableName": "Music", "IndexName": "byN"])
                #expect(refused.type == "com.amazon.coral.validate#ValidationException"
                    && refused.message == "Cannot read from backfilling global secondary index: byN", "\(refused.text)")
            }
            #expect(try await Self.send(standIn, "Query", ["TableName": "Music", "IndexName": "byG"]).status == 200)
            clock.withLock { $0 += 3 }
            let second = try await Self.send(standIn, "UpdateTable", ["TableName": "Music", "GlobalSecondaryIndexUpdates": [["Delete": ["IndexName": "byG"]]]])
            #expect(second.code == "LimitExceededException", "\(second.text)")
            clock.withLock { $0 += 3 }
            #expect(Self.index("byN", in: try await Self.send(standIn, "DescribeTable", ["TableName": "Music"]).json["Table"])?["IndexStatus"] == "ACTIVE")

            let deleting = try await Self.send(standIn, "UpdateTable", ["TableName": "Music", "GlobalSecondaryIndexUpdates": [["Delete": ["IndexName": "byG"]]]])
            #expect(Self.index("byG", in: deleting.json["TableDescription"])?["IndexStatus"] == "DELETING", "\(deleting.text)")
            #expect(Self.index("byG", in: try await Self.send(standIn, "DescribeTable", ["TableName": "Music"]).json["Table"])?["IndexStatus"] == "DELETING")
            clock.withLock { $0 += 9 }
            let after = try await Self.send(standIn, "DescribeTable", ["TableName": "Music"])
            #expect(Self.index("byG", in: after.json["Table"]) == nil && after.json["Table"]?["TableStatus"] == "ACTIVE", "\(after.text)")
        }
    }

    @Test("DeleteTable answers DELETING with the table's ID; DescribeTable and DeleteTable again answer DELETING from the stand-in until deleteSeconds pass, CreateTable of the name is refused meanwhile, and a table made again gets a new ID: catches a deleted table that vanishes or lingers")
    func deleting() async throws {
        try await Self.withTables({ $0.deleteSeconds = 4 }) { standIn, local, clock in
            let tableID = try await Self.send(standIn, "CreateTable", Self.music).json["TableDescription"]?["TableId"]?.string
            let deleted = try await Self.send(standIn, "DeleteTable", ["TableName": "Music"])
            #expect(deleted.json["TableDescription"]?["TableStatus"] == "DELETING" && deleted.json["TableDescription"]?["TableId"]?.string == tableID)
            let asked = local.received.count
            let described = try await Self.send(standIn, "DescribeTable", ["TableName": "Music"])
            #expect(described.json["Table"]?["TableStatus"] == "DELETING" && described.json["Table"]?["TableId"]?.string == tableID, "\(described.text)")
            let again = try await Self.send(standIn, "DeleteTable", ["TableName": "Music"])
            #expect(again.status == 200 && again.json["TableDescription"]?["TableStatus"] == "DELETING")
            let remade = try await Self.send(standIn, "CreateTable", Self.music)
            #expect(remade.code == "ResourceInUseException"
                && remade.message == "Attempt to change a resource which is still in use: Table is being deleted: Music", "\(remade.text)")
            #expect(local.received.count == asked)
            let state = try #require(standIn.front.registry.state(at: standIn.front.registry.now).array?.first)
            #expect(state["status"] == "DELETING" && state["table"] == "Music")

            clock.withLock { $0 += 4 }
            #expect(try await Self.send(standIn, "DescribeTable", ["TableName": "Music"]).code == "ResourceNotFoundException")
            let made = try await Self.send(standIn, "CreateTable", Self.music)
            #expect(made.status == 200 && made.json["TableDescription"]?["TableId"]?.string != tableID)
        }
    }

    @Test("Counts stay as they were last taken for itemCountRefreshSeconds, the control endpoint's refresh-counts takes them afresh, and 0 counts them every time: catches PuggleDB relying on fresh counts")
    func counts() async throws {
        try await Self.withTables({ $0.itemCountRefreshSeconds = 100 }) { standIn, _, clock in
            _ = try await Self.send(standIn, "CreateTable", Self.music)
            for key in ["a", "b"] {
                _ = try await Self.send(standIn, "PutItem", ["TableName": "Music", "Item": ["pk": .object(["S": .string(key)])]])
            }
            let stale = try await Self.send(standIn, "DescribeTable", ["TableName": "Music"])
            #expect(stale.json["Table"]?["ItemCount"]?.int == 0 && stale.json["Table"]?["TableSizeBytes"]?.int == 0, "\(stale.text)")
            #expect(Self.index("byG", in: stale.json["Table"])?["ItemCount"]?.int == 0)
            var request = URLRequest(url: URL(string: try #require(standIn.summary.controlURL) + "/refresh-counts")!)
            request.httpMethod = "POST"
            request.setValue(standIn.summary.controlToken, forHTTPHeaderField: "X-PuggleDB-Control")
            #expect(try await Support.transfer(request).json["refreshed"] == .bool(true))
            #expect(try await Self.send(standIn, "DescribeTable", ["TableName": "Music"]).json["Table"]?["ItemCount"]?.int == 2)
            _ = try await Self.send(standIn, "PutItem", ["TableName": "Music", "Item": ["pk": ["S": "c"]]])
            #expect(try await Self.send(standIn, "DescribeTable", ["TableName": "Music"]).json["Table"]?["ItemCount"]?.int == 2)
            clock.withLock { $0 += 100 }
            #expect(try await Self.send(standIn, "DescribeTable", ["TableName": "Music"]).json["Table"]?["ItemCount"]?.int == 3)
        }
        try await Self.withTables({ _ in }) { standIn, _, _ in
            _ = try await Self.send(standIn, "CreateTable", Self.music)
            _ = try await Self.send(standIn, "PutItem", ["TableName": "Music", "Item": ["pk": ["S": "a"]]])
            #expect(try await Self.send(standIn, "DescribeTable", ["TableName": "Music"]).json["Table"]?["ItemCount"]?.int == 1)
        }
    }

    @Test("Settling ends every table's and index's change now, and GET state lists each table with its ID and status, only with the run's token: catches tests that can't hurry the stand-in")
    func settleAndState() async throws {
        try await Self.withTables({ $0.createSeconds = 60 }) { standIn, _, _ in
            let tableID = try await Self.send(standIn, "CreateTable", Self.music).json["TableDescription"]?["TableId"]?.string
            let base = try #require(standIn.summary.controlURL)
            var state = URLRequest(url: URL(string: base + "/state")!)
            #expect(try await Support.transfer(state).status == 404)
            state.setValue(standIn.summary.controlToken, forHTTPHeaderField: "X-PuggleDB-Control")
            let before = try await Support.transfer(state)
            #expect(before.json["tables"] == [["account": "123456789012", "region": "us-east-1", "table": "Music", "tableId": .string(tableID ?? ""),
                                              "status": "CREATING", "indexes": ["byG": "CREATING"]]], "\(before.text)")
            await standIn.settle()
            #expect(try await Self.send(standIn, "DescribeTable", ["TableName": "Music"]).json["Table"]?["TableStatus"] == "ACTIVE")
            #expect(try await Support.transfer(state).json["tables"]?.array?.first?["status"] == "ACTIVE")
        }
    }

    @Test("DynamoDB local's 500s reach the caller as AWS answers: a missing PartiQL statement and an unknown sequence number are ValidationExceptions, a name that differs only in case from another table's is a gap, and anything else is InternalServerError, with DynamoDB local's words kept in an event: catches PuggleDB retrying a request that can never work")
    func localFailures() async throws {
        let internalFailure = #"{"__type":"com.amazonaws.dynamodb.v20120810#InternalFailure","Message":"The request processing has failed because of an unknown error, exception or failure."}"#
        try await Support.withFront(answer: { target, _ in
            if target.hasSuffix(".ListTables") { return (200, #"{"TableNames":["Music"]}"#) }
            return (500, internalFailure)
        }) { standIn, _ in
            let statement = try await Self.send(standIn, "ExecuteStatement", ["Parameters": []])
            #expect(statement.status == 400 && statement.type == "com.amazon.coral.validate#ValidationException"
                && statement.message == "Value null at 'statement' failed to satisfy constraint: Member must not be null", "\(statement.text)")
            let iterator = try await Support.send(standIn.awsURL, "GetShardIterator", [
                "StreamArn": "arn:aws:dynamodb:us-east-1:123456789012:table/Music/stream/2026-12-07T00:00:00.000", "ShardId": "shardId-1",
                "ShardIteratorType": "AT_SEQUENCE_NUMBER", "SequenceNumber": "999",
            ], credentials: Support.keys, signedHost: "streams.dynamodb.us-east-1.amazonaws.com", prefix: "DynamoDBStreams_20120810")
            #expect(iterator.status == 400 && iterator.message == "Invalid SequenceNumber for the shard", "\(iterator.text)")
            let caseOnly = try await Self.send(standIn, "CreateTable", ["TableName": "music"])
            #expect(caseOnly.code == "UnknownOperationException"
                && caseOnly.message == "The local DynamoDB stand-in doesn't support two tables whose names differ only in case.", "\(caseOnly.text)")
            let other = try await Self.send(standIn, "Scan", ["TableName": "Music"])
            #expect(other.status == 500 && other.type == "com.amazonaws.dynamodb.v20120810#InternalServerError" && other.message == "Internal server error")
            let failures = standIn.events.recorded.filter { $0.name == "localFailure" }
            #expect(failures.compactMap { $0.text("operation") } == ["ExecuteStatement", "GetShardIterator", "CreateTable", "Scan"])
            #expect(failures.allSatisfy { $0.number("status") == 500 && $0.text("message")?.hasPrefix("The request processing has failed") == true })
            #expect(standIn.events.recorded.contains { $0.name == "gap" && $0.text("what")?.contains("differ only in case") == true })
        }
    }

    @Test("A stream record of an item Time to Live deleted reaches the caller as REMOVE by the service, and every other byte of GetRecords' reply as DynamoDB local wrote it: catches PuggleDB taking TTL deletes for an unknown event")
    func ttlRecords() async throws {
        let records = #"{"Records":[{"eventID":"1","eventName":"INSERT","dynamodb":{"NewImage":{"n":{"N":"1.50"}}}},"#
            + #"{"eventID":"2","eventName":"UNKNOWN_TO_SDK_VERSION","dynamodb":{"OldImage":{"n":{"N":"12345678901234567890123456789012345678"}}}}],"#
            + #""NextShardIterator":"x"}"#
        try await Support.withFront(answer: { _, _ in (200, records) }) { standIn, _ in
            let reply = try await Support.send(standIn.awsURL, "GetRecords", ["ShardIterator": "x"], credentials: Support.keys,
                                               signedHost: "streams.dynamodb.us-east-1.amazonaws.com", prefix: "DynamoDBStreams_20120810")
            #expect(reply.text == #"{"Records":[{"eventID":"1","eventName":"INSERT","dynamodb":{"NewImage":{"n":{"N":"1.50"}}}},"#
                + #"{"userIdentity":{"principalId":"dynamodb.amazonaws.com","type":"Service"},"eventID":"2","eventName":"REMOVE","#
                + #""dynamodb":{"OldImage":{"n":{"N":"12345678901234567890123456789012345678"}}}}],"NextShardIterator":"x"}"#)
        }
        #expect(DynamoDBStandInFront.streamRecords(Data(#"{"Records":[]}"#.utf8)) == Data(#"{"Records":[]}"#.utf8))
    }

    @Test("Every status rule names its AWS pages, and each whose words aren't AWS's own names the live round's question; the initializer's status timings are 0 and the stand-in's own are 1, 1, 1 and 3 seconds and six hours: catches rules the run sheet can't find")
    func rules() {
        for rule in DynamoDBStandInRules.statusRules + [DynamoDBStandInRules.localFailure, DynamoDBStandInRules.statementMissing,
                                                        DynamoDBStandInRules.sequenceNumberUnknown, DynamoDBStandInRules.ttlStreamRecord] {
            #expect(!rule.sources.isEmpty && rule.sources.allSatisfy { $0.hasPrefix("https://docs.aws.amazon.com/") } && !rule.summary.isEmpty, "\(rule.id)")
            #expect(rule.isDocumentedText || rule.runSheet != nil, "\(rule.id)")
            #expect(DynamoDBStandInRules.byID[rule.id] == rule, "\(rule.id)")
        }
        var configuration = DynamoDBStandInConfiguration(localURL: "http://127.0.0.1:1")
        #expect([configuration.createSeconds, configuration.updateSeconds, configuration.deleteSeconds, configuration.indexSeconds,
                 configuration.itemCountRefreshSeconds] == [0, 0, 0, 0, 0])
        configuration.useStatusTimings()
        #expect([configuration.createSeconds, configuration.updateSeconds, configuration.deleteSeconds, configuration.indexSeconds,
                 configuration.itemCountRefreshSeconds] == [1, 1, 1, 3, 21600])
    }

    @Test("A Query or Scan of an index DynamoDB local is still building, once the stand-in's own time for it is over, is refused as backfilling instead of DynamoDB local's 500, while DynamoDB local's other 500s stay InternalServerError: catches a settle or a slow DynamoDB local turning the refusal into a server fault")
    func indexStillBuilding() async throws {
        let failure = #"{"__type":"com.amazonaws.dynamodb.v20120810#InternalFailure","message":"The request processing has failed because of an unknown error, exception or failure."}"#
        try await Support.withFront(answer: { target, _ in
            if target.hasSuffix(".Query") || target.hasSuffix(".Scan") { return (500, failure) }
            if target.hasSuffix(".DescribeTable") {
                return (200, #"{"Table":{"TableName":"Music","TableStatus":"ACTIVE","GlobalSecondaryIndexes":[{"IndexName":"byG","IndexStatus":"CREATING"},{"IndexName":"byH","IndexStatus":"ACTIVE"}]}}"#)
            }
            return (200, "{}")
        }) { standIn, _ in
            let query: DynamoDBStandInJSON = ["TableName": "Music", "IndexName": "byG", "KeyConditionExpression": "g = :g", "ExpressionAttributeValues": [":g": ["S": "x"]]]
            let building = try await Self.send(standIn, "Query", query)
            #expect(building.code == "ValidationException" && building.message == DynamoDBStandInRules.indexNotActive.message(["index": "byG"]))
            #expect(try await Self.send(standIn, "Scan", ["TableName": "Music", "IndexName": "byG"]).code == "ValidationException")
            #expect(try await Self.send(standIn, "Scan", ["TableName": "Music", "IndexName": "byH"]).code == "InternalServerError")
            #expect(try await Self.send(standIn, "Scan", ["TableName": "Music"]).code == "InternalServerError")
        }
    }

    @Test("Every CreateTable and UpdateTable is a table change and goes through the change gate, and any other request isn't; a table to create is missing only while DynamoDB local answers DescribeTable with ResourceNotFoundException; an index create is unmade while DynamoDB local doesn't have the index, a delete while it's still ACTIVE, and a change of capacity, an index's capacity, the billing mode or the stream while DynamoDB local's description reads as before and the change asked for something else: catches table changes sent again after a 500 that made them")
    func tableChanges() throws {
        let update = DynamoDBStandInRouter.dynamoDBPrefix + ".UpdateTable"
        func change(_ target: String, _ body: DynamoDBStandInJSON) -> DynamoDBStandInLocalLink.TableChange? {
            DynamoDBStandInLocalLink.TableChange(target: target, body: body.data)
        }
        let create = try #require(change(update, ["TableName": "Music", "GlobalSecondaryIndexUpdates": [["Create": ["IndexName": "byH"]]]]))
        let delete = try #require(change(update, ["TableName": "Music", "GlobalSecondaryIndexUpdates": [["Delete": ["IndexName": "byH"]]]]))
        #expect(create.table == "Music" && create.created == "byH" && create.deleted == nil && delete.deleted == "byH" && delete.created == nil)
        #expect(!create.isCreation && create.operation == "UpdateTable")
        let made = try #require(change(DynamoDBStandInRouter.dynamoDBPrefix + ".CreateTable",
                                       ["TableName": "Music", "GlobalSecondaryIndexes": [["IndexName": "byH"]], "BillingMode": "PAY_PER_REQUEST"]))
        #expect(made.isCreation && made.operation == "CreateTable" && made.table == "Music" && made.settings.isEmpty && made.created == nil)
        #expect(change(DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeTable", ["TableName": "Music"]) == nil)
        #expect(change(DynamoDBStandInRouter.dynamoDBPrefix + ".DeleteTable", ["TableName": "Music"]) == nil)
        let missing = Data(#"{"__type":"com.amazonaws.dynamodb.v20120810#ResourceNotFoundException","message":"Cannot do operations on a non-existent table"}"#.utf8)
        #expect(DynamoDBStandInLocalLink.TableChange.isMissing(status: 400, body: missing))
        #expect(!DynamoDBStandInLocalLink.TableChange.isMissing(status: 200, body: Data(#"{"Table":{"TableName":"Music"}}"#.utf8)))
        #expect(!DynamoDBStandInLocalLink.TableChange.isMissing(status: 500, body: Data(#"{"__type":"com.amazonaws.dynamodb.v20120810#InternalFailure"}"#.utf8)))
        #expect(!DynamoDBStandInLocalLink.TableChange.isMissing(status: 400, body: Data(#"{"__type":"com.amazon.coral.validate#ValidationException"}"#.utf8)))

        func table(_ status: String?) -> DynamoDBStandInJSON {
            ["TableName": "Music", "GlobalSecondaryIndexes": .array(status.map { [["IndexName": "byH", "IndexStatus": .string($0)]] } ?? [])]
        }
        #expect(create.isUnmade(in: table(nil)) && !create.isUnmade(in: table("CREATING")) && !create.isUnmade(in: table("ACTIVE")))
        #expect(delete.isUnmade(in: table("ACTIVE")) && !delete.isUnmade(in: table("DELETING")) && !delete.isUnmade(in: table(nil)))
        #expect(!create.isUnmade(in: nil) && !delete.isUnmade(in: nil))
        #expect(create.isUnmade(before: nil, after: table(nil)) && !create.isUnmade(before: table(nil), after: table("CREATING")))

        /// A table as DynamoDB local describes it: billing mode (none given for provisioned), capacity, by-status's
        /// capacity and the stream's view type (nil: off).
        func described(_ mode: String?, _ capacity: (Int, Int), index: (Int, Int), stream: String?) -> DynamoDBStandInJSON {
            func throughput(_ units: (Int, Int)) -> DynamoDBStandInJSON {
                ["ReadCapacityUnits": .number(String(units.0)), "WriteCapacityUnits": .number(String(units.1)), "NumberOfDecreasesToday": 0]
            }
            var description: [String: DynamoDBStandInJSON] = [
                "TableName": "Music", "TableStatus": "ACTIVE", "ProvisionedThroughput": throughput(capacity),
                "GlobalSecondaryIndexes": [["IndexName": "by-status", "IndexStatus": "ACTIVE", "ProvisionedThroughput": throughput(index)]],
            ]
            if let mode { description["BillingModeSummary"] = ["BillingMode": .string(mode)] }
            if let stream { description["StreamSpecification"] = ["StreamEnabled": true, "StreamViewType": .string(stream)] }
            return .object(description)
        }
        let was = described(nil, (2, 2), index: (1, 1), stream: "KEYS_ONLY")

        let raise = try #require(change(update, [
            "TableName": "Music", "BillingMode": "PROVISIONED", "ProvisionedThroughput": ["ReadCapacityUnits": 8, "WriteCapacityUnits": 4],
            "GlobalSecondaryIndexUpdates": [["Update": ["IndexName": "by-status", "ProvisionedThroughput": ["ReadCapacityUnits": 3, "WriteCapacityUnits": 1]]]],
        ]))
        #expect(raise.created == nil && raise.deleted == nil)
        #expect(raise.settings.map(\.name) == ["BillingMode", "ProvisionedThroughput", "by-status ProvisionedThroughput"])
        #expect(raise.isUnmade(before: was, after: was))
        #expect(!raise.isUnmade(before: was, after: described(nil, (8, 4), index: (3, 1), stream: "KEYS_ONLY")))
        #expect(!raise.isUnmade(before: was, after: described(nil, (8, 4), index: (1, 1), stream: "KEYS_ONLY")), "partly made")
        #expect(!raise.isUnmade(before: nil, after: was) && !raise.isUnmade(before: was, after: nil))
        let raised = described("PROVISIONED", (8, 4), index: (3, 1), stream: "KEYS_ONLY")
        #expect(!raise.isUnmade(before: raised, after: raised), "nothing to change")

        let onDemand = try #require(change(update, ["TableName": "Music", "BillingMode": "PAY_PER_REQUEST"]))
        #expect(onDemand.isUnmade(before: was, after: was))
        #expect(!onDemand.isUnmade(before: was, after: described("PAY_PER_REQUEST", (0, 0), index: (0, 0), stream: "KEYS_ONLY")))
        let back = try #require(change(update, [
            "TableName": "Music", "BillingMode": "PROVISIONED", "ProvisionedThroughput": ["ReadCapacityUnits": 2, "WriteCapacityUnits": 2],
            "GlobalSecondaryIndexUpdates": [["Update": ["IndexName": "by-status", "ProvisionedThroughput": ["ReadCapacityUnits": 1, "WriteCapacityUnits": 1]]]],
        ]))
        let paying = described("PAY_PER_REQUEST", (0, 0), index: (0, 0), stream: "KEYS_ONLY")
        #expect(back.isUnmade(before: paying, after: paying) && !back.isUnmade(before: paying, after: was))

        let streamOff = try #require(change(update, ["TableName": "Music", "StreamSpecification": ["StreamEnabled": false]]))
        #expect(streamOff.isUnmade(before: was, after: was))
        #expect(!streamOff.isUnmade(before: was, after: described(nil, (2, 2), index: (1, 1), stream: nil)))

        let protection = try #require(change(update, ["TableName": "Music", "DeletionProtectionEnabled": true]))
        #expect(protection.settings.isEmpty && !protection.isUnmade(before: was, after: was))
    }
}

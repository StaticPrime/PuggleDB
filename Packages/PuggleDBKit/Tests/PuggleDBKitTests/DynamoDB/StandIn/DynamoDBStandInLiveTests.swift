@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// The local DynamoDB stand-in over a real DynamoDB local, as a live run runs them: tables made, written, read and
/// described through the front with the test keys, refused with wrong ones, kept apart by account and region, and
/// DynamoDB local reached directly.
@Suite("Live: DynamoDB stand-in front", .enabled(if: DynamoDBLive.isAvailable), .serialized, .timeLimit(.minutes(2)))
struct DynamoDBStandInLiveTests {
    typealias Support = DynamoDBStandInTestSupport

    /// The front's address and the account's test keys.
    static var front: (url: String, keys: AWSCredentials) {
        (DynamoDBLive.awsURL ?? "", DynamoDBLive.credentials ?? AWSCredentials(accessKeyID: "", secretAccessKey: ""))
    }

    @Test("A table made through the front is written, read and described with the account's own ARN, its item reads back exactly, the wrong secret is refused, and the table is gone after DeleteTable: catches the front losing requests or signatures on the way to DynamoDB local")
    func tableRoundTrip() async throws {
        let (url, keys) = Self.front
        let account = try #require(DynamoDBLive.account)
        let table = DynamoDBLive.tableName("standin")
        let create = try await Support.send(url, "CreateTable", [
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"], ["AttributeName": "sk", "AttributeType": "N"]],
            "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"], ["AttributeName": "sk", "KeyType": "RANGE"]],
            "StreamSpecification": ["StreamEnabled": true, "StreamViewType": "NEW_AND_OLD_IMAGES"],
        ], credentials: keys)
        #expect(create.status == 200, "\(create.text)")
        let arn = "arn:aws:dynamodb:us-east-1:\(account):table/\(table)"
        #expect(create.json["TableDescription"]?["TableArn"]?.string == arn)
        #expect(create.json["TableDescription"]?["LatestStreamArn"]?.string?.hasPrefix(arn + "/stream/") == true)
        try await DynamoDBLive.waitUntilActive(table: table)
        let item: DynamoDBStandInJSON = ["pk": ["S": "artist#1"], "sk": ["N": "12345678901234567890123456789012345678"], "tags": ["SS": ["a", "b"]],
                                         "blob": ["B": "AAEC"], "nested": ["M": ["ok": ["BOOL": true], "none": ["NULL": true]]]]
        let put = try await Support.send(url, "PutItem", ["TableName": .string(arn), "Item": item], credentials: keys)
        #expect(put.status == 200, "\(put.text)")
        let get = try await Support.send(url, "GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "artist#1"], "sk": ["N": "12345678901234567890123456789012345678"]],
                                                          "ConsistentRead": true], credentials: keys)
        var read = get.json["Item"]?.object ?? [:]
        #expect(Set(read.removeValue(forKey: "tags")?["SS"]?.array ?? []) == ["a", "b"])
        var written = item.object ?? [:]
        written["tags"] = nil
        #expect(read == written)
        #expect(get.headers["x-amz-crc32"] == DynamoDBStandInRewrite.crc32(get.body))
        let described = try await Support.send(url, "DescribeTable", ["TableName": .string(table)], credentials: keys)
        #expect(described.json["Table"]?["TableArn"]?.string == arn && described.json["Table"]?["TableStatus"]?.string == "ACTIVE")
        let wrong = try await Support.send(url, "GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "artist#1"], "sk": ["N": "1"]]],
                                           credentials: AWSCredentials(accessKeyID: keys.accessKeyID, secretAccessKey: "wrong"))
        #expect(wrong.status == 400 && wrong.type == "com.amazon.coral.service#InvalidSignatureException")
        let missing = try await Support.send(url, "GetItem", ["TableName": "puggledb-no-such-table", "Key": ["pk": ["S": "x"]]], credentials: keys)
        #expect(missing.code == "ResourceNotFoundException" && missing.message != nil && missing.json["Message"] == nil)
        let deleted = try await Support.send(url, "DeleteTable", ["TableName": .string(table)], credentials: keys)
        #expect(deleted.status == 200 && deleted.json["TableDescription"]?["TableStatus"]?.string == "DELETING")
        let listed = try await Support.send(url, "ListTables", credentials: keys)
        #expect(listed.json["TableNames"]?.array?.contains(.string(table)) == false)
    }

    @Test("DynamoDB local takes INDEXES for every operation that reports capacity, PartiQL and transactions too, and the caller gets none, the totals or each index's share as it asked: catches the front's capacity request refused or leaking into replies")
    func capacity() async throws {
        let (url, keys) = Self.front
        let table = DynamoDBLive.tableName("capacity")
        try await DynamoDBLive.createTable([
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"], ["AttributeName": "g", "AttributeType": "S"]],
            "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
            "GlobalSecondaryIndexes": [["IndexName": "byG", "KeySchema": [["AttributeName": "g", "KeyType": "HASH"]], "Projection": ["ProjectionType": "ALL"]]],
        ], credentials: keys)
        let item: DynamoDBStandInJSON = ["pk": ["S": "a"], "g": ["S": "x"], "n": ["N": "1.50"]]
        let none = try await Support.send(url, "PutItem", ["TableName": .string(table), "Item": item], credentials: keys)
        #expect(none.status == 200 && none.json["ConsumedCapacity"] == nil, "\(none.text)")
        let total = try await Support.send(url, "PutItem", ["TableName": .string(table), "Item": item, "ReturnConsumedCapacity": "TOTAL"], credentials: keys)
        #expect(total.json["ConsumedCapacity"]?["CapacityUnits"] != nil && total.json["ConsumedCapacity"]?["Table"] == nil
            && total.json["ConsumedCapacity"]?["GlobalSecondaryIndexes"] == nil, "\(total.text)")
        let indexes = try await Support.send(url, "PutItem", ["TableName": .string(table), "Item": item, "ReturnConsumedCapacity": "INDEXES"], credentials: keys)
        // DynamoDB local 3.3.2 gives the table's share only: a write that reaches a global secondary index doesn't count its
        // share (AWS's would), so only the table's is checked here.
        #expect(indexes.json["ConsumedCapacity"]?["Table"]?["CapacityUnits"] != nil, "\(indexes.text)")
        let operations: [(String, DynamoDBStandInJSON)] = [
            ("GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "a"]]]),
            ("Query", ["TableName": .string(table), "IndexName": "byG", "KeyConditionExpression": "g = :g", "ExpressionAttributeValues": [":g": ["S": "x"]]]),
            ("Scan", ["TableName": .string(table)]),
            ("BatchGetItem", ["RequestItems": .object([table: ["Keys": [["pk": ["S": "a"]]]]])]),
            ("BatchWriteItem", ["RequestItems": .object([table: [["PutRequest": ["Item": ["pk": ["S": "b"], "g": ["S": "y"]]]]]])]),
            ("TransactWriteItems", ["TransactItems": [["Put": ["TableName": .string(table), "Item": ["pk": ["S": "c"]]]]]]),
            ("TransactGetItems", ["TransactItems": [["Get": ["TableName": .string(table), "Key": ["pk": ["S": "c"]]]]]]),
            ("ExecuteStatement", ["Statement": .string("SELECT * FROM \"\(table)\" WHERE pk = 'a'")]),
            ("BatchExecuteStatement", ["Statements": [["Statement": .string("SELECT * FROM \"\(table)\" WHERE pk = 'b'")]]]),
            ("ExecuteTransaction", ["TransactStatements": [["Statement": .string("INSERT INTO \"\(table)\" VALUE {'pk': 'd'}")]]]),
        ]
        for (operation, body) in operations {
            let reply = try await Support.send(url, operation, body, credentials: keys)
            #expect(reply.status == 200 && reply.json["ConsumedCapacity"] == nil, "\(operation): \(reply.text)")
        }
        let deleted = try await Support.send(url, "DeleteTable", ["TableName": .string(table)], credentials: keys)
        #expect(deleted.status == 200)
    }

    @Test("Each account's tables in each region stay apart: a table made in one is unknown to the second account and to another region, and the events say which host, region and account each request was signed for: catches one shared DynamoDB local partition")
    func partitions() async throws {
        let (url, keys) = Self.front
        let extra = try #require(DynamoDBLive.extraCredentials)
        let table = DynamoDBLive.tableName("apart")
        let create = try await Support.send(url, "CreateTable", [
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
        ], credentials: keys)
        #expect(create.status == 200, "\(create.text)")
        let otherAccount = try await Support.send(url, "DescribeTable", ["TableName": .string(table)], credentials: extra)
        #expect(otherAccount.code == "ResourceNotFoundException")
        let otherRegion = try await Support.send(url, "DescribeTable", ["TableName": .string(table)], credentials: keys, region: "eu-west-1",
                                                 signedHost: "dynamodb-fips.eu-west-1.amazonaws.com")
        #expect(otherRegion.code == "ResourceNotFoundException")
        let viaARN = try await Support.send(url, "DescribeTable", ["TableName": .string("arn:aws:dynamodb:us-east-1:\(DynamoDBLive.account ?? ""):table/\(table)")],
                                            credentials: extra)
        #expect(viaARN.code == "AccessDeniedException")
        let events = await DynamoDBLive.events { events in
            events.filter { $0.name == "awsRequest" && $0.text("table") == table }.count >= 4
        }.filter { $0.name == "awsRequest" && $0.text("table") == table }
        #expect(events.contains { $0.text("hostKind") == "fips" && $0.text("region") == "eu-west-1" && $0.number("status") == 400 })
        #expect(events.contains { $0.text("account") == DynamoDBLive.extraAccount })
        try await DynamoDBLive.waitUntilActive(table: table)
        _ = try await Support.send(url, "DeleteTable", ["TableName": .string(table)], credentials: keys)
    }

    @Test("A table is CREATING when it's made, with a TableId it keeps for its life, and ACTIVE once waited for; an index added to it is CREATING, then ACTIVE; DeleteTable answers DELETING, DescribeTable says so until the table is gone, and the control endpoint's state lists it all: catches the stand-in's statuses drifting from what PuggleDB waits for")
    func statuses() async throws {
        let (url, keys) = Self.front
        let table = DynamoDBLive.tableName("status")
        let create = try await Support.send(url, "CreateTable", [
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
        ], credentials: keys)
        #expect(create.json["TableDescription"]?["TableStatus"]?.string == "CREATING", "\(create.text)")
        let tableID = try #require(create.json["TableDescription"]?["TableId"]?.string)
        #expect(UUID(uuidString: tableID) != nil)
        let state = try await DynamoDBLive.control("GET state")
        #expect(state.json["tables"]?.array?.contains { $0["table"]?.string == table && $0["tableId"]?.string == tableID } == true, "\(state.text)")
        try await DynamoDBLive.waitUntilActive(table: table)
        let put = try await Support.send(url, "PutItem", ["TableName": .string(table), "Item": ["pk": ["S": "a"], "n": ["S": "x"]]], credentials: keys)
        #expect(put.status == 200, "\(put.text)")

        let update = try await Support.send(url, "UpdateTable", [
            "TableName": .string(table), "AttributeDefinitions": [["AttributeName": "n", "AttributeType": "S"]],
            "GlobalSecondaryIndexUpdates": [["Create": ["IndexName": "byN", "KeySchema": [["AttributeName": "n", "KeyType": "HASH"]],
                                                        "Projection": ["ProjectionType": "KEYS_ONLY"]]]],
        ], credentials: keys)
        #expect(update.json["TableDescription"]?["TableStatus"]?.string == "UPDATING", "\(update.text)")
        let index = update.json["TableDescription"]?["GlobalSecondaryIndexes"]?.array?.first { $0["IndexName"] == "byN" }
        #expect(index?["IndexStatus"]?.string == "CREATING" && index?["Backfilling"]?.bool != nil, "\(update.text)")
        try await DynamoDBLive.waitUntilActive(table: table)
        let query = try await Support.send(url, "Query", ["TableName": .string(table), "IndexName": "byN", "KeyConditionExpression": "n = :n",
                                                          "ExpressionAttributeValues": [":n": ["S": "x"]]], credentials: keys)
        #expect(query.json["Count"]?.int == 1, "\(query.text)")

        let deleted = try await Support.send(url, "DeleteTable", ["TableName": .string(table)], credentials: keys)
        #expect(deleted.json["TableDescription"]?["TableStatus"]?.string == "DELETING" && deleted.json["TableDescription"]?["TableId"]?.string == tableID)
        let described = try await Support.send(url, "DescribeTable", ["TableName": .string(table)], credentials: keys)
        #expect(described.json["Table"]?["TableStatus"]?.string == "DELETING" || described.code == "ResourceNotFoundException", "\(described.text)")
        try await DynamoDBLive.waitUntilGone(table: table)
    }

    @Test("Eight tables each get a global index at once through the front, and each loses it at once: DynamoDB local, which takes five tables' index changes at a time and fails some near that, gets them a few at a time, and every caller gets UpdateTable's answer: catches live suites that change indexes side by side failing with a 500 or LimitExceededException")
    func indexChangesSideBySide() async throws {
        let (url, keys) = Self.front
        let tables = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 { group.addTask { try await DynamoDBLive.makeTable("gate") } }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        func changeAll(_ update: @escaping @Sendable (String) -> DynamoDBStandInJSON) async throws -> [String] {
            try await withThrowingTaskGroup(of: String?.self) { group in
                for table in tables {
                    group.addTask {
                        let reply = try await Support.send(url, "UpdateTable", update(table), credentials: keys)
                        return reply.status == 200 ? nil : "\(table): \(reply.text)"
                    }
                }
                return try await group.reduce(into: [String]()) { if let failure = $1 { $0.append(failure) } }
            }
        }
        let created = try await changeAll { table in
            ["TableName": .string(table), "AttributeDefinitions": [["AttributeName": "n", "AttributeType": "S"]],
             "GlobalSecondaryIndexUpdates": [["Create": ["IndexName": "byN", "KeySchema": [["AttributeName": "n", "KeyType": "HASH"]],
                                                         "Projection": ["ProjectionType": "KEYS_ONLY"]]]]]
        }
        #expect(created.isEmpty, "\(created)")
        for table in tables { try await DynamoDBLive.waitUntilActive(table: table) }
        let deleted = try await changeAll { table in
            ["TableName": .string(table), "GlobalSecondaryIndexUpdates": [["Delete": ["IndexName": "byN"]]]]
        }
        #expect(deleted.isEmpty, "\(deleted)")
        for table in tables {
            try await DynamoDBLive.waitUntilActive(table: table)
            _ = try await Support.send(url, "DeleteTable", ["TableName": .string(table)], credentials: keys)
        }
    }

    @Test("DynamoDB local answers directly with its own key, and the stand-in's tables aren't in its partition: catches a live run exporting the wrong address")
    func localDirectly() async throws {
        let local = try #require(DynamoDBLive.localURL)
        let tables = try await Support.send(local, "ListTables", credentials: DynamoDBLive.localCredentials, signedHost: URL(string: local)?.host ?? "")
        #expect(tables.status == 200 && tables.json["TableNames"]?.array != nil)
        #expect(DynamoDBLive.standIn?.localURL == local && DynamoDBLive.standIn?.localVersion == "3.3.2")
    }
}

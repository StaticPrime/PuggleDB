import Foundation
import Testing
@testable import PuggleDBKit

/// Sessions on the run's DynamoDB local (`DynamoDBLive.localURL`), opened as the app opens one, and tables of a test's own.
enum DynamoDBLocalTables {
    /// A session on DynamoDB local with its placeholder key.
    static func session() async throws -> DynamoDBSession {
        let profile = DynamoDBProfile(name: "Live", deployment: .local, endpointURL: DynamoDBLive.localURL ?? "",
                                      aws: AWSConnectionSettings(keys: .localPlaceholder(accessKeyID: DynamoDBLive.localAccessKeyID)))
        return try await DynamoDBConnector().connect(profile: profile, secrets: ConnectionSecrets())
    }

    /// Sends `request`, a CreateTable of `table`, to DynamoDB local itself. DynamoDB local fails a CreateTable with a 500
    /// InternalFailure now and then while other tables are made and changed side by side, and doesn't make the table
    /// then; so one it fails so, and says isn't there, is sent again a second later, up to five times. Any other error
    /// is thrown at once, and so is a 500 for a table that's there.
    @discardableResult
    static func create<Request: DynamoDBRequest>(_ request: Request, table: String, client: DynamoDBClient) async throws -> Request.Response {
        var attempt = 1
        while true {
            do {
                return try await client.send(request)
            } catch let error as DynamoDBError where attempt < 5 && error.isServerFault {
                do {
                    _ = try await client.send(DynamoDBDescribeTableRequest(tableName: table))
                    throw error
                } catch let described as DynamoDBError where described.isNotFound {}
            }
            attempt += 1
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// Runs `body` with a table of its own (string `pk`, number `sk`), deleted afterwards however `body` ends.
    static func withTable(_ body: (DynamoDBSession, String) async throws -> Void) async throws {
        let session = try await session()
        let table = DynamoDBLive.tableName("core")
        try await create(DynamoDBTestCreateTableRequest(tableName: table), table: table, client: session.client)
        do {
            try await body(session, table)
        } catch {
            _ = try? await session.client.send(DynamoDBTestDeleteTableRequest(tableName: table))
            await session.close()
            throw error
        }
        _ = try await session.client.send(DynamoDBTestDeleteTableRequest(tableName: table))
        await session.close()
    }
}

/// CreateTable for the live suites' own tables: a string partition key `pk` and a number sort key `sk`, on demand.
/// The tables area brings the real one.
struct DynamoDBTestCreateTableRequest: DynamoDBRequest {
    static let service = DynamoDBService.dynamoDB
    static let operation = "CreateTable"
    var tableName: String
    var isWrite: Bool { true }

    func body() throws -> Data {
        Data(#"""
        {"TableName":"\#(tableName)","BillingMode":"PAY_PER_REQUEST",
         "KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"sk","KeyType":"RANGE"}],
         "AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"},{"AttributeName":"sk","AttributeType":"N"}]}
        """#.utf8)
    }

    static func response(from data: Data) throws -> Data { data }
}

/// DeleteTable for the live suites' own tables.
struct DynamoDBTestDeleteTableRequest: DynamoDBRequest {
    static let service = DynamoDBService.dynamoDB
    static let operation = "DeleteTable"
    var tableName: String
    var isWrite: Bool { true }

    func body() throws -> Data {
        Data(#"{"TableName":"\#(tableName)"}"#.utf8)
    }

    static func response(from data: Data) throws -> Data { data }
}

@Suite("Live: DynamoDB client on DynamoDB local", .serialized, .enabled(if: DynamoDBLive.hasLocal), .timeLimit(.minutes(2)))
struct DynamoDBClientLiveTests {
    private func key(_ pk: String, _ sk: Int) -> DynamoDBItem {
        ["pk": .string(pk), "sk": .number(DynamoDBNumber(sk))]
    }

    @Test("Items come back exactly as they went in, 38-digit numbers too; a failed condition returns the item; updates return what changed")
    func items() async throws {
        try await DynamoDBLocalTables.withTable { session, table in
            let plane = session.dataPlane
            let text = #"{"pk":{"S":"p-1"},"sk":{"N":"1"},"big":{"N":"12345678901234567890123456789012345678"},"tiny":{"N":"1E-130"},"# +
                #""photo":{"B":"AAECAw=="},"tags":{"SS":["a","b"]},"sizes":{"NS":["1.5","2"]},"meta":{"M":{"z":{"BOOL":false},"n":{"NULL":true}}},"# +
                #""list":{"L":[{"S":"x"},{"N":"-3"}]},"empty":{"S":""}}"#
            let item = try DynamoDBJSON.item(from: text)
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: table, item: item))
            let read = try await plane.getItem(DynamoDBGetItemRequest(tableName: table, key: key("p-1", 1), consistentRead: true))
            #expect(read.item == item)
            #expect(read.item?["big"]?.numberValue?.text == "12345678901234567890123456789012345678")

            let condition = DynamoDBWriteOptions(conditionExpression: "attribute_not_exists(#pk)",
                                                 expressionAttributes: DynamoDBExpressionAttributes(names: ["#pk": "pk"]),
                                                 returnsItemOnConditionFailure: true)
            let refused = await #expect(throws: DynamoDBError.self) {
                _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: table, item: key("p-1", 1), options: condition))
            }
            #expect(refused?.isConditionFailure == true)
            #expect(refused?.item == item)
            #expect(refused?.requestID != nil)

            let update = DynamoDBUpdateItemRequest(tableName: table, key: key("p-1", 1), updateExpression: "SET #n = #n + :one REMOVE #e",
                                                   options: DynamoDBWriteOptions(expressionAttributes: DynamoDBExpressionAttributes(
                                                       names: ["#n": "big", "#e": "empty"], values: [":one": .number(DynamoDBNumber(1))]),
                                                                                 returnValues: .updatedNew))
            let updated = try await plane.updateItem(update)
            #expect(updated.attributes == ["big": .number(try #require(DynamoDBNumber("12345678901234567890123456789012345679")))])

            let deleted = try await plane.deleteItem(DynamoDBDeleteItemRequest(tableName: table, key: key("p-1", 1),
                                                                                options: DynamoDBWriteOptions(returnValues: .allOld)))
            #expect(deleted.attributes?["tags"] == .stringSet(["b", "a"]))
            #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: table, key: key("p-1", 1))).item == nil)
        }
    }

    @Test("Batches of any size are split into requests DynamoDB takes, and Query, Scan and PartiQL pages go on from each page to the last")
    func batchesAndPages() async throws {
        try await DynamoDBLocalTables.withTable { session, table in
            let plane = session.dataPlane
            let note = DynamoDBValue.string(String(repeating: "x", count: 100))
            let writes = (1...60).map { DynamoDBWriteRequest.put(item: key($0 <= 40 ? "a" : "b", $0).merging(["note": note])) }
            _ = try await DynamoDBBatches.writeAll([table: writes], on: plane)
            let keys = (1...60).map { key($0 <= 40 ? "a" : "b", $0) } + [key("missing", 1)]
            let got = try await DynamoDBBatches.getAll([table: DynamoDBKeysAndAttributes(keys: keys, consistentRead: true)], on: plane)
            #expect(got.responses[table]?.count == 60)

            let attributes = DynamoDBExpressionAttributes(names: ["#pk": "pk", "#sk": "sk"],
                                                          values: [":pk": "a", ":from": .number(DynamoDBNumber(5))])
            let query = DynamoDBQueryRequest(tableName: table, keyConditionExpression: "#pk = :pk AND #sk > :from", scanIndexForward: false,
                                             options: DynamoDBReadOptions(expressionAttributes: attributes, limit: 7))
            var pager = DynamoDBPager.query(query, on: plane)
            let items = try await pager.items(upTo: 100)
            #expect(items.compactMap { $0["sk"]?.numberValue } == (6...40).reversed().map { DynamoDBNumber($0) })
            #expect(pager.pagesRead >= 5)

            var scan = DynamoDBPager.scan(DynamoDBScanRequest(tableName: table, options: DynamoDBReadOptions(limit: 13)), on: plane)
            #expect(try await scan.items(upTo: 1000).count == 60)

            var statements = DynamoDBStatementPager(DynamoDBExecuteStatementRequest(statement: "SELECT pk, sk FROM \"\(table)\" WHERE pk = ?",
                                                                                     parameters: ["b"]), on: session.client)
            var selected: [DynamoDBItem] = []
            while let page = try await statements.next() { selected += page.items }
            #expect(selected.count == 20 && selected.allSatisfy { $0.names.sorted() == ["pk", "sk"] })
        }
    }

    @Test("Transactions apply all or nothing: a cancelled one says which action failed and why, and sending the same token again is safe")
    func transactions() async throws {
        try await DynamoDBLocalTables.withTable { session, table in
            let plane = session.dataPlane
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: table, item: key("t", 1).merging(["n": .number(DynamoDBNumber(1))])))
            let write = DynamoDBTransactWriteItemsRequest(transactItems: [
                .put(tableName: table, item: key("t", 2)),
                .update(tableName: table, key: key("t", 1), updateExpression: "SET #n = #n + :one",
                        expressionAttributes: DynamoDBExpressionAttributes(names: ["#n": "n"], values: [":one": .number(DynamoDBNumber(1))])),
            ], clientRequestToken: UUID().uuidString)
            _ = try await plane.transactWriteItems(write)
            _ = try await plane.transactWriteItems(write)
            let both = try await plane.transactGetItems(DynamoDBTransactGetItemsRequest(transactItems: [
                DynamoDBTransactGet(tableName: table, key: key("t", 1)), DynamoDBTransactGet(tableName: table, key: key("t", 9)),
            ]))
            #expect(both.items.count == 2 && both.items[0]?["n"] == .number(DynamoDBNumber(2)) && both.items[1] == nil)

            let failing = DynamoDBTransactWriteItemsRequest(transactItems: [
                .put(tableName: table, item: key("t", 3)),
                .conditionCheck(tableName: table, key: key("t", 1), conditionExpression: "#n = :zero",
                                expressionAttributes: DynamoDBExpressionAttributes(names: ["#n": "n"], values: [":zero": .number(DynamoDBNumber(0))]),
                                returnsItemOnConditionFailure: true),
            ])
            let cancelled = await #expect(throws: DynamoDBError.self) { _ = try await plane.transactWriteItems(failing) }
            #expect(cancelled?.code == "TransactionCanceledException")
            #expect(cancelled?.cancellationReasons.map(\.code) == ["None", "ConditionalCheckFailed"])
            #expect(cancelled?.cancellationReasons.last?.item?["n"] == .number(DynamoDBNumber(2)))
            #expect(cancelled?.localizedDescription.contains("action 2 failed its condition") == true)
            #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: table, key: key("t", 3))).item == nil)
        }
    }

    @Test("Tables are listed and described with their keys; DynamoDB's own refusals come back by their type with its words")
    func tablesAndErrors() async throws {
        try await DynamoDBLocalTables.withTable { session, table in
            let names = try await session.client.send(DynamoDBListTablesRequest()).tableNames
            #expect(names.contains(table))
            let description = try await session.client.send(DynamoDBDescribeTableRequest(tableName: table))
            #expect(description.isActive && description.keyAttributeNames == ["pk", "sk"] && description.type(ofAttribute: "sk") == .number)
            let missing = await #expect(throws: DynamoDBError.self) {
                _ = try await session.client.send(DynamoDBDescribeTableRequest(tableName: table + "-gone"))
            }
            #expect(missing?.isNotFound == true)
            let invalid = await #expect(throws: DynamoDBError.self) {
                _ = try await session.dataPlane.getItem(DynamoDBGetItemRequest(tableName: table, key: ["pk": "only"]))
            }
            #expect(invalid?.code == "ValidationException")
            #expect(invalid?.localizedDescription.hasPrefix("DynamoDB refused the request:") == true)
        }
    }
}

private extension DynamoDBItem {
    /// The item with `other`'s attributes added after its own.
    func merging(_ other: DynamoDBItem) -> DynamoDBItem {
        var result = self
        for attribute in other.attributes { result[attribute.name] = attribute.value }
        return result
    }
}

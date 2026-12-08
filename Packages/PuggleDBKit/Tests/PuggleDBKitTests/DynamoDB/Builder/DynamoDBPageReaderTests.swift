import Foundation
import Testing
@testable import PuggleDBKit

/// Pages of a Query, a Scan and a parallel Scan: start keys carried from page to page, empty pages that aren't the
/// last, segments read side by side until each is done.
@Suite("DynamoDB builder: reading pages")
struct DynamoDBPageReaderTests {
    @Test("An empty page with a LastEvaluatedKey isn't the last")
    func emptyPages() async throws {
        let exchange = DynamoDBScriptedExchange([
            .json(#"{"Items":[],"Count":0,"ScannedCount":5,"LastEvaluatedKey":{"id":{"S":"k5"}}}"#),
            .json(#"{"Items":[{"id":{"S":"k6"}}],"Count":1,"ScannedCount":1}"#),
        ])
        let client = DynamoDBUnitTest.client(exchange)
        let request = DynamoDBSavedRequest(tableName: "t", operation: .scan, filterExpression: "#a = :a", names: ["#a": "a"],
                                           values: #"{":a":{"S":"x"}}"#, limit: 5)
        let first = try await DynamoDBPageReader.page(request, settings: .init(), cursor: DynamoDBReadCursor(), on: client)
        #expect(first.items.isEmpty)
        #expect(first.scannedCount == 5)
        #expect(first.hasMore)
        let second = try await DynamoDBPageReader.page(request, settings: .init(), cursor: first.next, on: client)
        #expect(second.items == [["id": "k6"]])
        #expect(!second.hasMore)
        let bodies = exchange.requests.compactMap { DynamoDBUnitTest.object($0.body) }
        #expect(bodies.count == 2)
        #expect(bodies[0]["ExclusiveStartKey"] == nil)
        #expect((bodies[1]["ExclusiveStartKey"] as? NSDictionary) == ["id": ["S": "k5"]])
        #expect(bodies[1]["Limit"] as? Int == 5)
    }

    @Test("A parallel Scan reads each unfinished segment, merging their items in segment order")
    func parallelScan() async throws {
        let exchange = DynamoDBScriptedExchange { request in
            let body = DynamoDBUnitTest.object(request.body) ?? [:]
            let segment = body["Segment"] as? Int ?? -1
            let started = body["ExclusiveStartKey"] != nil
            switch (segment, started) {
            case (0, false): return .json(#"{"Items":[{"id":{"S":"a"}}],"Count":1,"ScannedCount":1,"LastEvaluatedKey":{"id":{"S":"a"}},"ConsumedCapacity":{"TableName":"t","CapacityUnits":0.5}}"#)
            case (1, false): return .json(#"{"Items":[{"id":{"S":"b"}}],"Count":1,"ScannedCount":1,"ConsumedCapacity":{"TableName":"t","CapacityUnits":0.5}}"#)
            default: return .json(#"{"Items":[{"id":{"S":"c"}}],"Count":1,"ScannedCount":1}"#)
            }
        }
        let client = DynamoDBUnitTest.client(exchange)
        let request = DynamoDBSavedRequest(tableName: "t", operation: .scan)
        let settings = DynamoDBPageReader.Settings(segments: 2, returnConsumedCapacity: .total)
        let first = try await DynamoDBPageReader.page(request, settings: settings, cursor: DynamoDBReadCursor(segments: 2), on: client)
        #expect(first.items == [["id": "a"], ["id": "b"]])
        #expect(first.requests == 2)
        #expect(first.consumedCapacity.count == 2)
        #expect(first.next.finished == [false, true])
        let second = try await DynamoDBPageReader.page(request, settings: settings, cursor: first.next, on: client)
        #expect(second.items == [["id": "c"]])
        #expect(second.requests == 1)
        #expect(!second.hasMore)
        let segments = exchange.requests.compactMap { DynamoDBUnitTest.object($0.body) }.map { ($0["Segment"] as? Int, $0["TotalSegments"] as? Int) }
        #expect(segments.map(\.1) == [2, 2, 2])
        #expect(segments.last?.0 == 0)
    }

    @Test("A Query sends its key condition, order and COUNT when counting")
    func queryCount() async throws {
        let exchange = DynamoDBScriptedExchange([.json(#"{"Count":7,"ScannedCount":7}"#)])
        let client = DynamoDBUnitTest.client(exchange)
        let request = DynamoDBSavedRequest(tableName: "orders", operation: .query, keyConditionExpression: "#c = :c", names: ["#c": "customerId"],
                                           values: #"{":c":{"S":"C-1"}}"#, scanIndexForward: false)
        let page = try await DynamoDBPageReader.page(request, settings: .init(select: .count), cursor: DynamoDBReadCursor(), on: client)
        #expect(page.count == 7)
        let body = try #require(exchange.requests.first.flatMap { DynamoDBUnitTest.object($0.body) })
        #expect(body["Select"] as? String == "COUNT")
        #expect(body["ScanIndexForward"] as? Bool == false)
        #expect(body["KeyConditionExpression"] as? String == "#c = :c")
    }

    @Test("A preview shows the operation and its body")
    func preview() {
        let request = DynamoDBDeleteItemRequest(tableName: "orders", key: ["customerId": "C-1", "orderDate": "2026"])
        let text = DynamoDBRequestPreview.text(request)
        #expect(text.hasPrefix("DeleteItem\n{\n  \"TableName\": \"orders\""))
    }
}

@Suite("DynamoDB builder: tables and indexes not ready yet")
struct DynamoDBReadinessTests {
    private static func table(status: String, indexStatus: String = "ACTIVE", backfilling: Bool = false) -> DynamoDBTableDescription {
        var table = DynamoDBRequestBuilderTests.orders
        table.tableStatus = status
        table.globalSecondaryIndexes[0].indexStatus = indexStatus
        table.globalSecondaryIndexes[0].isBackfilling = backfilling
        return table
    }

    @Test("A table that's CREATING, DELETING or without its key says so; ACTIVE and UPDATING tables can be read")
    func tables() {
        #expect(DynamoDBReadiness.notReady(Self.table(status: "CREATING"))?.hasPrefix("“orders” is still being created.") == true)
        #expect(DynamoDBReadiness.notReady(Self.table(status: "DELETING")) == "“orders” is being deleted.")
        #expect(DynamoDBReadiness.notReady(Self.table(status: "INACCESSIBLE_ENCRYPTION_CREDENTIALS"))?.contains("AWS KMS key") == true)
        #expect(DynamoDBReadiness.notReady(Self.table(status: "ARCHIVED")) == "“orders” can’t be read while it’s ARCHIVED.")
        #expect(DynamoDBReadiness.notReady(Self.table(status: "ACTIVE")) == nil)
        #expect(DynamoDBReadiness.notReady(Self.table(status: "UPDATING")) == nil)
    }

    @Test("A global index that's CREATING or backfilling can't be read yet; the table and its other indexes can")
    func indexes() {
        let creating = Self.table(status: "UPDATING", indexStatus: "CREATING")
        #expect(DynamoDBReadiness.notReady(creating, indexName: "status-index")?.hasPrefix("The index “status-index” is still being built.") == true)
        #expect(DynamoDBReadiness.notReady(creating) == nil)
        #expect(DynamoDBReadiness.notReady(creating, indexName: "by-total") == nil)
        let backfilling = Self.table(status: "ACTIVE", indexStatus: "UPDATING", backfilling: true)
        #expect(DynamoDBReadiness.notReady(backfilling, indexName: "status-index") != nil)
        #expect(DynamoDBReadiness.notReady(Self.table(status: "ACTIVE", indexStatus: "UPDATING"), indexName: "status-index") == nil)
    }

    @Test("Errors: a backfilling index says which; ResourceNotFoundException may be a table still being created; others say nothing")
    func errors() {
        let backfilling = DynamoDBError(code: "ValidationException", message: "Cannot read from backfilling global secondary index: by-status")
        #expect(DynamoDBReadiness.sentence(for: backfilling) == DynamoDBReadiness.indexBeingBuilt("by-status"))
        #expect(DynamoDBReadiness.sentence(for: DynamoDBError(code: "ValidationException", message: "Invalid FilterExpression")) == nil)
        #expect(DynamoDBReadiness.mayBeNotReady(DynamoDBError(code: "ResourceNotFoundException", message: "Requested resource not found")))
        #expect(!DynamoDBReadiness.mayBeNotReady(DynamoDBError(code: "ValidationException", message: "x")))
        #expect(!DynamoDBReadiness.mayBeNotReady(CancellationError()))
    }
}

@Suite("DynamoDB builder: saved parallel scans")
struct DynamoDBSavedSegmentsTests {
    @Test("A saved parallel Scan keeps its segments through JSON and a saved query; saves from before segments were kept still open, as one segment")
    func roundTrip() throws {
        let scan = DynamoDBSavedRequest(tableName: "orders", operation: .scan, filterExpression: "#s = :s", names: ["#s": "status"],
                                        values: #"{":s": {"S": "NEW"}}"#, limit: 50, totalSegments: 8)
        let data = try JSONEncoder().encode(scan)
        #expect(try JSONDecoder().decode(DynamoDBSavedRequest.self, from: data) == scan)
        #expect(String(decoding: data, as: UTF8.self).contains(#""totalSegments":8"#))
        let body = QueryBody.dynamoDBRequest(scan)
        #expect(try JSONDecoder().decode(QueryBody.self, from: JSONEncoder().encode(body)) == body)
        #expect(scan.text.hasSuffix("limit: 50\nsegments: 8"))

        // A request read as one writes no segments, as saves did before.
        let single = DynamoDBSavedRequest(tableName: "orders", operation: .scan)
        #expect(!String(decoding: try JSONEncoder().encode(single), as: UTF8.self).contains("totalSegments"))
        #expect(single.text == "Scan orders")

        // JSON saved before the field, alone and in a saved query's body.
        let old = #"{"tableName":"orders","operation":"scan","keyConditionExpression":"","filterExpression":"","#
            + #""projectionExpression":"","names":{},"values":"","consistentRead":false,"scanIndexForward":true,"limit":25}"#
        let read = try JSONDecoder().decode(DynamoDBSavedRequest.self, from: Data(old.utf8))
        #expect(read == DynamoDBSavedRequest(tableName: "orders", operation: .scan, limit: 25))
        #expect(read.totalSegments == nil)
        let oldBody = try JSONDecoder().decode(QueryBody.self, from: Data((#"{"kind":"dynamoDBRequest","dynamoDBRequest":"# + old + "}").utf8))
        #expect(oldBody == .dynamoDBRequest(read))
    }
}

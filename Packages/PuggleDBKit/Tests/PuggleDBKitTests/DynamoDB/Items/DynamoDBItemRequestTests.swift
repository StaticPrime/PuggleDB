import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB item requests")
struct DynamoDBItemRequestTests {
    private func body(_ request: some DynamoDBRequest) throws -> NSDictionary {
        try #require(DynamoDBUnitTest.object(try request.body()))
    }

    private func json(_ text: String) throws -> NSDictionary {
        try #require(DynamoDBUnitTest.object(text))
    }

    @Test("Single-item requests send only what's set, every name and value through placeholders, and never a legacy parameter: catches an empty ExpressionAttributeValues DynamoDB refuses")
    func singleItemBodies() throws {
        let attributes = DynamoDBExpressionAttributes(names: ["#n": "count"], values: [":one": .number(DynamoDBNumber(1))])
        let update = DynamoDBUpdateItemRequest(tableName: "orders", key: ["pk": "p-1"], updateExpression: "ADD #n :one",
                                               options: DynamoDBWriteOptions(conditionExpression: "attribute_exists(pk)", expressionAttributes: attributes,
                                                                             returnValues: .allNew, returnsItemOnConditionFailure: true,
                                                                             returnConsumedCapacity: .total))
        #expect(try body(update) == json("""
            {"TableName":"orders","Key":{"pk":{"S":"p-1"}},"UpdateExpression":"ADD #n :one","ConditionExpression":"attribute_exists(pk)",
             "ExpressionAttributeNames":{"#n":"count"},"ExpressionAttributeValues":{":one":{"N":"1"}},"ReturnValues":"ALL_NEW",
             "ReturnValuesOnConditionCheckFailure":"ALL_OLD","ReturnConsumedCapacity":"TOTAL"}
            """))
        #expect(try body(DynamoDBPutItemRequest(tableName: "orders", item: ["pk": "p-1", "big": .number(try #require(DynamoDBNumber("1.500E3")))]))
            == json(#"{"TableName":"orders","Item":{"pk":{"S":"p-1"},"big":{"N":"1.500E3"}}}"#))
        #expect(try body(DynamoDBDeleteItemRequest(tableName: "orders", key: ["pk": "p-1"])) == json(#"{"TableName":"orders","Key":{"pk":{"S":"p-1"}}}"#))
        let get = DynamoDBGetItemRequest(tableName: "orders", key: ["pk": "p-1"], consistentRead: true, projectionExpression: "#a",
                                         expressionAttributeNames: ["#a": "status"])
        #expect(try body(get) == json(##"{"TableName":"orders","Key":{"pk":{"S":"p-1"}},"ConsistentRead":true,"ProjectionExpression":"#a","ExpressionAttributeNames":{"#a":"status"}}"##))
        for request in [try DynamoDBUnitTest.object(update.body()), try DynamoDBUnitTest.object(get.body())] {
            for legacy in ["AttributesToGet", "KeyConditions", "QueryFilter", "ScanFilter", "Expected", "AttributeUpdates", "ConditionalOperator"] {
                #expect(request?[legacy] == nil)
            }
        }
    }

    @Test("Replies read what came back: the item or none, old or new attributes, capacity and item collection metrics")
    func singleItemReplies() throws {
        #expect(try DynamoDBGetItemRequest.response(from: Data("{}".utf8)).item == nil)
        let get = try DynamoDBGetItemRequest.response(from: Data(#"{"Item":{"pk":{"S":"p-1"}},"ConsumedCapacity":{"TableName":"orders","CapacityUnits":0.5}}"#.utf8))
        #expect(get.item == ["pk": "p-1"])
        #expect(get.consumedCapacity?.total.capacityUnits == 0.5 && get.consumedCapacity?.tableName == "orders")
        let put = try DynamoDBPutItemRequest.response(from: Data(#"{"Attributes":{"pk":{"S":"p-1"},"n":{"N":"2"}}}"#.utf8))
        #expect(put.attributes?["n"] == .number(DynamoDBNumber(2)))
        #expect(throws: DynamoDBError.self) { try DynamoDBGetItemRequest.response(from: Data(#"{"Item":{"pk":{"Q":"x"}}}"#.utf8)) }
        #expect(throws: DynamoDBError.self) { try DynamoDBGetItemRequest.response(from: Data("[1]".utf8)) }
    }

    @Test("Query and Scan pages: the key condition and order, a parallel scan's segment, where the page starts, and what came back with an empty page that isn't the last")
    func queryAndScan() throws {
        let query = DynamoDBQueryRequest(tableName: "orders", keyConditionExpression: "#pk = :pk", scanIndexForward: false,
                                         options: DynamoDBReadOptions(indexName: "byCustomer", filterExpression: "#s = :s",
                                                                      expressionAttributes: DynamoDBExpressionAttributes(names: ["#pk": "customer", "#s": "status"],
                                                                                                                          values: [":pk": "c-1", ":s": "open"]),
                                                                      limit: 10, exclusiveStartKey: ["pk": "p-9"]))
        #expect(try body(query) == json("""
            {"TableName":"orders","KeyConditionExpression":"#pk = :pk","ScanIndexForward":false,"IndexName":"byCustomer","FilterExpression":"#s = :s",
             "ExpressionAttributeNames":{"#pk":"customer","#s":"status"},"ExpressionAttributeValues":{":pk":{"S":"c-1"},":s":{"S":"open"}},"Limit":10,
             "ExclusiveStartKey":{"pk":{"S":"p-9"}}}
            """))
        #expect(try body(DynamoDBScanRequest(tableName: "orders", segment: 1, totalSegments: 4, options: DynamoDBReadOptions(select: .count)))
            == json(#"{"TableName":"orders","Segment":1,"TotalSegments":4,"Select":"COUNT"}"#))
        let page = try DynamoDBQueryRequest.response(from: Data(#"{"Items":[],"Count":0,"ScannedCount":100,"LastEvaluatedKey":{"pk":{"S":"p-100"}}}"#.utf8))
        #expect(page.items.isEmpty && page.count == 0 && page.scannedCount == 100 && page.hasMore)
    }

    @Test("The pager reads on past empty pages until a page has no LastEvaluatedKey, each from the last one's key: catches paging that stops at the first empty page")
    func pager() async throws {
        let exchange = DynamoDBScriptedExchange([
            .checked(#"{"Items":[{"pk":{"S":"a"}}],"Count":1,"ScannedCount":1,"LastEvaluatedKey":{"pk":{"S":"a"}}}"#),
            .checked(#"{"Items":[],"Count":0,"ScannedCount":50,"LastEvaluatedKey":{"pk":{"S":"m"}}}"#),
            .checked(#"{"Items":[{"pk":{"S":"x"}},{"pk":{"S":"y"}}],"Count":2,"ScannedCount":2}"#),
        ])
        var pager = DynamoDBPager.scan(DynamoDBScanRequest(tableName: "orders"), on: DynamoDBUnitTest.client(exchange))
        let items = try await pager.items(upTo: 10)
        #expect(items.compactMap { $0["pk"]?.stringValue } == ["a", "x", "y"])
        #expect(pager.isFinished && pager.pagesRead == 3)
        #expect(try await pager.next() == nil)
        let starts = exchange.requests.map { DynamoDBUnitTest.object($0.body)?["ExclusiveStartKey"] as? NSDictionary }
        #expect(starts == [nil, try json(#"{"pk":{"S":"a"}}"#), try json(#"{"pk":{"S":"m"}}"#)])
    }

    @Test("PartiQL pages go on with NextToken, the same statement and parameters each time; a statement's kind decides whether it writes")
    func statements() async throws {
        let exchange = DynamoDBScriptedExchange([
            .checked(#"{"Items":[{"pk":{"S":"a"}}],"NextToken":"t-1"}"#),
            .checked(#"{"Items":[{"pk":{"S":"b"}}]}"#),
        ])
        var pager = DynamoDBStatementPager(DynamoDBExecuteStatementRequest(statement: "SELECT * FROM orders WHERE pk > ?", parameters: ["0"]),
                                           on: DynamoDBUnitTest.client(exchange))
        #expect(try await pager.next()?.items == [["pk": "a"]])
        #expect(try await pager.next()?.items == [["pk": "b"]])
        #expect(try await pager.next() == nil)
        #expect(exchange.requests.map { DynamoDBUnitTest.object($0.body)?["NextToken"] as? String } == [nil, "t-1"])
        #expect(exchange.requests.allSatisfy { DynamoDBUnitTest.object($0.body)?["Parameters"] as? NSArray == [["S": "0"]] as NSArray })
        #expect(!DynamoDBExecuteStatementRequest(statement: "  select * from orders").isWrite)
        for statement in ["INSERT INTO orders VALUE {'pk': 'a'}", "update orders SET n = 1 WHERE pk = 'a'", "DELETE FROM orders WHERE pk = 'a'"] {
            #expect(DynamoDBExecuteStatementRequest(statement: statement).isWrite, "\(statement)")
        }
    }

    @Test("Batches are split into requests DynamoDB takes and send leftovers again with growing waits until none are left: catches UnprocessedItems dropped with a 200")
    func batchWrites() async throws {
        let writes = (0..<30).map { DynamoDBWriteRequest.put(item: ["pk": .string("p-\($0)")]) }
        let leftover = #"{"UnprocessedItems":{"orders":[{"PutRequest":{"Item":{"pk":{"S":"p-0"}}}}]}}"#
        let exchange = DynamoDBScriptedExchange([.checked(leftover), .checked(#"{"UnprocessedItems":{}}"#), .checked("{}")])
        let waits = LockedValue<[Duration]>([])
        let written = LockedValue(0)
        let policy = DynamoDBBatchPolicy(sleep: { duration in waits.withLock { $0.append(duration) } })
        _ = try await DynamoDBBatches.writeAll(["orders": writes], on: DynamoDBUnitTest.client(exchange), policy: policy,
                                               progress: { count in written.withLock { $0 += count } })
        let sizes = exchange.requests.map { (DynamoDBUnitTest.object($0.body)?["RequestItems"] as? NSDictionary)?["orders"] as? NSArray }.map { $0?.count ?? 0 }
        #expect(sizes == [25, 1, 5])
        #expect(waits.value.count == 1)
        #expect(written.value == 30)
    }

    @Test("Batch reads chunk at 100 keys, keep each table's settings, ask again for unprocessed keys, and give up with a sentence when nothing moves")
    func batchReads() async throws {
        let keys = (0..<150).map { index -> DynamoDBItem in ["pk": .string("p-\(index)")] }
        let exchange = DynamoDBScriptedExchange { request in
            let object = DynamoDBUnitTest.object(request.body)
            let orders = (object?["RequestItems"] as? NSDictionary)?["orders"] as? NSDictionary
            let count = (orders?["Keys"] as? NSArray)?.count ?? 0
            #expect(orders?["ConsistentRead"] as? Bool == true)
            return .checked(#"{"Responses":{"orders":["# + Array(repeating: #"{"pk":{"S":"x"}}"#, count: count).joined(separator: ",") + "]}}")
        }
        let reply = try await DynamoDBBatches.getAll(["orders": DynamoDBKeysAndAttributes(keys: keys, consistentRead: true)], on: DynamoDBUnitTest.client(exchange),
                                                     policy: DynamoDBBatchPolicy(sleep: { _ in }))
        #expect(reply.responses["orders"]?.count == 150)
        #expect(exchange.operations.count == 2)

        let stuck = DynamoDBScriptedExchange([.checked(#"{"Responses":{},"UnprocessedKeys":{"orders":{"Keys":[{"pk":{"S":"p-1"}}]}}}"#)])
        await #expect {
            _ = try await DynamoDBBatches.getAll(["orders": DynamoDBKeysAndAttributes(keys: [["pk": "p-1"]])], on: DynamoDBUnitTest.client(stuck),
                                                 policy: DynamoDBBatchPolicy(maxRoundsWithoutProgress: 3, sleep: { _ in }))
        } throws: { error in
            (error as? DynamoDBError)?.code == "PuggleDB.Unprocessed"
        }
        #expect(stuck.operations.count == 3)
    }

    @Test("Transactions send their token, which makes them safe to send again, and read items in request order with gaps for missing ones")
    func transactions() throws {
        let write = DynamoDBTransactWriteItemsRequest(transactItems: [
            .update(tableName: "orders", key: ["pk": "p-1"], updateExpression: "SET #s = :s",
                    expressionAttributes: DynamoDBExpressionAttributes(names: ["#s": "status"], values: [":s": "paid"])),
            .delete(tableName: "carts", key: ["pk": "c-1"]),
        ], clientRequestToken: "t-1")
        #expect(write.isIdempotent)
        #expect(!DynamoDBTransactWriteItemsRequest(transactItems: [], clientRequestToken: nil).isIdempotent)
        #expect(try body(write) == json("""
            {"TransactItems":[{"Update":{"TableName":"orders","Key":{"pk":{"S":"p-1"}},"UpdateExpression":"SET #s = :s",
             "ExpressionAttributeNames":{"#s":"status"},"ExpressionAttributeValues":{":s":{"S":"paid"}}}},
             {"Delete":{"TableName":"carts","Key":{"pk":{"S":"c-1"}}}}],"ClientRequestToken":"t-1"}
            """))
        let reply = try DynamoDBTransactGetItemsRequest.response(from: Data(#"{"Responses":[{"Item":{"pk":{"S":"a"}}},{}]}"#.utf8))
        #expect(reply.items == [["pk": "a"], nil])
    }

    @Test("A table's description reads its keys, indexes and status, and keeps the whole reply for what later areas read")
    func describeTable() throws {
        let text = #"""
        {"Table":{"TableName":"orders","TableStatus":"ACTIVE","ItemCount":12,"TableSizeBytes":3400,
         "KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"sk","KeyType":"RANGE"}],
         "AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"},{"AttributeName":"sk","AttributeType":"N"}],
         "GlobalSecondaryIndexes":[{"IndexName":"bySk","KeySchema":[{"AttributeName":"sk","KeyType":"HASH"}],"Projection":{"ProjectionType":"KEYS_ONLY"},
         "IndexStatus":"ACTIVE"}],"TableClassSummary":{"TableClass":"STANDARD"}}}
        """#
        let table = try DynamoDBDescribeTableRequest.response(from: Data(text.utf8))
        #expect(table.tableName == "orders" && table.isActive)
        #expect(table.partitionKey == "pk" && table.sortKey == "sk")
        #expect(table.keyAttributeNames == ["pk", "sk"])
        #expect(table.type(ofAttribute: "sk") == .number)
        #expect(table.index(named: "bySk")?.keySchema.first?.attributeName == "sk")
        #expect(String(decoding: table.raw, as: UTF8.self).contains("TableClassSummary"))
    }
}

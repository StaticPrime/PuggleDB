import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DAX: the data plane against an in-process cluster")
struct DAXDataPlaneTests {
    static let leader = DAXEndpoint(nodeID: 1, hostname: "node-a", address: "10.0.0.1", port: 8111, role: .leader, availabilityZone: "us-east-1a",
                                    leaderSessionID: 7)
    static let replica = DAXEndpoint(nodeID: 2, hostname: "node-b", address: "10.0.0.2", port: 8111, role: .replica, availabilityZone: "us-east-1b",
                                     leaderSessionID: 7)

    /// A cluster of a primary and a replica with two tables: Books (Id) and Events (pk, sk as a number).
    static func fakeCluster() -> DAXFakeCluster {
        let fake = DAXFakeCluster()
        fake.endpoints = [leader, replica]
        fake.addTable("Books", partition: ("Id", .string))
        fake.addTable("Events", partition: ("pk", .string), sort: ("sk", .number))
        return fake
    }

    static func dataPlane(_ fake: DAXFakeCluster, readOnly: Bool = false, maxAttempts: Int = 3, requestTimeout: Duration = .seconds(5)) async throws
        -> DAXDataPlane {
        let cluster = try await DAXCluster.discover(host: "cluster.example", port: 8111, usesTLS: false,
                                                    settings: fake.settings(requestTimeout: requestTimeout))
        let profile = DynamoDBProfile(deployment: .dax, region: "us-east-1", isReadOnly: readOnly, maxAttempts: maxAttempts)
        return DAXDataPlane(cluster: cluster, profile: profile, credentials: DAXTestCredentials(), region: "us-east-1",
                            clusterEndpoint: "cluster.example:8111", sleep: { _ in })
    }

    static let book: DynamoDBItem = [
        "Id": .string("b1"), "Title": .string("Dune"), "Year": .number(DynamoDBNumber(1965)), "Pages": .number(DynamoDBNumber(412)),
        "Tags": .list([.string("sf"), .string("classic")]), "Info": .map(["Pages": .number(DynamoDBNumber(412)), "Cover": .binary(Data([1, 2]))]),
        "Genres": .stringSet(["sf"]), "Sold": .bool(true), "Note": .null,
    ]

    @Test("Discovery finds the nodes; writes go to the primary, reads to any node; each connection opens with the preamble and authorizes")
    func discoveryAndRouting() async throws {
        let fake = Self.fakeCluster()
        let plane = try await Self.dataPlane(fake)
        let status = await plane.status()
        #expect(status.nodes == [Self.leader, Self.replica])
        #expect(!status.isSingleEndpoint)
        #expect(status.clusterEndpoint == "cluster.example:8111")

        _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: Self.book))
        for _ in 0..<12 { _ = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")])) }
        let puts = fake.locked { fake.received.filter { $0.method == .putItem }.map(\.place) }
        #expect(puts == ["10.0.0.1:8111"])
        let gets = Set(fake.locked { fake.received.filter { $0.method == .getItem }.map(\.place) })
        #expect(gets.isSubset(of: ["10.0.0.1:8111", "10.0.0.2:8111"]))

        let preambles = fake.locked { fake.preambles }
        #expect(preambles.allSatisfy { $0.userAgent == DAXProtocol.userAgent })
        #expect(preambles.allSatisfy { $0.session.text.flatMap { Int64($0) } != nil })
        let authorizations = fake.locked { fake.authorizations }
        #expect(!authorizations.isEmpty)
        #expect(authorizations.allSatisfy { $0.keyID == "AKIDEXAMPLE" && $0.stringToSign.contains("/us-east-1/dax/aws4_request\n") && $0.token == nil })
        // One authorization per connection, not per request.
        #expect(authorizations.count <= preambles.count)
        await plane.close()
        await plane.close()
    }

    @Test("When the nodes' own addresses don't answer, every request goes to the cluster endpoint")
    func singleEndpoint() async throws {
        let fake = Self.fakeCluster()
        fake.unreachable = ["10.0.0.1", "10.0.0.2"]
        let plane = try await Self.dataPlane(fake)
        let status = await plane.status()
        #expect(status.isSingleEndpoint)
        #expect(status.nodes.map(\.address) == ["cluster.example"])
        _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: Self.book))
        #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")])).item == Self.book)
        #expect(Set(fake.locked { fake.received.filter { $0.method != .endpoints }.map(\.place) }) == ["cluster.example:8111"])
    }

    @Test("Items: put, get, projections, updates with each return value, conditions and deletes")
    func items() async throws {
        let fake = Self.fakeCluster()
        let plane = try await Self.dataPlane(fake)
        let key: DynamoDBItem = ["Id": .string("b1")]
        #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: key)).item == nil)
        let put = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: Self.book, options: DynamoDBWriteOptions(returnValues: .allOld)))
        #expect(put.attributes == nil)
        #expect(fake.item(key, in: "Books") == Self.book)

        let read = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: key, consistentRead: true, returnConsumedCapacity: .total))
        #expect(read.item == Self.book)
        #expect(read.item?.attributes.first?.name == "Id")
        #expect(read.consumedCapacity == DynamoDBConsumedCapacity(tableName: "Books", total: DynamoDBCapacity(capacityUnits: 0.5),
                                                                  table: DynamoDBCapacity(capacityUnits: 0.5)))

        let projected = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: key, projectionExpression: "Title, Tags[1], #i.Pages, #m",
                                                                       expressionAttributeNames: ["#i": "Info", "#m": "Missing"]))
        #expect(projected.item == ["Title": .string("Dune"), "Tags": .list([.string("classic")]), "Info": .map(["Pages": .number(DynamoDBNumber(412))])])

        let attributes = DynamoDBExpressionAttributes(values: [":one": .number(DynamoDBNumber(1))])
        let updatedNew = try await plane.updateItem(DynamoDBUpdateItemRequest(
            tableName: "Books", key: key, updateExpression: "SET Pages = Pages + :one",
            options: DynamoDBWriteOptions(expressionAttributes: attributes, returnValues: .updatedNew)))
        #expect(updatedNew.attributes == ["Pages": .number(DynamoDBNumber(413))])
        let allNew = try await plane.updateItem(DynamoDBUpdateItemRequest(
            tableName: "Books", key: key, updateExpression: "REMOVE Tags", options: DynamoDBWriteOptions(returnValues: .allNew)))
        var expected = Self.book
        expected["Pages"] = .number(DynamoDBNumber(413))
        expected["Tags"] = nil
        #expect(allNew.attributes == expected)
        let updatedOld = try await plane.updateItem(DynamoDBUpdateItemRequest(
            tableName: "Books", key: key, updateExpression: "SET Pages = :one", options: DynamoDBWriteOptions(expressionAttributes: attributes, returnValues: .updatedOld)))
        #expect(updatedOld.attributes == ["Pages": .number(DynamoDBNumber(413))])

        do {
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: Self.book,
                                                               options: DynamoDBWriteOptions(conditionExpression: "attribute_not_exists(Id)")))
            Issue.record("The condition didn't fail")
        } catch let error as DynamoDBError {
            #expect(error.isConditionFailure)
            #expect(error.service == .daxManagement)
            #expect(error.operation == "PutItem")
            #expect(error.region == "us-east-1")
        }
        let deleted = try await plane.deleteItem(DynamoDBDeleteItemRequest(tableName: "Books", key: key, options: DynamoDBWriteOptions(returnValues: .allOld)))
        #expect(deleted.attributes?["Title"] == .string("Dune"))
        #expect(fake.item(key, in: "Books") == nil)
        // An item with no attributes besides its key uses the empty list, with no call to name it.
        _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: key))
        #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: key)).item == key)
    }

    @Test("Query and Scan: key conditions, both directions, limits and start keys, filters, projections and counts")
    func pages() async throws {
        let fake = Self.fakeCluster()
        for number in 1...10 {
            fake.put(["pk": .string("p"), "sk": .number(DynamoDBNumber(number)), "even": .bool(number % 2 == 0)], in: "Events")
        }
        fake.put(["pk": .string("q"), "sk": .number(DynamoDBNumber("-2.5")!)], in: "Events")
        let plane = try await Self.dataPlane(fake)
        let values = DynamoDBExpressionAttributes(values: [":p": .string("p"), ":a": .number(DynamoDBNumber(2)), ":b": .number(DynamoDBNumber(8))])
        var request = DynamoDBQueryRequest(tableName: "Events", keyConditionExpression: "pk = :p AND sk BETWEEN :a AND :b",
                                           options: DynamoDBReadOptions(expressionAttributes: values, limit: 3))
        var numbers: [String] = []
        var pages = 0
        while true {
            let page = try await plane.query(request)
            pages += 1
            numbers += page.items.compactMap { $0["sk"]?.numberValue?.text }
            guard let last = page.lastEvaluatedKey else { break }
            #expect(last == ["pk": .string("p"), "sk": page.items.last!["sk"]!])
            request.options.exclusiveStartKey = last
        }
        #expect(numbers == ["2", "3", "4", "5", "6", "7", "8"])
        #expect(pages == 3)

        let backwards = try await plane.query(DynamoDBQueryRequest(tableName: "Events", keyConditionExpression: "pk = :p", scanIndexForward: false,
                                                                   options: DynamoDBReadOptions(expressionAttributes: DynamoDBExpressionAttributes(values: [":p": .string("p")]))))
        #expect(backwards.items.first?["sk"] == .number(DynamoDBNumber(10)))
        let negative = try await plane.query(DynamoDBQueryRequest(tableName: "Events", keyConditionExpression: "pk = :q",
                                                                  options: DynamoDBReadOptions(expressionAttributes: DynamoDBExpressionAttributes(values: [":q": .string("q")]))))
        #expect(negative.items == [["pk": .string("q"), "sk": .number(DynamoDBNumber("-2.5")!)]])

        let filtered = try await plane.scan(DynamoDBScanRequest(tableName: "Events", options: DynamoDBReadOptions(
            filterExpression: "even = :t", projectionExpression: "sk", expressionAttributes: DynamoDBExpressionAttributes(values: [":t": .bool(true)]))))
        #expect(filtered.items.map { $0["sk"]?.numberValue?.text } == ["2", "4", "6", "8", "10"])
        #expect(filtered.items.allSatisfy { $0.count == 1 })
        #expect(filtered.scannedCount == 11)
        let counted = try await plane.scan(DynamoDBScanRequest(tableName: "Events", options: DynamoDBReadOptions(select: .count)))
        #expect(counted.items.isEmpty)
        #expect(counted.count == 11)
    }

    @Test("Batches: BatchGetItem with the keys it didn't read, and BatchWriteItem's puts and deletes")
    func batches() async throws {
        let fake = Self.fakeCluster()
        fake.batchGetLimit = 2
        let plane = try await Self.dataPlane(fake)
        let written = try await plane.batchWriteItem(DynamoDBBatchWriteItemRequest(requestItems: [
            "Books": [.put(item: Self.book), .put(item: ["Id": .string("b2"), "Title": .string("Emma")]), .put(item: ["Id": .string("b3")])],
            "Events": [.put(item: ["pk": .string("p"), "sk": .number(DynamoDBNumber(1))])],
        ]))
        #expect(written.unprocessedItems.isEmpty)
        _ = try await plane.batchWriteItem(DynamoDBBatchWriteItemRequest(requestItems: ["Books": [.delete(key: ["Id": .string("b3")])]]))
        #expect(fake.item(["Id": .string("b3")], in: "Books") == nil)

        let keys: [DynamoDBItem] = [["Id": .string("b1")], ["Id": .string("b2")], ["Id": .string("b3")]]
        let reply = try await plane.batchGetItem(DynamoDBBatchGetItemRequest(requestItems: [
            "Books": DynamoDBKeysAndAttributes(keys: keys, consistentRead: true),
        ]))
        #expect(reply.responses["Books"]?.count == 2)
        #expect(reply.responses["Books"]?.contains(Self.book) == true)
        #expect(reply.unprocessedKeys["Books"]?.keys == [["Id": .string("b3")]])
        #expect(reply.unprocessedKeys["Books"]?.consistentRead == true)

        let projected = try await plane.batchGetItem(DynamoDBBatchGetItemRequest(requestItems: [
            "Books": DynamoDBKeysAndAttributes(keys: [["Id": .string("b2")]], projectionExpression: "Title"),
        ]))
        #expect(projected.responses["Books"] == [["Title": .string("Emma")]])
    }

    @Test("Transactions: TransactGetItems, TransactWriteItems, and a cancelled transaction's reasons with the item as it was")
    func transactions() async throws {
        let fake = Self.fakeCluster()
        fake.put(Self.book, in: "Books")
        let plane = try await Self.dataPlane(fake)
        _ = try await plane.transactWriteItems(DynamoDBTransactWriteItemsRequest(transactItems: [
            .put(tableName: "Books", item: ["Id": .string("b2"), "Title": .string("Emma")], conditionExpression: "attribute_not_exists(Id)"),
            .update(tableName: "Books", key: ["Id": .string("b1")], updateExpression: "SET Title = :t",
                    expressionAttributes: DynamoDBExpressionAttributes(values: [":t": .string("Dune Messiah")])),
            .delete(tableName: "Events", key: ["pk": .string("none"), "sk": .number(DynamoDBNumber(0))]),
        ]))
        let read = try await plane.transactGetItems(DynamoDBTransactGetItemsRequest(transactItems: [
            DynamoDBTransactGet(tableName: "Books", key: ["Id": .string("b1")], projectionExpression: "Title"),
            DynamoDBTransactGet(tableName: "Books", key: ["Id": .string("b2")]),
            DynamoDBTransactGet(tableName: "Books", key: ["Id": .string("b9")]),
        ]))
        #expect(read.items == [["Title": .string("Dune Messiah")], ["Id": .string("b2"), "Title": .string("Emma")], nil])
        // The token is sent with every try.
        #expect(fake.locked { fake.received.contains { $0.method == .transactWriteItems } })

        do {
            _ = try await plane.transactWriteItems(DynamoDBTransactWriteItemsRequest(transactItems: [
                .conditionCheck(tableName: "Books", key: ["Id": .string("b9")], conditionExpression: "attribute_not_exists(Id)"),
                .conditionCheck(tableName: "Books", key: ["Id": .string("b2")], conditionExpression: "attribute_not_exists(Id)",
                                returnsItemOnConditionFailure: true),
            ]))
            Issue.record("The transaction wasn't cancelled")
        } catch let error as DynamoDBError {
            #expect(error.code == "TransactionCanceledException")
            #expect(error.cancellationReasons.map(\.code) == ["None", "ConditionalCheckFailed"])
            #expect(error.cancellationReasons[1].item == ["Id": .string("b2"), "Title": .string("Emma")])
        }
    }

    @Test("Throttling and the cluster's faults are tried again on another node; ambiguous writes and a missing table aren't")
    func retries() async throws {
        let fake = Self.fakeCluster()
        fake.put(Self.book, in: "Books")
        let plane = try await Self.dataPlane(fake)
        let throttled = DAXServerError(codes: [4, 37, 38, 39, 50], message: "Rate exceeded")
        fake.locked { fake.scriptedErrors[.getItem] = [throttled, DAXServerError(codes: [1, 37, 38, 47], message: "try again")] }
        #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")])).item == Self.book)
        let places = fake.locked { fake.received.filter { $0.method == .getItem }.map(\.place) }
        #expect(places.count == 3)
        #expect(places[0] != places[1] && places[1] != places[2])

        fake.locked { fake.scriptedErrors[.putItem] = [DAXServerError(codes: [1, 37, 38, 53], message: "maybe written")] }
        await #expect(throws: DynamoDBError.self) { try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: Self.book)) }
        #expect(fake.methods().filter { $0 == .putItem }.count == 1)

        fake.locked { fake.scriptedErrors[.getItem] = Array(repeating: throttled, count: 5) }
        do {
            _ = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")]))
            Issue.record("Throttling didn't outlast the tries")
        } catch let error as DynamoDBError {
            #expect(error.isThrottling)
            #expect(error.errorDescription?.contains("DynamoDB Accelerator (DAX) is throttling") == true)
        }
        fake.locked { fake.scriptedErrors[.getItem] = [] }

        do {
            _ = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Nope", key: ["Id": .string("b1")]))
            Issue.record("A missing table was found")
        } catch let error as DynamoDBError {
            #expect(error.isNotFound)
        }
    }

    @Test("A refused authorization authorizes again; a node that doesn't answer in time is given up on")
    func authorizationAndTimeouts() async throws {
        let fake = Self.fakeCluster()
        fake.put(Self.book, in: "Books")
        let plane = try await Self.dataPlane(fake, maxAttempts: 1, requestTimeout: .milliseconds(300))
        let before = fake.locked { fake.authorizations.count }
        fake.locked { fake.scriptedErrors[.getItem] = [DAXServerError(codes: [4, 23, 31, 33], message: "Authentication required")] }
        #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")])).item == Self.book)
        #expect(fake.locked { fake.authorizations.count } > before)

        fake.locked { fake.silentMethods = [.scan] }
        do {
            _ = try await plane.scan(DynamoDBScanRequest(tableName: "Books"))
            Issue.record("A silent node answered")
        } catch let error as DynamoDBError {
            #expect(error.code == "PuggleDB.ConnectionLost")
            #expect(error.message.contains("didn’t answer within"))
        }
        fake.locked { fake.silentMethods = [] }
        #expect(try await plane.scan(DynamoDBScanRequest(tableName: "Books")).items == [Self.book])
    }

    @Test("A read-only connection refuses writes before sending them; requests that don't fit the key are refused in DynamoDB's words")
    func refusals() async throws {
        let fake = Self.fakeCluster()
        let plane = try await Self.dataPlane(fake, readOnly: true)
        do {
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: Self.book))
            Issue.record("A read-only connection wrote")
        } catch let error as DynamoDBError {
            #expect(error.code == "PuggleDB.ReadOnly")
        }
        #expect(!fake.methods().contains(.putItem))
        do {
            _ = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Title": .string("Dune")]))
            Issue.record("A key without the partition key was sent")
        } catch let error as DynamoDBError {
            #expect(error.code == "ValidationException")
            #expect(error.message == "The provided key element does not match the schema")
        }
        #expect(!fake.methods().contains(.getItem))
    }
}

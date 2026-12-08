@testable import DynamoDBStandIn
import Foundation
import Testing
@testable import PuggleDBKit

/// A table of the builder suite's own on the run's DynamoDB local: a string partition key `pk`, a number sort key `sk`
/// and a global index `by-status` (`status`, `sk`), on demand, deleted afterwards however the test ends.
enum DynamoDBBuilderLiveTable {
    static func session() async throws -> DynamoDBSession {
        let profile = DynamoDBProfile(name: "Live", deployment: .local, endpointURL: DynamoDBLive.localURL ?? "",
                                      aws: AWSConnectionSettings(keys: .localPlaceholder(accessKeyID: DynamoDBLive.localAccessKeyID)))
        return try await DynamoDBConnector().connect(profile: profile, secrets: ConnectionSecrets())
    }

    /// The table as `DescribeTable` would say, for the builder's targets and the changes' checks.
    static func description(_ name: String) -> DynamoDBTableDescription {
        var table = DynamoDBTableDescription(tableName: name)
        table.keySchema = [DynamoDBKeyElement(attributeName: "pk", keyType: .hash), DynamoDBKeyElement(attributeName: "sk", keyType: .range)]
        table.attributeDefinitions = [
            DynamoDBAttributeDefinition(attributeName: "pk", attributeType: .string),
            DynamoDBAttributeDefinition(attributeName: "sk", attributeType: .number),
            DynamoDBAttributeDefinition(attributeName: "status", attributeType: .string),
        ]
        var index = DynamoDBIndexDescription(indexName: "by-status", keySchema: [
            DynamoDBKeyElement(attributeName: "status", keyType: .hash), DynamoDBKeyElement(attributeName: "sk", keyType: .range),
        ])
        index.projection = DynamoDBProjection(projectionType: .all)
        table.globalSecondaryIndexes = [index]
        return table
    }

    static func with(_ body: (DynamoDBSession, DynamoDBTableDescription) async throws -> Void) async throws {
        let session = try await session()
        let name = DynamoDBLive.tableName("items")
        _ = try await session.client.send(DynamoDBBuilderLiveCreateTable(tableName: name))
        do {
            try await body(session, description(name))
        } catch {
            _ = try? await session.client.send(DynamoDBBuilderLiveDeleteTable(tableName: name))
            await session.close()
            throw error
        }
        _ = try await session.client.send(DynamoDBBuilderLiveDeleteTable(tableName: name))
        await session.close()
    }
}

/// CreateTable for the builder suite's tables (the Tables area brings the real request).
struct DynamoDBBuilderLiveCreateTable: DynamoDBRequest {
    static let service = DynamoDBService.dynamoDB
    static let operation = "CreateTable"
    var tableName: String
    var isWrite: Bool { true }

    func body() throws -> Data {
        Data(#"""
        {"TableName":"\#(tableName)","BillingMode":"PAY_PER_REQUEST",
         "KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"sk","KeyType":"RANGE"}],
         "AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"},{"AttributeName":"sk","AttributeType":"N"},
                                 {"AttributeName":"status","AttributeType":"S"}],
         "GlobalSecondaryIndexes":[{"IndexName":"by-status","KeySchema":[{"AttributeName":"status","KeyType":"HASH"},
                                                                       {"AttributeName":"sk","KeyType":"RANGE"}],
                                    "Projection":{"ProjectionType":"ALL"}}]}
        """#.utf8)
    }

    static func response(from data: Data) throws -> Data { data }
}

/// DeleteTable for the builder suite's tables.
struct DynamoDBBuilderLiveDeleteTable: DynamoDBRequest {
    static let service = DynamoDBService.dynamoDB
    static let operation = "DeleteTable"
    var tableName: String
    var isWrite: Bool { true }

    func body() throws -> Data {
        Data(#"{"TableName":"\#(tableName)"}"#.utf8)
    }

    static func response(from data: Data) throws -> Data { data }
}

@Suite("Live: the table tab's requests on DynamoDB local", .serialized, .enabled(if: DynamoDBLive.hasLocal), .timeLimit(.minutes(2)))
struct DynamoDBBuilderLiveTests {
    /// Items of every kind the filters look at: strings with letters outside ASCII, sets, lists, maps, missing attributes.
    private static let items: [DynamoDBItem] = (1...12).map { index in
        var attributes: [DynamoDBAttribute] = [
            DynamoDBAttribute(name: "pk", value: .string(index <= 8 ? "a" : "b")),
            DynamoDBAttribute(name: "sk", value: .number(DynamoDBNumber(index))),
            DynamoDBAttribute(name: "status", value: .string(["NEW", "SHIPPED", "DONE"][index % 3])),
        ]
        if index % 2 == 0 { attributes.append(DynamoDBAttribute(name: "total", value: .number(DynamoDBNumber("\(index).5")!))) }
        if let name = [1: "Ålesund", 5: "café", 9: "naïve 😀"][index] { attributes.append(DynamoDBAttribute(name: "name", value: .string(name))) }
        if index % 3 == 0 { attributes.append(DynamoDBAttribute(name: "tags", value: .stringSet(["x", "y\(index)"]))) }
        if index % 5 == 0 { attributes.append(DynamoDBAttribute(name: "lines", value: .list([.string("bed"), .number(DynamoDBNumber(index))]))) }
        if index == 7 { attributes.append(DynamoDBAttribute(name: "address", value: .map(["city": "Nelson", "zip": .null]))) }
        return DynamoDBItem(attributes)
    }

    private static func put(_ items: [DynamoDBItem], into table: String, on plane: any DynamoDBDataPlane) async throws {
        _ = try await DynamoDBBatches.writeAll([table: items.map { DynamoDBWriteRequest.put(item: $0) }], on: plane)
    }

    /// Every page of a request, read as the tab reads them.
    private static func readAll(_ request: DynamoDBSavedRequest, segments: Int = 1, on plane: any DynamoDBDataPlane) async throws
        -> (items: [DynamoDBItem], pages: [Int]) {
        var cursor = DynamoDBReadCursor(segments: segments)
        var items: [DynamoDBItem] = []
        var pages: [Int] = []
        repeat {
            let page = try await DynamoDBPageReader.page(request, settings: DynamoDBPageReader.Settings(segments: segments), cursor: cursor, on: plane)
            items += page.items
            pages.append(page.items.count)
            cursor = page.next
        } while !cursor.isFinished
        return (items, pages)
    }

    private static func keyText(_ item: DynamoDBItem) -> String {
        "\(item["pk"].map { DynamoDBValueText.cell($0) } ?? "")/\(item["sk"].map { DynamoDBValueText.cell($0) } ?? "")"
    }

    @Test("Filters built in the builder select on DynamoDB local exactly the items the tab's own evaluator says they match")
    func filtersAgree() async throws {
        try await DynamoDBBuilderLiveTable.with { session, table in
            let plane = session.dataPlane
            try await Self.put(Self.items, into: table.tableName, on: plane)
            let target = try #require(DynamoDBReadTarget(table: table))
            let filters: [(String, [String: String], [String: DynamoDBValue])] = [
                ("#t <> :v", ["#t": "total"], [":v": .number(DynamoDBNumber("2.5")!)]),
                ("NOT (#t = :v)", ["#t": "total"], [":v": .number(DynamoDBNumber("2.5")!)]),
                ("size(#n) = :v", ["#n": "name"], [":v": .number(DynamoDBNumber(5))]),
                ("size(#n) = :v", ["#n": "name"], [":v": .number(DynamoDBNumber(7))]),
                ("size(#n) = :v", ["#n": "name"], [":v": .number(DynamoDBNumber(4))]),
                ("size(#n) = :v", ["#n": "name"], [":v": .number(DynamoDBNumber(8))]),
                ("size(#n) > :v", ["#n": "name"], [":v": .number(DynamoDBNumber(5))]),
                ("contains(#g, :v)", ["#g": "tags"], [":v": "x"]),
                ("contains(#n, :v)", ["#n": "name"], [":v": "é"]),
                ("begins_with(#n, :v)", ["#n": "name"], [":v": "Å"]),
                ("#n < :v", ["#n": "name"], [":v": "b"]),
                ("#n > :v", ["#n": "name"], [":v": "pa"]),
                ("attribute_type(#l, :v)", ["#l": "lines"], [":v": "L"]),
                ("size(#l) = :v", ["#l": "lines"], [":v": .number(DynamoDBNumber(2))]),
                ("#l[1] >= :v", ["#l": "lines"], [":v": .number(DynamoDBNumber(10))]),
                ("#a.#c = :v", ["#a": "address", "#c": "city"], [":v": "Nelson"]),
                ("attribute_type(#a.#z, :v)", ["#a": "address", "#z": "zip"], [":v": "NULL"]),
                ("#s IN (:a, :b)", ["#s": "status"], [":a": "NEW", ":b": "DONE"]),
                ("#t BETWEEN :a AND :b", ["#t": "total"], [":a": .number(DynamoDBNumber(4)), ":b": .number(DynamoDBNumber(9))]),
                ("attribute_not_exists(#t) OR #s = :s", ["#t": "total", "#s": "status"], [":s": "SHIPPED"]),
                ("size(#g) > :v", ["#g": "tags"], [":v": .number(DynamoDBNumber(1))]),
            ]
            for (filter, names, values) in filters {
                let parsed = try DynamoDBExpressions.parse(DynamoDBExpressionTexts(filter: filter, names: names, values: values))
                let condition = try #require(parsed.filter)
                // Through the builder: read into rows, then written as the tab writes it.
                let builder = DynamoDBRequestBuilder(operation: .scan, filter: DynamoDBFilterGroup.reading(condition), isFilterEnabled: true)
                let saved = try builder.savedRequest(target: target).get()
                let read = try await Self.readAll(saved, on: plane)
                let expected = Self.items.filter { DynamoDBExpressionEvaluator.matches(condition, item: $0) }.map(Self.keyText).sorted()
                #expect(read.items.map(Self.keyText).sorted() == expected, "\(filter) written as \(saved.filterExpression)")
            }
        }
    }

    @Test("A Query built in the builder (key, sort key test, order, projection, an index) reads what DynamoDB local reads for it")
    func queries() async throws {
        try await DynamoDBBuilderLiveTable.with { session, table in
            let plane = session.dataPlane
            try await Self.put(Self.items, into: table.tableName, on: plane)
            let target = try #require(DynamoDBReadTarget(table: table))
            var builder = DynamoDBRequestBuilder(operation: .query)
            builder.partitionValues["pk"] = "a"
            builder.sortKeys["sk"] = DynamoDBSortKeyDraft(test: .between, value: "3", upper: "6")
            builder.scanIndexForward = false
            builder.project("sk")
            builder.project("name")
            builder.isProjectionEnabled = true
            let saved = try builder.savedRequest(target: target).get()
            let read = try await Self.readAll(saved, on: plane)
            #expect(read.items.compactMap { $0["sk"] } == [6, 5, 4, 3].map { DynamoDBValue.number(DynamoDBNumber($0)) })
            #expect(read.items.first { $0["sk"] == .number(DynamoDBNumber(5)) } == ["sk": .number(DynamoDBNumber(5)), "name": "café"])

            let index = try #require(DynamoDBReadTarget(table: table, indexName: "by-status"))
            var byStatus = DynamoDBRequestBuilder(operation: .query, indexName: "by-status")
            byStatus.partitionValues["status"] = "DONE"
            byStatus.sortKeys["sk"] = DynamoDBSortKeyDraft(test: .greater, value: "4")
            let indexSaved = try byStatus.savedRequest(target: index).get()
            let indexRead = try await Self.readAll(indexSaved, on: plane)
            #expect(indexRead.items.compactMap { $0["sk"] } == [5, 8, 11].map { DynamoDBValue.number(DynamoDBNumber($0)) })

            var consistent = indexSaved
            consistent.consistentRead = true
            let refused = await #expect(throws: DynamoDBError.self) { _ = try await Self.readAll(consistent, on: plane) }
            #expect(refused?.message.contains("Consistent reads are not supported on global secondary indexes") == true)
            #expect(!index.allowsConsistentRead)
        }
    }

    @Test("Pages read on from LastEvaluatedKey; a Limit that ends on the last item gives one more page, empty, and a parallel scan reads every item once")
    func pages() async throws {
        try await DynamoDBBuilderLiveTable.with { session, table in
            let plane = session.dataPlane
            try await Self.put(Self.items, into: table.tableName, on: plane)
            var scan = DynamoDBSavedRequest(tableName: table.tableName, operation: .scan, limit: 4)
            let read = try await Self.readAll(scan, on: plane)
            #expect(read.pages == [4, 4, 4, 0])
            #expect(read.items.count == 12)

            scan.filterExpression = "#s = :s"
            scan.names = ["#s": "status"]
            scan.values = #"{":s": {"S": "SHIPPED"}}"#
            scan.limit = 1
            let filtered = try await Self.readAll(scan, on: plane)
            #expect(filtered.pages.count == 13 && filtered.pages.contains(0))
            #expect(filtered.items.count == 4)

            let parallel = try await Self.readAll(DynamoDBSavedRequest(tableName: table.tableName, operation: .scan, limit: 2), segments: 3, on: plane)
            #expect(Set(parallel.items.map(Self.keyText)).count == 12)
            #expect(parallel.items.count == 12)
        }
    }

    @Test("Pending changes go through as a transaction; an item changed since it was read cancels it, and the change it failed says ConditionalCheckFailed")
    func transactions() async throws {
        try await DynamoDBBuilderLiveTable.with { session, table in
            let plane = session.dataPlane
            try await Self.put(Self.items, into: table.tableName, on: plane)
            let original = Self.items[6]
            var edited = original
            edited["status"] = "LOST"
            edited["total"] = .number(DynamoDBNumber("99.99")!)
            edited["address"] = nil
            edited["labels"] = .numberSet([DynamoDBNumber(1), DynamoDBNumber(2)])
            var changes = DynamoDBItemChanges(keyNames: ["pk", "sk"])
            changes.edit(original: original, to: edited, originalIsWhole: true)
            changes.add(["pk": "c", "sk": 1, "note": "new"])
            changes.delete(original: Self.items[0], originalIsWhole: true)
            let editID = try #require(changes.change(forOriginalKey: changes.key(of: original))?.id)
            #expect(changes.problems(table: table, mode: .transaction).isEmpty)

            // Someone else changes the edited item first.
            _ = try await plane.updateItem(DynamoDBUpdateItemRequest(tableName: table.tableName, key: changes.key(of: original), updateExpression: "SET #s = :s",
                                                                     options: DynamoDBWriteOptions(expressionAttributes: DynamoDBExpressionAttributes(
                                                                         names: ["#s": "status"], values: [":s": "RETURNED"]))))
            let plan = changes.transactionPlan(tableName: table.tableName, onlyIfUnchanged: true)
            let canceled = await #expect(throws: DynamoDBError.self) {
                _ = try await plane.transactWriteItems(DynamoDBTransactWriteItemsRequest(transactItems: plan.map(\.write)))
            }
            let failures = DynamoDBItemChanges.failures(of: plan, reasons: canceled?.cancellationReasons ?? [])
            #expect(Set(failures.keys) == [editID])
            #expect(failures[editID]?.hasPrefix("ConditionalCheckFailed") == true)
            #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: table.tableName, key: ["pk": "c", "sk": 1])).item == nil)

            // Without the unchanged guard it goes through, and the update leaves the item as edited.
            let loose = changes.transactionPlan(tableName: table.tableName, onlyIfUnchanged: false)
            _ = try await plane.transactWriteItems(DynamoDBTransactWriteItemsRequest(transactItems: loose.map(\.write)))
            let stored = try await plane.getItem(DynamoDBGetItemRequest(tableName: table.tableName, key: changes.key(of: original), consistentRead: true)).item
            #expect(stored == edited)
            #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: table.tableName, key: ["pk": "c", "sk": 1])).item?["note"] == "new")
            #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: table.tableName, key: changes.key(of: Self.items[0]))).item == nil)

            // Adding an item that's there already is refused by its guard.
            var again = DynamoDBItemChanges(keyNames: ["pk", "sk"])
            let duplicateID = again.add(["pk": "c", "sk": 1])
            let duplicatePlan = again.transactionPlan(tableName: table.tableName, onlyIfUnchanged: true)
            let refused = await #expect(throws: DynamoDBError.self) {
                _ = try await plane.transactWriteItems(DynamoDBTransactWriteItemsRequest(transactItems: duplicatePlan.map(\.write)))
            }
            #expect(DynamoDBItemChanges.failures(of: duplicatePlan, reasons: refused?.cancellationReasons ?? [])[duplicateID]?
                .hasPrefix("ConditionalCheckFailed") == true)
        }
    }

    @Test("Updates the tab writes leave each item as the tab's own evaluator does, and batches of more than 25 changes go in requests DynamoDB takes")
    func updatesAndBatches() async throws {
        try await DynamoDBBuilderLiveTable.with { session, table in
            let plane = session.dataPlane
            try await Self.put(Self.items, into: table.tableName, on: plane)
            let updates: [(String, [String: String], [String: DynamoDBValue])] = [
                ("SET #t = #t + :one, #n = if_not_exists(#n, :name)", ["#t": "total", "#n": "name"], [":one": 1, ":name": "fallback"]),
                ("SET #l = list_append(if_not_exists(#l, :empty), :more) REMOVE #s", ["#l": "lines", "#s": "status"],
                 [":empty": .list([]), ":more": .list(["chew"])]),
                ("ADD #g :tags DELETE #h :drop", ["#g": "tags", "#h": "hold"], [":tags": .stringSet(["z"]), ":drop": .stringSet(["x"])]),
            ]
            for (index, item) in Self.items.enumerated() where index < 6 {
                let (text, names, values) = updates[index % updates.count]
                let parsed = try DynamoDBExpressions.parse(DynamoDBExpressionTexts(update: text, names: names, values: values))
                let update = try #require(parsed.update)
                let expected = try? DynamoDBExpressionEvaluator.apply(update, to: item)
                let key: DynamoDBItem = ["pk": item["pk"] ?? .null, "sk": item["sk"] ?? .null]
                let request = DynamoDBUpdateItemRequest(tableName: table.tableName, key: key, updateExpression: text,
                                                        options: DynamoDBWriteOptions(expressionAttributes: DynamoDBExpressionAttributes(names: names, values: values)))
                do {
                    _ = try await plane.updateItem(request)
                    let stored = try await plane.getItem(DynamoDBGetItemRequest(tableName: table.tableName, key: key, consistentRead: true)).item
                    #expect(stored == expected, "\(text) on \(Self.keyText(item))")
                } catch let error as DynamoDBError {
                    #expect(expected == nil, "\(text) on \(Self.keyText(item)): DynamoDB local refused it (\(error.message)), the evaluator didn't")
                }
            }

            var changes = DynamoDBItemChanges(keyNames: ["pk", "sk"])
            for index in 1...40 { changes.add(["pk": "batch", "sk": .number(DynamoDBNumber(index)), "n": .number(DynamoDBNumber(index))]) }
            for item in Self.items.prefix(5) { changes.delete(original: item, originalIsWhole: true) }
            let chunks = changes.batchRequests()
            #expect(chunks.map(\.count) == [25, 20])
            for chunk in chunks { _ = try await DynamoDBBatches.writeAll([table.tableName: chunk.map(\.write)], on: plane) }
            let all = try await Self.readAll(DynamoDBSavedRequest(tableName: table.tableName, operation: .scan), on: plane)
            #expect(all.items.count == 12 - 5 + 40)
        }
    }
}

/// Adds the global index `by-total` (`pk`, `total` N) to a builder suite's table (the Tables area brings the real
/// UpdateTable).
struct DynamoDBBuilderLiveAddIndex: DynamoDBRequest {
    static let service = DynamoDBService.dynamoDB
    static let operation = "UpdateTable"
    var tableName: String
    var isWrite: Bool { true }

    func body() throws -> Data {
        Data(#"""
        {"TableName":"\#(tableName)","AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"},{"AttributeName":"total","AttributeType":"N"}],
         "GlobalSecondaryIndexUpdates":[{"Create":{"IndexName":"by-total","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},
                                                                                      {"AttributeName":"total","KeyType":"RANGE"}],
                                                   "Projection":{"ProjectionType":"ALL"}}}]}
        """#.utf8)
    }

    static func response(from data: Data) throws -> Data { data }
}

/// The table tab's requests through the run's stand-in, signed as a connection to us-east-1 signs them and handed to the
/// stand-in's front as they are, where tables take their time to be created and indexes to be built, as on AWS.
@Suite("Live: the table tab's requests through the stand-in", .serialized, .enabled(if: DynamoDBLive.isAvailable), .timeLimit(.minutes(2)))
struct DynamoDBBuilderStandInLiveTests {
    /// A client signing for the region's regional host, whose requests go to the stand-in's front: the run's, or one at
    /// `address` with `keys` for `account`.
    private static func client(front address: String? = DynamoDBLive.awsURL, keys: AWSCredentials? = DynamoDBLive.credentials,
                               account: String? = DynamoDBLive.account) throws -> DynamoDBClient {
        let front = try #require(address.flatMap { URL(string: $0) })
        let keys = try #require(keys)
        let exchange = DynamoDBClosureExchange { request in
            var forwarded = URLRequest(url: front, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            forwarded.httpMethod = "POST"
            forwarded.httpBody = request.body
            for (name, value) in request.headers where name != "host" { forwarded.setValue(value, forHTTPHeaderField: name) }
            let reply = try await DynamoDBStandInTestSupport.transfer(forwarded)
            return DynamoDBExchangeReply(status: reply.status, headers: reply.headers, body: reply.body)
        }
        var client = DynamoDBClient(profile: DynamoDBProfile(deployment: .aws, region: DynamoDBLive.region),
                                    credentials: AWSStaticCredentialsProvider(keys, accountID: account), transport: .exchange(exchange))
        client.retryPolicy = DynamoDBRetryPolicy(maxAttempts: 1)
        return client
    }

    /// Waits until `table` and its global indexes are ACTIVE, as `client` reads them; at most 30 seconds.
    private static func waitUntilActive(_ table: String, client: DynamoDBClient) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            let described = try await client.send(DynamoDBDescribeTableRequest(tableName: table))
            if described.tableStatus == "ACTIVE" && described.globalSecondaryIndexes.allSatisfy({ $0.indexStatus == "ACTIVE" }) { return }
            guard ContinuousClock.now < deadline else { throw DynamoDBLive.Failure(description: "\(table) wasn't ACTIVE after 30 seconds") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    @Test("A table still being created, and an index still being built, read as not ready yet in the tab's words, then read once they're active")
    func notReadyYet() async throws {
        // A stand-in of the test's own, over the run's DynamoDB local, keeps the new table CREATING and the new index
        // being built until the test settles them, so the reads meet them however long they take on a busy Mac; the
        // run's own stand-in keeps them so for only a second or two.
        let standIn = try #require(try await DynamoDBLive.startStandIn { configuration in
            configuration.region = DynamoDBLive.region
            configuration.createSeconds = 600
            configuration.indexSeconds = 600
            configuration.runsTLS = false
            configuration.runsProxy = false
        }, "the run gives DynamoDB local's address")
        let account = DynamoDBStandInConfiguration.Account.main
        let client = try Self.client(front: standIn.awsURL, keys: account.credentials, account: account.id)
        let name = DynamoDBLive.tableName("items-creating")
        do {
            try await Self.readsNotReadyYet(name, client: client, standIn: standIn)
        } catch {
            await standIn.settle()
            _ = try? await client.send(DynamoDBBuilderLiveDeleteTable(tableName: name))
            await standIn.stop()
            throw error
        }
        await standIn.stop()
    }

    /// What `notReadyYet()` checks, on `client`, whose stand-in is `standIn`.
    private static func readsNotReadyYet(_ name: String, client: DynamoDBClient, standIn: DynamoDBStandIn) async throws {
        _ = try await client.send(DynamoDBBuilderLiveCreateTable(tableName: name))
        let creating = try await client.send(DynamoDBDescribeTableRequest(tableName: name))
        #expect(creating.tableStatus == "CREATING")
        #expect(DynamoDBReadiness.notReady(creating) == "“\(name)” is still being created. Its items can be read and written once it’s active; "
            + "the tab tries again until then.")
        let scan = DynamoDBSavedRequest(tableName: name, operation: .scan, limit: 10)
        do {
            _ = try await DynamoDBPageReader.page(scan, settings: DynamoDBPageReader.Settings(), cursor: DynamoDBReadCursor(), on: client)
            Issue.record("A Scan of a table that's still CREATING was answered")
        } catch {
            #expect(DynamoDBReadiness.mayBeNotReady(error), "\(error)")
        }

        await standIn.settle()
        try await Self.waitUntilActive(name, client: client)
        let active = try await client.send(DynamoDBDescribeTableRequest(tableName: name))
        #expect(DynamoDBReadiness.notReady(active) == nil)
        let items: [DynamoDBItem] = (1...3).map { ["pk": "a", "sk": .number(DynamoDBNumber($0)), "status": "NEW", "total": .number(DynamoDBNumber($0 * 10))] }
        _ = try await DynamoDBBatches.writeAll([name: items.map { DynamoDBWriteRequest.put(item: $0) }], on: client)
        let read = try await DynamoDBPageReader.page(scan, settings: DynamoDBPageReader.Settings(), cursor: DynamoDBReadCursor(), on: client)
        #expect(read.items.count == 3)

        // A global index added now is being built for a while; a Query of it is refused until it's active.
        _ = try await client.send(DynamoDBBuilderLiveAddIndex(tableName: name))
        let building = try await client.send(DynamoDBDescribeTableRequest(tableName: name))
        #expect(DynamoDBReadiness.notReady(building, indexName: "by-total") == DynamoDBReadiness.indexBeingBuilt("by-total"))
        #expect(DynamoDBReadiness.notReady(building) == nil)
        // The query is built as the tab builds it, from the table as DescribeTable describes it.
        var builder = DynamoDBRequestBuilder(operation: .query, indexName: "by-total")
        builder.partitionValues["pk"] = "a"
        builder.sortKeys["total"] = DynamoDBSortKeyDraft(test: .greaterOrEqual, value: "20")
        let query = try builder.savedRequest(target: try #require(DynamoDBReadTarget(table: building, indexName: "by-total"))).get()
        do {
            _ = try await DynamoDBPageReader.page(query, settings: DynamoDBPageReader.Settings(), cursor: DynamoDBReadCursor(), on: client)
            Issue.record("A Query of an index that's still being built was answered")
        } catch {
            #expect(DynamoDBReadiness.sentence(for: error) == DynamoDBReadiness.indexBeingBuilt("by-total"), "\(error)")
        }

        await standIn.settle()
        try await Self.waitUntilActive(name, client: client)
        let built = try await DynamoDBPageReader.page(query, settings: DynamoDBPageReader.Settings(), cursor: DynamoDBReadCursor(), on: client)
        #expect(built.items.compactMap { $0["total"] } == [.number(DynamoDBNumber(20)), .number(DynamoDBNumber(30))])
        _ = try await client.send(DynamoDBBuilderLiveDeleteTable(tableName: name))
    }
}

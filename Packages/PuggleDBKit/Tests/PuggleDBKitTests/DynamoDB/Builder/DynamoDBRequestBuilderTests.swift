import Foundation
import Testing
@testable import PuggleDBKit

/// The builder's request and its text: readable placeholders, filter rows and groups both ways, key conditions read
/// into values and tests, and what DynamoDB would refuse said before sending.
@Suite("DynamoDB builder: requests")
struct DynamoDBRequestBuilderTests {
    /// The made-up account's orders table: customerId and orderDate, a global index on status, a local one on total.
    static let orders: DynamoDBTableDescription = {
        var table = DynamoDBTableDescription(tableName: "orders")
        table.keySchema = [DynamoDBKeyElement(attributeName: "customerId", keyType: .hash), DynamoDBKeyElement(attributeName: "orderDate", keyType: .range)]
        table.attributeDefinitions = [
            DynamoDBAttributeDefinition(attributeName: "customerId", attributeType: .string),
            DynamoDBAttributeDefinition(attributeName: "orderDate", attributeType: .string),
            DynamoDBAttributeDefinition(attributeName: "status", attributeType: .string),
            DynamoDBAttributeDefinition(attributeName: "total", attributeType: .number),
        ]
        table.globalSecondaryIndexes = [DynamoDBIndexDescription(indexName: "status-index", keySchema: [
            DynamoDBKeyElement(attributeName: "status", keyType: .hash), DynamoDBKeyElement(attributeName: "orderDate", keyType: .range),
        ])]
        table.localSecondaryIndexes = [DynamoDBIndexDescription(indexName: "by-total", keySchema: [
            DynamoDBKeyElement(attributeName: "customerId", keyType: .hash), DynamoDBKeyElement(attributeName: "total", keyType: .range),
        ])]
        return table
    }()

    static var target: DynamoDBReadTarget { DynamoDBReadTarget(table: orders)! }

    @Test("Placeholders are named after their attributes, with numbers only when two would clash")
    func readablePlaceholders() throws {
        let expressions = DynamoDBExpressions(
            keyCondition: .and(.comparison(ddAt("customerId"), .equal, ddValue(ddS("C-1"))),
                               .between(ddAt("orderDate"), lower: ddValue(ddS("2026-01")), upper: ddValue(ddS("2026-06")))),
            filter: .or(.comparison(ddAt("status"), .equal, ddValue(ddS("SHIPPED"))),
                        .comparison(.path(DynamoDBAttributePath("ship-to")), .equal, ddValue(ddS("NZ")))),
            projection: DynamoDBProjectionPaths([ddPath("status"), ddPath("total")])
        )
        let texts = DynamoDBReadableExpressions.texts(expressions)
        #expect(texts.keyCondition == "#customerId = :customerId AND #orderDate BETWEEN :orderDate AND :orderDate_2")
        #expect(texts.filter == "#status = :status OR #ship_to = :ship_to")
        #expect(texts.projection == "#status, #total")
        #expect(texts.names["#ship_to"] == "ship-to")
        #expect(try DynamoDBExpressions.parse(texts) == expressions)
        let values = DynamoDBReadableExpressions.valuesText(texts)
        #expect(values.hasPrefix("{\":customerId\":{\"S\":\"C-1\"},\":orderDate\""))
    }

    @Test("Display text puts names and values inline")
    func display() {
        let condition = DynamoDBCondition.and(.comparison(ddAt("status"), .equal, ddValue(ddS("SHIPPED"))),
                                              .comparison(.size(DynamoDBAttributePath("a.b")), .greater, ddValue(ddN("3"))))
        #expect(DynamoDBReadableExpressions.display(condition) == "status = \"SHIPPED\" AND size(\"a.b\") > 3")
    }

    @Test("Every operator's row makes its condition and reads back from it", arguments: DynamoDBFilterOperator.allCases.filter { $0 != .custom })
    func rowsBothWays(_ op: DynamoDBFilterOperator) throws {
        var row = DynamoDBFilterCondition(path: "address.city", op: .equal, values: ["Nelson"])
        row.changeOperator(to: op)
        switch op.arity {
        case .one: row.values = [op.comparesSize ? "3" : "Nel"]
        case .range: row.values = ["A", "M"]
        case .list: row.values = ["Nelson, \"Saint, Arnaud\""]
        case .none: if op.testsType { row.valueType = .stringSet }
        }
        let condition = try #require(row.condition, "\(op) made no condition: \(row.problem ?? "")")
        let read = try #require(DynamoDBFilterCondition.reading(condition, id: row.id))
        #expect(read.op == op)
        #expect(read.condition == condition)
    }

    @Test("Groups match all, any or none, and read back with the same rows")
    func groups() throws {
        var root = DynamoDBFilterGroup(match: .all)
        root.add(DynamoDBFilterCondition(path: "status", values: ["SHIPPED"]))
        let inner = root.addGroup(.none)
        root.add(DynamoDBFilterCondition(path: "total", op: .greater, values: ["100"], valueType: .number), to: inner)
        root.add(DynamoDBFilterCondition(path: "note", op: .exists, values: []), to: inner)
        let condition = try #require(root.condition)
        #expect(DynamoDBReadableExpressions.display(condition) == "status = \"SHIPPED\" AND NOT (total > 100 OR attribute_exists(note))")
        let read = DynamoDBFilterGroup.reading(condition, previous: root)
        #expect(read.condition == condition)
        #expect(read.id == root.id)
        #expect(read.items.map(\.id) == root.items.map(\.id))
        #expect(read.items[1].group?.match == DynamoDBFilterGroup.Match.none)
    }

    @Test("A condition with no row of its own is kept as a custom row")
    func customRows() throws {
        let condition = DynamoDBCondition.comparison(ddAt("a"), .less, ddAt("b"))
        let group = DynamoDBFilterGroup.reading(condition)
        let row = try #require(group.items.first?.condition)
        #expect(row.op == .custom)
        #expect(group.condition == condition)
    }

    @Test("Rows switched off, incomplete rows and empty groups leave the filter")
    func disabledRows() {
        var root = DynamoDBFilterGroup()
        root.add(DynamoDBFilterCondition(path: "a", values: ["1"], isEnabled: false))
        root.addGroup(.any)
        #expect(root.condition == nil)
        root.add(DynamoDBFilterCondition(path: "", values: ["x"]))
        #expect(root.hasIncompleteRows)
    }

    @Test("Rows and groups move, duplicate and go")
    func treeChanges() throws {
        var root = DynamoDBFilterGroup()
        let row = DynamoDBFilterCondition(path: "a", values: ["1"])
        root.add(row)
        let group = root.addGroup(.any)
        root.move(row.id, to: group, at: 0)
        #expect(root.items.count == 1)
        #expect(root.group(group)?.items.first?.id == row.id)
        let copyID = root.duplicate(row.id)
        let copy = try #require(copyID)
        #expect(root.group(group)?.items.count == 2)
        root.move(group, to: group, at: 0)
        #expect(root.items.count == 1)
        root.updateCondition(copy) { $0.path = "b" }
        #expect(root.condition(copy)?.path == "b")
        root.remove(group)
        #expect(root.items.isEmpty)
    }

    @Test("A Query's key values and sort test become its key condition, and read back")
    func queryBothWays() throws {
        var builder = DynamoDBRequestBuilder(operation: .query)
        builder.partitionValues["customerId"] = "C-1"
        builder.sortKeys["orderDate"] = DynamoDBSortKeyDraft(test: .between, value: "2026-01-01", upper: "2026-03-31")
        builder.filter.add(DynamoDBFilterCondition(path: "status", op: .in, values: ["SHIPPED, DELIVERED"]))
        builder.project("total")
        builder.scanIndexForward = false
        builder.limit = 25
        let saved = try builder.savedRequest(target: Self.target).get()
        #expect(saved.keyConditionExpression == "#customerId = :customerId AND #orderDate BETWEEN :orderDate AND :orderDate_2")
        #expect(saved.filterExpression == "#status IN (:status, :status_2)")
        #expect(saved.projectionExpression == "#total")
        #expect(!saved.scanIndexForward)
        #expect(saved.limit == 25)
        let read = try DynamoDBRequestBuilder.reading(saved, target: Self.target, previous: builder).get()
        #expect(read.partitionValues == ["customerId": "C-1"])
        #expect(read.sortKeys["orderDate"] == DynamoDBSortKeyDraft(test: .between, value: "2026-01-01", upper: "2026-03-31"))
        #expect(read.filter == builder.filter)
        #expect(read.projection.map(\.path) == ["total"])
        #expect(read.projection.first?.id == builder.projection.first?.id)
    }

    @Test("Text typed by hand reads into the builder, keys as values whichever side they're written")
    func readingHandWritten() throws {
        let saved = DynamoDBSavedRequest(tableName: "orders", operation: .query, keyConditionExpression: ":c = customerId AND begins_with(orderDate, :d)",
                                         filterExpression: "attribute_exists(#s)", names: ["#s": "status"],
                                         values: "{\":c\": {\"S\": \"C-2\"}, \":d\": {\"S\": \"2026-02\"}}")
        let read = try DynamoDBRequestBuilder.reading(saved, target: Self.target).get()
        #expect(read.partitionValues["customerId"] == "C-2")
        #expect(read.sortKeys["orderDate"]?.test == .beginsWith)
        #expect(read.filter.items.first?.condition?.op == .exists)
    }

    @Test("What DynamoDB would refuse is said before sending, in its words")
    func refusals() throws {
        var builder = DynamoDBRequestBuilder(operation: .query)
        guard case .failure(let missing) = builder.savedRequest(target: Self.target) else {
            Issue.record("A Query without the partition key's value was built")
            return
        }
        #expect(missing.message.contains("customerId"))
        builder.partitionValues["customerId"] = "C-1"
        builder.filter.add(DynamoDBFilterCondition(path: "orderDate", values: ["2026"]))
        guard case .failure(let keyInFilter) = builder.savedRequest(target: Self.target) else {
            Issue.record("A Query filtering on a key attribute was built")
            return
        }
        #expect(keyInFilter.message.contains("Filter Expression can only contain non-primary key attributes"))
        let badText = DynamoDBSavedRequest(tableName: "orders", operation: .scan, filterExpression: "#a = :a", names: ["#a": "a"],
                                           values: "{\":a\": {\"S\": \"x\"}, \":b\": {\"S\": \"y\"}}")
        guard case .failure(let unused) = DynamoDBRequestBuilder.reading(badText, target: Self.target) else {
            Issue.record("An unused value read")
            return
        }
        #expect(unused.message.contains("unused in expressions"))
    }

    @Test("A global index takes no consistent reads; the table and a local index do")
    func consistentReads() throws {
        let global = try #require(DynamoDBReadTarget(table: Self.orders, indexName: "status-index"))
        #expect(!global.allowsConsistentRead)
        #expect(global.keys.names == ["status", "orderDate"])
        let local = try #require(DynamoDBReadTarget(table: Self.orders, indexName: "by-total"))
        #expect(local.allowsConsistentRead)
        #expect(local.type(ofKey: "total") == .number)
        var builder = DynamoDBRequestBuilder(operation: .scan, indexName: "status-index", consistentRead: true)
        builder.indexName = "status-index"
        #expect(try builder.savedRequest(target: global).get().consistentRead == false)
        #expect(DynamoDBReadTarget(table: Self.orders, indexName: "missing") == nil)
    }

    @Test("A dropped key value fills the key condition")
    func droppedKeys() {
        var builder = DynamoDBRequestBuilder(operation: .query)
        builder.setKeyValue("customerId", value: ddS("C-9"), target: Self.target)
        builder.setKeyValue("orderDate", value: ddS("2026-05-01"), target: Self.target)
        #expect(builder.partitionValues["customerId"] == "C-9")
        #expect(builder.sortKeys["orderDate"] == DynamoDBSortKeyDraft(test: .equal, value: "2026-05-01"))
    }

    @Test("A dropped attribute's row equals its value, or tests that it exists")
    func droppedRows() {
        #expect(DynamoDBFilterCondition.forDropped(path: "total", value: ddN("12.5")).op == .equal)
        #expect(DynamoDBFilterCondition.forDropped(path: "total", value: ddN("12.5")).valueType == .number)
        #expect(DynamoDBFilterCondition.forDropped(path: "tags", value: .stringSet(["a"])).op == .exists)
        #expect(DynamoDBFilterCondition.forDropped(path: "x", value: .null).op == .hasType)
    }
}

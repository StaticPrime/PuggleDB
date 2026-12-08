import Foundation
import Testing
@testable import PuggleDBKit

/// Pending changes: recorded and merged, checked against the table, planned as a transaction or batches, and the
/// failures of a canceled transaction told per change.
@Suite("DynamoDB builder: pending changes")
struct DynamoDBItemChangesTests {
    static let table = DynamoDBRequestBuilderTests.orders
    static let first: DynamoDBItem = ["customerId": "C-1", "orderDate": "2026-01-01", "status": "NEW", "total": ddN("10")]
    static let second: DynamoDBItem = ["customerId": "C-1", "orderDate": "2026-02-01", "status": "SHIPPED"]

    func changes() -> DynamoDBItemChanges { DynamoDBItemChanges(keyNames: ["customerId", "orderDate"]) }

    @Test("Edits of one item merge; an edit back to how it was drops the change; deleting an added item drops it")
    func recording() throws {
        var changes = changes()
        var edited = Self.first
        edited["status"] = "PAID"
        changes.edit(original: Self.first, to: edited)
        edited["total"] = ddN("11")
        changes.edit(original: Self.first, to: edited)
        #expect(changes.count == 1)
        #expect(changes.changes.first?.edited?["total"] == ddN("11"))
        changes.edit(original: Self.first, to: Self.first)
        #expect(changes.isEmpty)
        let added = changes.add(["customerId": "C-2", "orderDate": "2026-03-01"])
        changes.editAdded(added, to: ["customerId": "C-2", "orderDate": "2026-03-02"])
        #expect(changes.change(added)?.edited?["orderDate"] == "2026-03-02")
        changes.delete(original: Self.second)
        changes.edit(original: Self.first, to: edited)
        changes.delete(original: Self.first)
        #expect(changes.change(forOriginalKey: changes.key(of: Self.first))?.kind == .delete)
        changes.revert(added)
        #expect(changes.count == 2)
    }

    static let refused: [(DynamoDBItem, String)] = [
        (["orderDate": "2026"], "partition key, customerId"),
        (["customerId": ddN("1"), "orderDate": "2026"], "The key customerId is string"),
        (["customerId": "", "orderDate": "2026"], "customerId is empty"),
        (["customerId": "C", "orderDate": "2026", "status": ddN("3")], "key of the index status-index"),
        (["customerId": "C", "orderDate": "2026", "status": ""], "It’s a key of the index status-index"),
        (["customerId": "C", "orderDate": "2026", "tags": .stringSet([])], "empty set"),
        (["customerId": "C", "orderDate": "2026", "m": .map(DynamoDBItem([DynamoDBAttribute(name: "", value: "x")]))], "no name"),
        (["customerId": "C", "orderDate": "2026", "big": .string(String(repeating: "x", count: 410_000))], "400 KB"),
    ]

    @Test("What DynamoDB would refuse is found before sending", arguments: refused)
    func problems(_ item: DynamoDBItem, _ expected: String) throws {
        var changes = changes()
        let id = changes.add(item)
        let problem = try #require(changes.problems(table: Self.table, mode: .transaction)[id])
        #expect(problem.contains(expected), "\(problem)")
    }

    @Test("Partial items can't be batched or have their key changed; two writes of one key are refused")
    func partialItems() {
        var changes = changes()
        var edited = Self.first
        edited["status"] = "PAID"
        changes.edit(original: Self.first, to: edited, originalIsWhole: false)
        #expect(changes.problems(table: Self.table, mode: .transaction).isEmpty)
        #expect(changes.problems(table: Self.table, mode: .batch).values.first?.contains("Submit it as a transaction") == true)
        edited["orderDate"] = "2026-09-09"
        changes.edit(original: Self.first, to: edited, originalIsWhole: false)
        #expect(changes.problems(table: Self.table, mode: .transaction).values.first?.contains("change its key") == true)
        var twice = self.changes()
        twice.add(Self.second)
        twice.delete(original: Self.second)
        #expect(twice.problems(table: Self.table, mode: .transaction).count == 1)
    }

    @Test("A transaction guards each write: puts only of new keys, updates of what changed, deletes of items still there")
    func transactionPlan() throws {
        var changes = changes()
        changes.add(["customerId": "C-3", "orderDate": "2026-04-01"])
        var edited = Self.first
        edited["status"] = "PAID"
        edited["total"] = nil
        edited["note"] = "gift"
        changes.edit(original: Self.first, to: edited)
        changes.delete(original: Self.second)
        let plan = changes.transactionPlan(tableName: "orders", onlyIfUnchanged: true)
        #expect(plan.count == 3)
        guard case .put(_, _, let putCondition, let putAttributes, _) = plan[0].write else {
            Issue.record("The add isn't a Put")
            return
        }
        #expect(putCondition == "attribute_not_exists(#customerId)")
        #expect(putAttributes.names == ["#customerId": "customerId"])
        guard case .update(_, let key, let update, let condition, let attributes, _) = plan[1].write else {
            Issue.record("The edit isn't an Update")
            return
        }
        #expect(key == ["customerId": "C-1", "orderDate": "2026-01-01"])
        // The condition is written before the update, so the old status has the first placeholder.
        #expect(update == "SET #status = :status_2, #note = :note REMOVE #total")
        #expect(condition == "attribute_exists(#customerId) AND #status = :status AND attribute_not_exists(#note) AND #total = :total")
        #expect(attributes.values[":status"] == "NEW")
        #expect(attributes.values[":status_2"] == "PAID")
        guard case .delete(_, _, let deleteCondition, _, _) = plan[2].write else {
            Issue.record("The delete isn't a Delete")
            return
        }
        #expect(deleteCondition == "attribute_exists(#customerId) AND #status = :status")
        let loose = changes.transactionPlan(tableName: "orders", onlyIfUnchanged: false)
        guard case .update(_, _, _, let looseCondition, _, _) = loose[1].write else {
            Issue.record("The edit isn't an Update")
            return
        }
        #expect(looseCondition == "attribute_exists(#customerId)")
    }

    @Test("A key change deletes the old item and puts the new one")
    func keyChange() {
        var changes = changes()
        var moved = Self.first
        moved["orderDate"] = "2026-01-02"
        changes.edit(original: Self.first, to: moved)
        let plan = changes.transactionPlan(tableName: "orders", onlyIfUnchanged: false)
        #expect(plan.count == 2)
        #expect(plan.allSatisfy { $0.changeID == changes.changes[0].id })
        if case .delete(_, let key, _, _, _) = plan[0].write { #expect(key["orderDate"] == "2026-01-01") } else { Issue.record("No delete") }
        if case .put(_, let item, _, _, _) = plan[1].write { #expect(item == moved) } else { Issue.record("No put") }
        #expect(changes.batchPlan().count == 2)
    }

    @Test("Batches hold at most 25 writes and keep a change's writes together")
    func batches() {
        var changes = changes()
        for index in 0..<24 { changes.add(["customerId": "C", "orderDate": .string("d\(index)")]) }
        var moved = Self.first
        moved["orderDate"] = "2026-01-02"
        changes.edit(original: Self.first, to: moved)
        changes.delete(original: Self.second)
        let requests = changes.batchRequests()
        #expect(requests.map(\.count) == [24, 3])
    }

    @Test("A canceled transaction's reasons are told per change")
    func failures() {
        var changes = changes()
        let added = changes.add(["customerId": "C-3", "orderDate": "2026-04-01"])
        changes.delete(original: Self.second)
        let plan = changes.transactionPlan(tableName: "orders", onlyIfUnchanged: false)
        let failures = DynamoDBItemChanges.failures(of: plan, reasons: [
            DynamoDBCancellationReason(code: "ConditionalCheckFailed", message: "The conditional request failed"),
            DynamoDBCancellationReason(code: "None"),
        ])
        #expect(failures == [added: "ConditionalCheckFailed: The conditional request failed"])
    }
}

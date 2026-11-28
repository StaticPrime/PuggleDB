import Foundation
import Testing
@testable import PuggleDBKit

/// Comparison tasks, run against two in-memory servers: what a run counts and says, and what it reports for keys
/// matched more than once.
@Suite("Comparison tasks")
struct TaskCompareTests {
    private static let left = TaskTest.id("left")
    private static let right = TaskTest.id("right")
    private static let orders = CollectionNamespace(database: "shop", collection: "orders")

    @Test("A comparison task counts the differences and says them in words, changing nothing: catches a run that reports nothing it found")
    func countsDifferences() async throws {
        var changed = TransferTest.numbered(20)
        changed[3]["n"] = .int32(-1)
        changed.remove(at: 7)
        changed.append(["_id": .int32(1000), "n": .int32(1000)])
        let source = try await TransferTest.session(TransferTest.server("shop", [SampleCollection(name: "orders", documents: TransferTest.numbered(20))]))
        let target = try await TransferTest.session(TransferTest.server("shop", [SampleCollection(name: "orders", documents: changed)]))
        let book = SessionBook([Self.left: source, Self.right: target])
        let task = TaskDefinition(name: "Compare", job: .compare(CompareTask(sourceConnectionID: Self.left, source: Self.orders,
                                                                              targetConnectionID: Self.right, target: Self.orders)))
        let run = await book.runner.run(task, scheduled: false)
        #expect(run.outcome == .succeeded)
        #expect(run.documents == 21)
        #expect(run.output == "1 different, 1 only in the source, 1 only in the target, 18 identical")
        let after = try await target.page(of: Self.orders, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 100)).documents
        #expect(after == changed)
    }
}

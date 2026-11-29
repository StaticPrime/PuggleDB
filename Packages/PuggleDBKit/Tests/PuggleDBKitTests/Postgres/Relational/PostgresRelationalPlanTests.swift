import Foundation
import Testing
@testable import PuggleDBKit

/// EXPLAIN plans (Fixtures/PostgresExplain) as the shared plan the shared plan view draws.
@Suite("PostgreSQL plans as the shared layer’s", .timeLimit(.minutes(1)))
struct PostgresRelationalPlanTests {
    static func fixture(_ name: String) throws -> PGExplainPlan {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/PostgresExplain"))
        return try PGExplainPlan.parse(json: String(decoding: try Data(contentsOf: url), as: UTF8.self))
    }

    @Test("Each node is an operator in the same order, numbered depth first from 1, with its rows per loop and its loops: catches a tree drawn out of order")
    func nodes() throws {
        for name in PGExplainPlanTests.analyzed + ["cte-initplan-estimates", "hash-join-aggregate-estimates"] {
            let plan = try Self.fixture(name)
            let shared = plan.relational
            let nodes = shared.nodes
            #expect(shared.statements.count == 1 && nodes.count == plan.nodes.count, "\(name)")
            #expect(nodes.map(\.operation) == plan.nodes.map(\.nodeType), "\(name)")
            #expect(nodes.map(\.id) == Array(1...plan.nodes.count), "\(name)")
            for (node, original) in zip(nodes, plan.nodes) {
                #expect(node.estimatedRows == original.planRows && node.estimatedCost == original.totalCost)
                #expect(node.actualRows == original.actualRows && node.actualExecutions == original.loops && node.actualTimeMs == original.exclusiveTime)
                #expect(node.object == original.relation && node.index == original.index)
                let own = max(original.totalCost - original.children.map(\.totalCost).reduce(0, +), 0)
                #expect(node.operatorCost == own)
            }
            #expect(shared.isActual == (plan.root.actualTotalTime != nil), "\(name)")
            #expect(shared.statements.first?.executionTime == plan.executionTime && shared.statements.first?.planningTime == plan.planningTime)
            #expect(shared.source == plan.json && shared.sourceFormat == .json)
        }
    }

    @Test("What the plan view reads by name is there: the alias, a subplan’s name, buffers with ANALYZE, and a step’s details: catches a plan pane that loses them")
    func properties() throws {
        let scan = try Self.fixture("seq-scan").relational
        let root = try #require(scan.root)
        #expect(root.properties.first { $0.name == "Alias" }?.value == "orders" && root.symbol == "seqScan")
        let hit = try #require(try Self.fixture("seq-scan").root.sharedHitBlocks)
        let read = try #require(try Self.fixture("seq-scan").root.sharedReadBlocks)
        if hit + read > 0 {
            #expect(root.properties.first { $0.name == "Buffers" }?.value == "\(hit.formatted()) hit, \(read.formatted()) read")
        }
        let summary = try #require(scan.statements.first?.properties.first { $0.name == "Summary" })
        #expect(summary.children.map(\.name) == ["Buffers"])
        let estimates = try Self.fixture("hash-join-aggregate-estimates").relational
        #expect(estimates.statements.first?.properties.first { $0.name == "Summary" }?.children.map(\.name) == ["Row width"])
        #expect(estimates.nodes.allSatisfy { node in !node.properties.contains { $0.name == "Buffers" } })
        let initPlan = try Self.fixture("cte-initplan").relational
        #expect(initPlan.nodes.contains { node in node.summary.contains { $0.name == "Runs as" } })
        let details = try Self.fixture("seq-scan").root.details.filter { $0.0 != "Subplan" }
        #expect(root.summary.map(\.name) == details.map(\.0) && root.summary.map(\.value) == details.map(\.1))
    }

    @Test("Triggers that fired and compiling are the statement’s notes, worded as the plan view words them: catches notes that vanish")
    func notes() throws {
        let trigger = try Self.fixture("update-trigger")
        let notes = trigger.relational.statements.first?.properties.first { $0.name == "Notes" }?.children ?? []
        #expect(notes.count == trigger.triggers.count && notes.allSatisfy { $0.value.hasPrefix("Trigger ") })
        let jit = try Self.fixture("jit")
        if jit.jit != nil {
            let lines = jit.relational.statements.first?.properties.first { $0.name == "Notes" }?.children ?? []
            #expect(lines.contains { $0.value.hasPrefix("JIT compiled ") && $0.value.hasSuffix(", which the execution time includes.") })
        }
        #expect(try Self.fixture("index-scan").relational.statements.first?.properties.contains { $0.name == "Notes" } == false)
    }

    @Test("Node types become keys: catches icons keyed on text with spaces")
    func symbols() {
        #expect(PGExplainPlan.symbol("Seq Scan") == "seqScan")
        #expect(PGExplainPlan.symbol("Hash Left Join") == "hashLeftJoin")
        #expect(PGExplainPlan.symbol("WindowAgg") == "windowagg")
        #expect(PGExplainPlan.symbol("") == "")
    }
}

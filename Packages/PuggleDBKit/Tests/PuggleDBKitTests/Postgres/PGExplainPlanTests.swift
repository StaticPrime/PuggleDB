import Foundation
import Testing
@testable import PuggleDBKit

/// EXPLAIN plans read from what PostgreSQL 17 wrote (Fixtures/PostgresExplain).
@Suite("PostgreSQL EXPLAIN plans")
struct PGExplainPlanTests {
    static func fixture(_ name: String) throws -> PGExplainPlan {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/PostgresExplain"))
        return try PGExplainPlan.parse(json: String(decoding: try Data(contentsOf: url), as: UTF8.self))
    }

    static let analyzed = ["seq-scan", "index-scan", "hash-join-aggregate", "nested-loop-left-join", "merge-join", "cte-initplan", "cte-twice",
                           "subplan", "parallel", "parallel-hash-join", "jit", "update-trigger", "delete-cte", "window", "bitmap", "union",
                           "insert-returning", "parallel-verbose", "hash-join-aggregate-verbose"]

    @Test("Node names as text plans write them: Parallel, Partial and Finalize, aggregate strategies, join types, the change a ModifyTable makes")
    func nodeNames() throws {
        #expect(try Self.fixture("parallel").nodes.map(\.nodeType) == ["Finalize GroupAggregate", "Gather Merge", "Sort", "Partial HashAggregate", "Parallel Seq Scan"])
        #expect(try Self.fixture("hash-join-aggregate").nodes.map(\.nodeType) == ["Sort", "HashAggregate", "Hash Join", "Seq Scan", "Hash", "Seq Scan"])
        #expect(try Self.fixture("nested-loop-left-join").nodes.map(\.nodeType) == ["Nested Loop Left Join", "Index Scan", "Bitmap Heap Scan", "Bitmap Index Scan"])
        #expect(try Self.fixture("merge-join").root.nodeType == "Merge Join")
        #expect(try Self.fixture("update-trigger").root.nodeType == "Update")
        #expect(try Self.fixture("insert-returning").root.nodeType == "Insert")
        #expect(try Self.fixture("delete-cte").nodes.map(\.nodeType) == ["Aggregate", "Delete", "Index Scan", "CTE Scan"])
        #expect(try Self.fixture("bitmap").nodes.map(\.nodeType) == ["Bitmap Heap Scan", "BitmapOr", "Bitmap Index Scan", "Bitmap Index Scan"])
        #expect(try Self.fixture("parallel-hash-join").nodes.map(\.nodeType).contains("Parallel Hash Join"))
        #expect(try Self.fixture("window").root.nodeType == "WindowAgg")
    }

    @Test("Scans name their relation, alias and index; a whole-table scan is one worth an index")
    func relations() throws {
        let scan = try Self.fixture("seq-scan").root
        #expect(scan.relation == "orders" && scan.alias == "orders" && scan.isFullScan)
        #expect(try Self.fixture("parallel").nodes.last?.isFullScan == true)
        let index = try Self.fixture("index-scan").root
        #expect(index.index == "orders_pkey" && !index.isFullScan)
        #expect(index.planRows == 1 && index.planWidth > 0 && index.totalCost > index.startupCost)
        #expect(index.actualRows == 1 && index.loops == 1 && index.sharedHitBlocks != nil)
    }

    @Test("Each node's own time is its total less its children's, never below zero, and the times add up to the root's")
    func exclusiveTimes() throws {
        for name in Self.analyzed {
            let plan = try Self.fixture(name)
            for node in plan.nodes {
                let exclusive = try #require(node.exclusiveTime, "\(name): \(node.nodeType)")
                #expect(exclusive >= 0)
                #expect(exclusive <= PGExplainReader.inclusiveTime(node) ?? 0)
            }
            #expect(plan.planningTime != nil && plan.executionTime != nil)
            // Without CTEs, the times account for the root's, but for what clamping at zero adds.
            guard !plan.nodes.contains(where: { $0.subplanName?.hasPrefix("CTE ") == true }) else { continue }
            let total = plan.nodes.compactMap(\.exclusiveTime).reduce(0, +)
            #expect(total >= (PGExplainReader.inclusiveTime(plan.root) ?? 0) - 0.0001, "\(name)")
        }
    }

    @Test("A loop's time counts once per loop; under a Gather, the processes share the loops")
    func loopsAndWorkers() throws {
        let subplan = try Self.fixture("subplan")
        let scan = subplan.root.children[0]
        let counting = try #require(scan.children.first)
        #expect(counting.subplanName == "SubPlan 1" && counting.parentRelationship == "SubPlan" && counting.loops == 20)
        let countingTime = try #require(counting.actualTotalTime) * 20
        #expect(abs((PGExplainReader.inclusiveTime(counting) ?? 0) - countingTime) < 0.0001)
        #expect(abs((scan.exclusiveTime ?? 0) - max(0, (scan.actualTotalTime ?? 0) - countingTime)) < 0.0001)
        let parallel = try Self.fixture("parallel")
        let sort = parallel.nodes[2]
        #expect(sort.loops == 3 && sort.processes == 3)
        #expect(PGExplainReader.inclusiveTime(sort) == sort.actualTotalTime)
        #expect(parallel.nodes[1].details.contains { $0 == ("Workers Launched", "2") })
    }

    @Test("A CTE's time comes off the CTE Scans that read it, not off the node it hangs from")
    func commonTableExpressions() throws {
        let plan = try Self.fixture("cte-initplan")
        let cte = try #require(plan.nodes.first { $0.subplanName == "CTE recent" })
        let scan = try #require(plan.nodes.first { $0.nodeType == "CTE Scan" })
        let cteTime = try #require(PGExplainReader.inclusiveTime(cte))
        let scanTime = try #require(PGExplainReader.inclusiveTime(scan))
        let rootTime = try #require(PGExplainReader.inclusiveTime(plan.root))
        #expect(abs((plan.root.exclusiveTime ?? -1) - max(0, rootTime - scanTime)) < 0.0001)
        #expect(abs((scan.exclusiveTime ?? -1) - max(0, scanTime - cteTime)) < 0.0001)
        #expect(scan.details.contains { $0 == ("CTE Name", "recent") })
        #expect(plan.nodes.contains { $0.subplanName == "InitPlan 1" } && plan.nodes.contains { $0.subplanName == "InitPlan 2" })
        // Read by two scans, its time is shared between them by how long each took.
        let twice = try Self.fixture("cte-twice")
        let paid = try #require(twice.nodes.first { $0.subplanName == "CTE paid" })
        let scans = twice.nodes.filter { $0.nodeType == "CTE Scan" }
        #expect(scans.count == 2)
        let shared = scans.map { (PGExplainReader.inclusiveTime($0) ?? 0) - ($0.exclusiveTime ?? 0) }.reduce(0, +)
        #expect(abs(shared - min(PGExplainReader.inclusiveTime(paid) ?? 0, scans.compactMap(PGExplainReader.inclusiveTime).reduce(0, +))) < 0.001)
    }

    @Test("Triggers and JIT come with the plan")
    func triggersAndJIT() throws {
        let update = try Self.fixture("update-trigger")
        #expect(update.triggers.count == 1)
        let trigger = try #require(update.triggers.first)
        #expect(trigger.name == "orders_audit" && trigger.relation == "orders" && trigger.calls == 50 && trigger.time > 0)
        #expect(try Self.fixture("seq-scan").triggers.isEmpty)
        let jit = try #require(try Self.fixture("jit").jit)
        #expect(jit.functions == 5)
        #expect(jit.generationTime != nil && jit.inliningTime != nil && jit.optimizationTime != nil && jit.emissionTime != nil)
        #expect(abs((jit.totalTime ?? 0) - ((jit.generationTime ?? 0) + (jit.inliningTime ?? 0) + (jit.optimizationTime ?? 0) + (jit.emissionTime ?? 0))) < 0.01)
        #expect(try Self.fixture("seq-scan").jit == nil)
    }

    @Test("Details: conditions and the rows they removed, sort and hash details, output and workers with VERBOSE")
    func details() throws {
        let plan = try Self.fixture("hash-join-aggregate")
        let labels = Dictionary(plan.nodes.flatMap(\.details), uniquingKeysWith: { first, _ in first })
        #expect(labels["Hash Cond"] == "(o.customer_id = c.id)")
        #expect(labels["Filter"] == "(status = 'paid'::text)")
        #expect(labels["Rows Removed by Filter"] != nil)
        #expect(labels["Sort Key"] == "(count(*)) DESC")
        #expect(labels["Sort Method"] == "quicksort")
        #expect(labels["Sort Space"]?.hasSuffix("kB (Memory)") == true)
        #expect(labels["Group Key"] == "c.country")
        #expect(labels["Hash Buckets"] != nil && labels["Peak Memory Usage"]?.hasSuffix(" kB") == true)
        let verbose = try Self.fixture("hash-join-aggregate-verbose")
        #expect(verbose.root.details.contains { $0.0 == "Output" })
        let workers = try Self.fixture("parallel-verbose").nodes.flatMap(\.details).filter { $0.0.hasPrefix("Worker ") }
        #expect(workers.contains { $0.0 == "Worker 0" && $0.1.contains(" ms, ") })
        let merge = try Self.fixture("merge-join").root
        #expect(merge.details.contains { $0.0 == "Merge Cond" })
        #expect(try Self.fixture("bitmap").root.details.contains { $0.0 == "Recheck Cond" })
    }

    @Test("Without ANALYZE there are estimates only")
    func estimates() throws {
        let plan = try Self.fixture("hash-join-aggregate-estimates")
        #expect(plan.planningTime == nil && plan.executionTime == nil && plan.triggers.isEmpty)
        #expect(plan.nodes.allSatisfy { $0.actualTotalTime == nil && $0.exclusiveTime == nil && $0.loops == nil })
        #expect(plan.root.totalCost > 0)
        #expect(try Self.fixture("cte-initplan-estimates").nodes.count == 6)
    }

    @Test("Text that isn't a plan is refused")
    func refusing() {
        #expect(throws: DatabaseError.self) { try PGExplainPlan.parse(json: "not json") }
        #expect(throws: DatabaseError.self) { try PGExplainPlan.parse(json: #"[{"Planning Time": 1}]"#) }
        #expect((try? PGExplainPlan.parse(json: #"{"Plan": {"Node Type": "Result"}}"#))?.root.nodeType == "Result")
    }

    @Test("The EXPLAIN statement: JSON always, BUFFERS only with ANALYZE, the statement's last semicolon left out")
    func explainSQL() {
        #expect(PGExplainPlan.explainSQL(for: "SELECT 1;", analyze: true) == "EXPLAIN (FORMAT JSON, ANALYZE, BUFFERS) SELECT 1")
        #expect(PGExplainPlan.explainSQL(for: "SELECT 1", analyze: false) == "EXPLAIN (FORMAT JSON) SELECT 1")
        #expect(PGExplainPlan.explainSQL(for: "SELECT ';' ;;\n -- done", analyze: true, buffers: false, verbose: true)
                    == "EXPLAIN (FORMAT JSON, ANALYZE, VERBOSE) SELECT ';'")
        #expect(PGExplainPlan.explainSQL(for: "  UPDATE t SET a = /* one */ 1 -- note\n", analyze: false) == "EXPLAIN (FORMAT JSON) UPDATE t SET a = /* one */ 1")
    }
}

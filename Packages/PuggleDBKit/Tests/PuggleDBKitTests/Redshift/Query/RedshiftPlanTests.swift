import Foundation
import Testing
@testable import PuggleDBKit

/// Redshift's estimated plans: EXPLAIN's text as Redshift's documentation shows it (joins and how they move rows, sorts,
/// merges and network steps, Redshift Spectrum's steps, row-level security, the leader node), read into the shared model
/// with advice; plan files; and two plans compared.
@Suite("Redshift plans")
struct RedshiftPlanTests {
    /// A hash join whose inner table is broadcast.
    static let hashJoin = """
    XN Hash Join DS_BCAST_INNER  (cost=0.14..6600286.07 rows=8798 width=84)
      Hash Cond: ("outer".catid = "inner".catid)
      ->  XN Seq Scan on event  (cost=0.00..87.98 rows=8798 width=35)
      ->  XN Hash  (cost=0.11..0.11 rows=11 width=49)
            ->  XN Seq Scan on category  (cost=0.00..0.11 rows=11 width=49)
    """

    /// The same join as a merge join.
    static let mergeJoin = """
    XN Merge Join DS_DIST_NONE  (cost=0.00..6285.93 rows=8798 width=84)
      Merge Cond: ("outer".catid = "inner".catid)
      ->  XN Seq Scan on event  (cost=0.00..87.98 rows=8798 width=35)
      ->  XN Seq Scan on category  (cost=0.00..0.11 rows=11 width=49)
    """

    /// An ordered aggregate: merge, network, sort, aggregate, scan.
    static let ordered = """
    XN Merge  (cost=1000000000136.38..1000000000137.82 rows=576 width=12)
      Merge Key: sum(sales.pricepaid)
      ->  XN Network  (cost=1000000000136.38..1000000000137.82 rows=576 width=12)
            Send to leader
            ->  XN Sort  (cost=1000000000136.38..1000000000137.82 rows=576 width=12)
                  Sort Key: sum(sales.pricepaid)
                  ->  XN HashAggregate  (cost=106.42..107.86 rows=576 width=12)
                        ->  XN Seq Scan on sales s  (cost=0.00..86.42 rows=8000 width=12)
                              Filter: (pricepaid > 100.00)
    """

    /// A join without a condition, and Redshift's warning about it.
    static let nestedLoop = """
    XN Nested Loop DS_BCAST_INNER  (cost=0.00..23476440.10 rows=16000000 width=36)
      ->  XN Seq Scan on sales  (cost=0.00..1724.56 rows=172456 width=8)
      ->  XN Seq Scan on users  (cost=0.00..499.90 rows=49990 width=28)
    ----- Nested Loop Join in the query plan - review the join predicates to avoid Cartesian products -----
    """

    /// A query on Redshift Spectrum's external table, its steps in S3 under the compute nodes' scan.
    static let spectrum = """
    XN Limit  (cost=1001055770628.63..1001055770628.65 rows=10 width=31)
      ->  XN Merge  (cost=1001055770628.63..1001055770629.13 rows=200 width=31)
            Merge Key: sum(sales.derived_col2)
            ->  XN Network  (cost=1001055770628.63..1001055770629.13 rows=200 width=31)
                  Send to leader
                  ->  XN Sort  (cost=1001055770628.63..1001055770629.13 rows=200 width=31)
                        Sort Key: sum(sales.derived_col2)
                        ->  XN HashAggregate  (cost=1055770620.49..1055770620.99 rows=200 width=31)
                              ->  XN Hash Join DS_BCAST_INNER  (cost=3119.97..1055769620.49 rows=200000 width=31)
                                    Hash Cond: ("outer".derived_col1 = "inner".eventid)
                                    ->  XN S3 Query Scan sales  (cost=3010.00..5010.50 rows=200000 width=31)
                                          ->  S3 HashAggregate  (cost=3010.00..3010.50 rows=200000 width=16)
                                                ->  S3 Seq Scan spectrum.sales location:"s3://redshift-downloads/tickit/spectrum/sales" format:TEXT  (cost=0.00..2150.00 rows=172000 width=16)
                                                      Filter: (pricepaid > 30.00)
                                    ->  XN Hash  (cost=87.98..87.98 rows=8798 width=4)
                                          ->  XN Seq Scan on event  (cost=0.00..87.98 rows=8798 width=4)
    """

    func plan(_ text: String, sql: String = "SELECT 1") throws -> RelationalPlan {
        try RedshiftExplain.plan(fromResults: [Scripted.result(["QUERY PLAN"], text.components(separatedBy: "\n").map { [$0] })], statement: sql)
    }

    func property(_ name: String, of node: RelationalPlanNode) -> String? {
        node.properties.first { $0.name == name }?.value
    }

    // MARK: Reading EXPLAIN

    @Test("A hash join: its operations and objects, costs and rows, how it moves rows, and its inputs")
    func hashJoin() throws {
        let plan = try plan(Self.hashJoin, sql: "SELECT * FROM event JOIN category USING (catid)")
        #expect(!plan.isActual && plan.statements.count == 1 && plan.sourceFormat == .json)
        let statement = try #require(plan.statements.first)
        #expect(statement.kind == "Estimated" && statement.text == "SELECT * FROM event JOIN category USING (catid)" && statement.estimatedCost == 6600286.07)
        let root = try #require(plan.root)
        #expect(root.id == 1 && root.operation == "Hash Join" && root.symbol == "hashJoin" && root.estimatedRows == 8798 && root.estimatedCost == 6600286.07)
        #expect(property("Hash Cond", of: root) == "(\"outer\".catid = \"inner\".catid)")
        #expect(property("Distribution", of: root) == "DS_BCAST_INNER: A copy of the whole inner table is broadcast to every compute node.")
        #expect(property("Runs on", of: root) == "Compute nodes" && property("Startup cost", of: root) == "0.14" && property("Total cost", of: root) == "6600286.07")
        #expect(property("Estimated row width", of: root) == "84 bytes")
        #expect(root.warnings.map(\.kind) == ["distribution"])
        #expect(root.children.map(\.operation) == ["Seq Scan", "Hash"] && root.children.map(\.id) == [2, 3])
        #expect(root.children[0].object == "event" && root.children[0].symbol == "seqScan" && root.children[0].estimatedRows == 8798)
        #expect(root.children[1].symbol == "hash" && root.children[1].children.map(\.object) == ["category"] && root.children[1].children[0].id == 4)
        #expect(plan.nodes.count == 4)
    }

    @Test("Merges, network steps, sorts and aggregates, with their keys, filters and aliases as details")
    func orderedAggregate() throws {
        let root = try #require(try plan(Self.ordered).root)
        #expect(root.symbol == "merge" && property("Merge Key", of: root) == "sum(sales.pricepaid)" && root.estimatedCost == 1000000000137.82)
        #expect(property("Total cost", of: root) == "1000000000137.82")
        let network = try #require(root.children.first)
        #expect(network.symbol == "network" && network.properties.contains { $0.name == "Send to leader" && $0.value.isEmpty })
        let sort = try #require(network.children.first)
        #expect(sort.symbol == "sort" && property("Sort Key", of: sort) == "sum(sales.pricepaid)")
        let aggregate = try #require(sort.children.first)
        #expect(aggregate.operation == "HashAggregate" && aggregate.symbol == "hashAggregate")
        let scan = try #require(aggregate.children.first)
        #expect(scan.object == "sales" && scan.summary.first { $0.name == "Alias" }?.value == "s" && property("Filter", of: scan) == "(pricepaid > 100.00)")
        #expect(scan.children.isEmpty && scan.warnings.isEmpty)
    }

    @Test("A nested loop without a condition is flagged, and Redshift's own warning lines go to the statement")
    func warnings() throws {
        let plan = try plan(Self.nestedLoop)
        let root = try #require(plan.root)
        #expect(root.symbol == "nestedLoop" && root.warnings.map(\.kind) == ["distribution", "NoJoinPredicate"])
        #expect(plan.statements[0].warnings == [RelationalPlanWarning(kind: "nestedLoop", message:
            "Nested Loop Join in the query plan - review the join predicates to avoid Cartesian products")])

        let filtered = try #require(try self.plan("""
        XN Nested Loop DS_DIST_NONE  (cost=0.00..100.00 rows=10 width=8)
          Join Filter: ("outer".a < "inner".b)
          ->  XN Seq Scan on t  (cost=0.00..1.00 rows=10 width=4)
          ->  XN Seq Scan on u  (cost=0.00..1.00 rows=10 width=4)
        """).root)
        #expect(filtered.warnings.map(\.kind) == ["nestedLoop"])

        // Warnings before the plan, after it, and with en dashes.
        let statistics = try self.plan("""
        ----- Tables missing statistics: mytable -----
        XN Seq Scan on mytable  (cost=0.00..0.10 rows=10 width=4)
        ––––– Update statistics by running the ANALYZE command on these tables –––––
        """)
        #expect(statistics.statements.count == 1 && statistics.statements[0].warnings.map(\.kind) == ["statistics", "statistics"])
        #expect(statistics.statements[0].warnings.map(\.message)
            == ["Tables missing statistics: mytable", "Update statistics by running the ANALYZE command on these tables"])
    }

    @Test("A hash join hashing the larger input says the statistics are likely out of date")
    func staleStatistics() throws {
        let root = try #require(try plan("""
        XN Hash Join DS_DIST_NONE  (cost=1.25..700.00 rows=100 width=8)
          Hash Cond: ("outer".id = "inner".id)
          ->  XN Seq Scan on small  (cost=0.00..1.00 rows=100 width=4)
          ->  XN Hash  (cost=1.25..1.25 rows=50000 width=4)
                ->  XN Seq Scan on big  (cost=0.00..500.00 rows=50000 width=4)
        """).root)
        #expect(root.warnings.map(\.kind) == ["statistics"])
        #expect(try plan(Self.hashJoin).root?.warnings.contains { $0.kind == "statistics" } == false)
    }

    @Test("Redshift Spectrum's steps: where each runs, the external table's location and format, and partitions")
    func spectrum() throws {
        let plan = try plan(Self.spectrum)
        let nodes = plan.nodes
        #expect(nodes.map(\.symbol) == ["limit", "merge", "network", "sort", "hashAggregate", "hashJoin", "s3QueryScan", "s3Aggregate", "s3Scan", "hash", "seqScan"])
        #expect(nodes.map(\.id) == Array(1...11))
        let query = nodes[6]
        #expect(query.object == "sales" && property("Runs on", of: query) == "Compute nodes")
        #expect(property("Runs on", of: nodes[7]) == "Redshift Spectrum" && nodes[7].operation == "S3 HashAggregate")
        let scan = nodes[8]
        #expect(scan.operation == "S3 Seq Scan" && scan.object == "spectrum.sales" && property("Runs on", of: scan) == "Redshift Spectrum")
        #expect(property("Location", of: scan) == "s3://redshift-downloads/tickit/spectrum/sales" && property("Format", of: scan) == "TEXT")
        #expect(property("Filter", of: scan) == "(pricepaid > 30.00)" && scan.estimatedRows == 172000)
        #expect(plan.root?.estimatedCost == 1001055770628.65)

        let partitions = try #require(try self.plan("""
        XN Partition Loop  (cost=0.00..400000.00 rows=10000 width=16)
          ->  XN Seq Scan PartitionInfo of spectrum.sales_part  (cost=0.00..10.00 rows=1 width=4)
                Filter: ((saledate >= '2008-01-01'::date) AND (saledate <= '2008-01-31'::date))
          ->  XN S3 Query Scan sales_part  (cost=0.00..3.50 rows=200 width=16)
                ->  S3 Seq Scan spectrum.sales_part location:"s3://bucket/sales part" format:PARQUET  (cost=0.00..2.00 rows=200 width=16)
        """).root)
        #expect(partitions.symbol == "partitionLoop" && partitions.children.map(\.symbol) == ["partitionInfo", "s3QueryScan"])
        #expect(partitions.children[0].object == "spectrum.sales_part" && partitions.children[0].operation == "Seq Scan PartitionInfo")
        #expect(property("Location", of: partitions.children[1].children[0]) == "s3://bucket/sales part")
    }

    @Test("Row-level security, the leader node, subqueries with quoted names, and very large costs")
    func otherOperations() throws {
        let secure = try #require(try plan("XN RLS SecureScan rls_tickit_sales  (cost=0.00..1.00 rows=10 width=4)").root)
        #expect(secure.symbol == "secureScan" && secure.operation == "RLS SecureScan" && secure.object == "rls_tickit_sales")
        let leader = try #require(try plan("LD Seq Scan on pg_class  (cost=0.00..12.89 rows=489 width=68)").root)
        #expect(leader.symbol == "seqScan" && leader.object == "pg_class" && property("Runs on", of: leader) == "Leader node")
        let union = try #require(try plan("""
        XN Append  (cost=0.00..0.06 rows=2 width=0)
          ->  XN Subquery Scan "*SELECT* 1"  (cost=0.00..0.03 rows=1 width=0)
                ->  XN Result  (cost=0.00..0.01 rows=1 width=0)
          ->  XN Subquery Scan "*SELECT* 2"  (cost=0.00..0.03 rows=1 width=0)
                ->  XN Result  (cost=0.00..0.01 rows=1 width=0)
        """).root)
        #expect(union.symbol == "append" && union.children.map(\.object) == ["*SELECT* 1", "*SELECT* 2"])
        #expect(union.children.map(\.symbol) == ["subqueryScan", "subqueryScan"] && union.children[0].children[0].symbol == "result")
        let huge = try #require(try plan("XN Sort  (cost=1.5e+16..1.5e+16 rows=1 width=4)").root)
        #expect(huge.estimatedCost == 1.5e16 && property("Total cost", of: huge) == "1.5e+16")
    }

    @Test("Text without its indentation, with tabs, after EXPLAIN VERBOSE's node dump, and with two plans")
    func layouts() throws {
        // A copy that lost its indentation: every step with an arrow goes under the top.
        let flat = try #require(try plan("""
        XN Hash Join DS_DIST_NONE  (cost=0.14..100.00 rows=10 width=8)
        Hash Cond: ("outer".id = "inner".id)
        ->  XN Seq Scan on a  (cost=0.00..1.00 rows=10 width=4)
        ->  XN Hash  (cost=0.11..0.11 rows=11 width=4)
        ->  XN Seq Scan on b  (cost=0.00..0.11 rows=11 width=4)
        """).root)
        #expect(flat.children.map(\.operation) == ["Seq Scan", "Hash", "Seq Scan"] && property("Hash Cond", of: flat) == "(\"outer\".id = \"inner\".id)")

        let tabs = try #require(try plan("XN Merge  (cost=1.00..2.00 rows=1 width=4)\n\t->  XN Network  (cost=1.00..2.00 rows=1 width=4)\n"
            + "\t\t->  XN Seq Scan on t  (cost=0.00..1.00 rows=1 width=4)").root)
        #expect(tabs.children.first?.children.first?.object == "t")

        let verbose = try plan("""
           {SEQSCAN
           :startup_cost 0.00
           :total_cost 87.98
           :plan_rows 8798
           :plan_width 35
           }

        XN Seq Scan on event  (cost=0.00..87.98 rows=8798 width=35)
        """)
        #expect(verbose.nodes.map(\.object) == ["event"] && verbose.statements[0].warnings.isEmpty)

        let two = try plan("XN Seq Scan on a  (cost=0.00..1.00 rows=1 width=4)\nXN Seq Scan on b  (cost=0.00..1.00 rows=1 width=4)", sql: "SELECT")
        #expect(two.statements.map(\.id) == [1, 2] && two.statements.map(\.text) == ["SELECT", ""] && two.nodes.map(\.object) == ["a", "b"])
    }

    @Test("A console's EXPLAIN, its rows, a plan file of PuggleDB's and EXPLAIN's text open as plans; anything else is refused in a sentence")
    func documents() throws {
        let plan = try plan(Self.hashJoin, sql: "SELECT 2")
        let reopened = try RedshiftExplain.plan(fromFile: RedshiftExplain.fileData(of: plan))
        #expect(reopened.statements == plan.statements && !reopened.isActual)
        #expect(RedshiftExplain.readableSource(of: plan) == Self.hashJoin)
        #expect(RedshiftExplain.isPlanText(plan.source) && RedshiftExplain.isPlanText(Self.hashJoin))
        #expect(!RedshiftExplain.isPlanText("{\"a\": 1}") && !RedshiftExplain.isPlanText("hello") && !RedshiftExplain.isPlanText(""))
        #expect(plan.source.contains("\"redshiftPlan\" : 1"))

        // EXPLAIN's text saved as a file, with a byte order mark and CRLF line ends, or in UTF-16.
        let crlf = Data([0xEF, 0xBB, 0xBF]) + Data(Self.hashJoin.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        #expect(try RedshiftExplain.plan(fromFile: crlf).nodes.count == 4)
        let utf16 = try #require(Self.hashJoin.data(using: .utf16))
        #expect(try RedshiftExplain.plan(fromFile: utf16).nodes.count == 4)
        #expect(try RedshiftExplain.plan(fromText: Self.nestedLoop).root?.symbol == "nestedLoop")
        // A result whose column isn't named QUERY PLAN, holding the plan.
        let unnamed = [Scripted.result(["plan"], Self.hashJoin.components(separatedBy: "\n").map { [$0] })]
        #expect(try RedshiftExplain.plan(fromResults: unnamed).nodes.count == 4)

        #expect(throws: RedshiftPlanError.self) { try RedshiftExplain.plan(fromFile: Data("{\"a\": 1}".utf8)) }
        #expect(throws: RedshiftPlanError.self) { try RedshiftExplain.plan(fromFile: Data("{\"redshiftPlan\": 1, \"isActual\": \"no\"}".utf8)) }
        #expect(throws: RedshiftPlanError.self) { try RedshiftExplain.plan(fromFile: Data("hello".utf8)) }
        #expect(throws: RedshiftPlanError.self) { try RedshiftExplain.plan(fromResults: []) }
        #expect(throws: RedshiftPlanError.self) { try RedshiftExplain.plan(fromResults: [Scripted.result(["QUERY PLAN"], [["----- Tables missing statistics: t -----"]])]) }
    }

    @Test("The dialect's script is EXPLAIN without the statement's own EXPLAIN or semicolons, for estimated and actual plans alike")
    func scripts() throws {
        let dialect = RedshiftDialect()
        #expect(dialect.explainScript(for: "  SELECT 1;; ", analyze: false) == ["EXPLAIN SELECT 1"])
        #expect(dialect.explainScript(for: "explain verbose SELECT 1", analyze: true) == ["EXPLAIN SELECT 1"])
        #expect(dialect.explainScript(for: "EXPLAIN\nSELECT verbose FROM t", analyze: false) == ["EXPLAIN SELECT verbose FROM t"])
        #expect(try dialect.plan(from: [Scripted.result(["QUERY PLAN"], [["XN Seq Scan on t  (cost=0.00..1.00 rows=1 width=4)"]])], analyze: false).root?.object == "t")
        #expect(RedshiftExplain.firstWord("/* hi */ -- there\n (WITH x AS (SELECT 1) SELECT * FROM x)") == "WITH")
        #expect(RedshiftExplain.isExplainable("CREATE TEMP TABLE t DISTKEY(a) AS SELECT 1 AS a") && !RedshiftExplain.isExplainable("CREATE VIEW v AS SELECT 1"))
        #expect(!RedshiftExplain.isExplainable("CREATE TABLE t (a int)") && !RedshiftExplain.isExplainable("VACUUM t"))
        #expect(RedshiftExplain.isExplainable("MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN DELETE"))
        #expect(RedshiftExplain.changesData("SELECT * INTO new_t FROM t") && !RedshiftExplain.changesData("SELECT (SELECT 1) AS into_x FROM t"))
        #expect(!RedshiftExplain.changesData("WITH x AS (SELECT 1) SELECT * FROM x") && RedshiftExplain.changesData("DELETE FROM t"))
    }

    @Test("Operations described by their icon keys")
    func descriptions() {
        for symbol in ["seqScan", "s3Scan", "s3QueryScan", "s3Aggregate", "partitionInfo", "partitionLoop", "secureScan", "federatedScan", "subqueryScan",
                       "hashJoin", "mergeJoin", "nestedLoop", "hash", "hashAggregate", "aggregate", "sort", "merge", "network", "limit", "unique", "append",
                       "setOperation", "window", "result"] {
            #expect(RedshiftExplain.description(ofSymbol: symbol)?.hasSuffix(".") == true, "\(symbol)")
        }
        #expect(RedshiftExplain.description(ofSymbol: "tableScan") == nil)
        #expect(RedshiftPlanText.symbol("XN PG Query Scan") == "federatedScan" && RedshiftPlanText.symbol("Hash Right Join") == "hashJoin")
        #expect(RedshiftPlanText.symbol("GroupAggregate") == "groupAggregate" && RedshiftPlanText.symbol("Hash Intersect All") == "setOperation")
        #expect(RedshiftPlanText.symbol("Merge Left Join") == "mergeJoin" && RedshiftPlanText.symbol("Nested Loop Left Join") == "nestedLoop")
    }

    // MARK: Comparing

    @Test("Two plans compared: a hash join and a merge join of the same tables share their scans; the same plan matches whole")
    func comparison() throws {
        let hash = try #require(try plan(Self.hashJoin).statements.first)
        let merge = try #require(try plan(Self.mergeJoin).statements.first)
        let compared = RedshiftPlanComparison.compare(hash, merge)
        #expect(compared.matches == [RedshiftPlanComparison.Match(group: 0, left: [2], right: [2]), RedshiftPlanComparison.Match(group: 1, left: [4], right: [3])])
        #expect(RedshiftPlanComparison.compare(hash, hash).matches == [RedshiftPlanComparison.Match(group: 0, left: [1, 2, 3, 4], right: [1, 2, 3, 4])])
        #expect(RedshiftPlanComparison.compare(hash, RelationalPlanStatement(id: 1)).matches.isEmpty)
        // Scans of a table and of an external table read the same data.
        let s3 = try #require(try plan("S3 Seq Scan public.event location:\"s3://b/e\" format:PARQUET  (cost=0.00..1.00 rows=1 width=4)").statements.first)
        let local = try #require(try plan("XN Seq Scan on spectrum.event  (cost=0.00..1.00 rows=1 width=4)").statements.first)
        #expect(RedshiftPlanComparison.compare(s3, local).matches.count == 1)
        #expect(RedshiftPlanComparison.compare(s3, local, ignoringDatabase: false).matches.isEmpty)

        let left = try #require(hash.root?.children.first)
        let right = try #require(merge.root?.children.first)
        #expect(RedshiftPlanComparison.differences(between: left, and: right).isEmpty)
        let other = try #require(try plan("XN Seq Scan on event  (cost=0.00..90.00 rows=9000 width=35)").root)
        #expect(RedshiftPlanComparison.differences(between: left, and: other) == ["Total cost", "Estimated rows"])
    }
}

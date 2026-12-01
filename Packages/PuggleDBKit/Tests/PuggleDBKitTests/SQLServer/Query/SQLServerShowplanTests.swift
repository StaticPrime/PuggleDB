import Foundation
import Testing
@testable import PuggleDBKit

/// Showplan XML read into plans: statements, operators and their names, estimates and actuals over threads, warnings,
/// missing indexes and parameters; and plans found in results, read from files, and asked for.
@Suite("SQL Server showplans", .timeLimit(.minutes(1)))
struct SQLServerShowplanTests {
    private func plan(_ xml: String) throws -> RelationalPlan {
        try SQLServerShowplan.plan(fromXML: xml)
    }

    // MARK: Reading

    @Test("An estimated join reads as its statement and operators, with names, objects, estimates and own costs: catches a plan tree drawn without its scan")
    func estimatedJoin() throws {
        let plan = try plan(SQLServerShowplanFixtures.writtenJoin)
        #expect(!plan.isActual && plan.sourceFormat == .xml && plan.statements.count == 1)
        let statement = plan.statements[0]
        #expect(statement.kind == "SELECT" && statement.text.hasPrefix("SELECT o.id, c.name") && statement.text.hasSuffix("o.total > @p"))
        #expect(statement.estimatedCost == 0.0563 && statement.costShare == 1 && statement.compileTime == 3 && statement.degreeOfParallelism == 1)
        #expect(statement.earlyAbortReason == "GoodEnoughPlanFound" && statement.executionTime == nil)
        let root = try #require(statement.root)
        #expect(root.id == 0 && root.operation == "Nested Loops (Inner Join)" && root.symbol == "nestedLoops" && root.children.count == 2)
        #expect(abs((root.operatorCost ?? 0) - 0.0001) < 1e-9)
        let scan = root.children[0]
        #expect(scan.operation == "Clustered Index Scan" && scan.symbol == "clusteredIndexScan" && scan.object == "dbo.Orders" && scan.index == "PK_Orders")
        #expect(scan.properties.first == RelationalPlanProperty(name: "Alias", value: "o") && !scan.properties.contains { $0.name == "Buffers" })
        #expect(scan.estimatedRows == 12.5 && scan.estimatedRowsRead == 1000 && scan.estimatedIO == 0.0127 && scan.estimatedExecutions == 1)
        let seek = root.children[1]
        #expect(seek.operation == "Clustered Index Seek" && seek.estimatedExecutions == 12.5 && seek.executionMode == "Row" && !seek.isParallel)
        #expect(seek.actualRows == nil && plan.nodes.count == 3)
    }

    @Test("Under each step go its seek keys, predicate and join columns written out, not its object or output: catches a seek shown without what it seeks")
    func summaries() throws {
        let root = try #require(try plan(SQLServerShowplanFixtures.writtenJoin).root)
        let scan = Dictionary(root.children[0].summary.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        #expect(scan == ["Predicate": "[shop].[dbo].[Orders].[total] as [o].[total]>[@p]"])
        let output = try #require(root.children[0].properties.first { $0.name == "Output List" })
        #expect(output.value == "[o].[id], [o].[customer_id]")
        let seek = Dictionary(root.children[1].summary.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        #expect(seek["Seek Predicates"] == "Seek Keys[1]: Prefix: [c].[id] = [shop].[dbo].[Orders].[customer_id] as [o].[customer_id]")
        #expect(Dictionary(root.summary.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })["Outer References"] == "[o].[customer_id]")
    }

    @Test("Every property is kept, nested, named in words, with the figures worked out from the attributes first: catches properties lost to an unknown element")
    func properties() throws {
        let root = try #require(try plan(SQLServerShowplanFixtures.writtenJoin).root)
        let seek = root.children[1]
        let names = seek.properties.map(\.name)
        #expect(names.prefix(4) == ["Alias", "Estimated Operator Cost", "Estimated Executions", "Estimated Rows for All Executions"])
        #expect(names.contains("Physical Operation") && names.contains("Estimated Rows Per Execution") && names.contains("Scan Direction"))
        #expect(names.contains("Seek Predicates") && names.contains("Object") && names.contains("Output List"))
        let object = try #require(seek.properties.first { $0.name == "Object" })
        #expect(object.children.first { $0.name == "Index Kind" }?.value == "Clustered")
        #expect(seek.properties.first { $0.name == "Ordered" }?.value == "Yes")
        let statement = try plan(SQLServerShowplanFixtures.writtenJoin).statements[0]
        #expect(statement.properties.contains { $0.name == "SET Options" && $0.children.contains { $0.name == "ARITHABORT" && $0.value == "Yes" } })
        // The cards the plan view shows on top, beside the ones its fields give, and no notes without anything to say.
        #expect(statement.properties.first == RelationalPlanProperty(name: "Summary", children: [
            RelationalPlanProperty(name: "Cardinality estimator", value: "160"), RelationalPlanProperty(name: "Optimization", value: "Full"),
        ]))
        #expect(!statement.properties.contains { $0.name == "Notes" })
        #expect(statement.properties.contains { $0.name == "Cardinality Estimation Model Version" && $0.value == "160" })
        #expect(statement.properties.contains { $0.name == "Optimizer Hardware Properties" })
    }

    @Test("Missing indexes come once each with a named CREATE INDEX, keys before includes: catches the same hint shown twice or a script without a name")
    func missingIndexes() throws {
        let statement = try plan(SQLServerShowplanFixtures.writtenJoin).statements[0]
        #expect(statement.missingIndexes.count == 1)
        let index = statement.missingIndexes[0]
        #expect(index.impact == 85.123 && index.database == "shop" && index.schema == "dbo" && index.table == "Orders")
        #expect(index.equality.isEmpty && index.inequality == ["total"] && index.include == ["customer_id"])
        #expect(index.createStatement == "CREATE NONCLUSTERED INDEX [IX_Orders_total] ON [dbo].[Orders] ([total]) INCLUDE ([customer_id]);")
        let script = SQLServerShowplan.missingIndexScript(index)
        #expect(script.contains("85.123%") && script.contains(index.createStatement) && script.hasPrefix("/*\n"))
        let memoryOptimized = SQLServerShowplanReader.createStatement(for: RelationalMissingIndex(impact: 1, database: "d", schema: "s", table: "t",
                                                                                                 equality: ["a b"], include: ["c"]), memoryOptimized: true)
        #expect(memoryOptimized == "ALTER TABLE [s].[t] ADD INDEX [IX_t_a_b] NONCLUSTERED ([a b]);")
    }

    @Test("Warnings and parameters read as sentences and values without the plan’s parentheses: catches a compiled value shown as (100.00)")
    func warningsAndParameters() throws {
        let statement = try plan(SQLServerShowplanFixtures.writtenJoin).statements[0]
        #expect(statement.warnings == [RelationalPlanWarning(kind: "PlanAffectingConvert",
                                                             message: "The conversion in CONVERT_IMPLICIT(nvarchar(20),[o].[code],0)=[@code] may affect whether an index can be sought in the plan.")])
        #expect(statement.parameters == [RelationalPlanParameter(name: "@p", compiledValue: "100.00", type: "decimal(10,2)")])
        #expect(statement.properties.contains { $0.name == "Parameters" && $0.children.first?.value == "100.00" })
    }

    @Test("An actual plan adds its threads up, rows per execution and time of each step’s own: catches a parallel scan counted once per thread, or a join’s time counted twice")
    func actualPlan() throws {
        let plan = try plan(SQLServerShowplanFixtures.writtenParallelActual)
        #expect(plan.isActual)
        let statement = plan.statements[0]
        #expect(statement.executionTime == 25 && statement.degreeOfParallelism == 2 && statement.memoryGrantKB == 1056)
        let gather = try #require(statement.root)
        #expect(gather.operation == "Parallelism (Gather Streams)" && gather.symbol == "parallelism" && gather.isParallel)
        // Row mode reports each operator’s inputs’ time with its own: 24 ms less the hash’s 22 is the gather’s own 2.
        #expect(gather.actualRows == 2 && gather.actualExecutions == 1 && gather.actualTimeMs == 2)
        let hash = gather.children[0]
        #expect(hash.operation == "Hash Match (Aggregate)" && hash.actualRows == 1 && hash.actualExecutions == 2)
        #expect(hash.actualTimeMs == 10 && hash.actualCPUms == 17)
        #expect(hash.warnings.map(\.kind) == ["SpillToTempDb", "HashSpillDetails"])
        #expect(hash.warnings[0].message == "The operator spilled to tempdb at spill level 1, on 2 threads.")
        #expect(hash.warnings[1].message == "The hash wrote 128 pages to tempdb and read 96, with 1024 KB of memory granted and 1024 KB used.")
        let scan = hash.children[0]
        // Two threads ran the scan once each: 50,000 rows an execution, 100,000 in all.
        #expect(scan.operation == "Table Scan" && scan.actualRows == 50_000 && scan.actualRowsRead == 50_000 && scan.actualExecutions == 2)
        #expect(scan.actualLogicalReads == 820 && scan.actualTimeMs == 12 && scan.actualCPUms == 20 && scan.executionMode == "Row")
        #expect(scan.properties.first == RelationalPlanProperty(name: "Buffers", value: "820 logical, 0 physical"))
        let rows = try #require(scan.properties.first { $0.name == "Actual Rows for All Executions" })
        #expect(rows.value == "100000" && rows.children.map(\.name) == ["Thread 2", "Thread 1", "Thread 0"])
        let cards = Dictionary((statement.properties.first { $0.name == "Summary" }?.children ?? []).map { ($0.name, $0.value) },
                               uniquingKeysWith: { first, _ in first })
        #expect(cards["CPU time"] == "40 ms" && cards["Logical reads"] == "820" && cards["Memory used"] != nil)
        #expect(scan.properties.contains { $0.name == "Actual I/O" && $0.children.contains { $0.name == "Logical Reads" && $0.value == "820" } })
        // The longest waits first, as people read them.
        let waits = try #require(statement.properties.first { $0.name == "Waits" })
        #expect(waits.children.map(\.name) == ["SOS_SCHEDULER_YIELD", "CXPACKET"])
    }

    @Test("Every kind of statement is read in order: an IF’s condition then its branches, a cursor over its operations, a USE: catches statements inside IF left out")
    func statements() throws {
        let plan = try plan(SQLServerShowplanFixtures.writtenStatements)
        #expect(plan.statements.map(\.kind) == ["COND", "SELECT", "PRINT", "DECLARE CURSOR", "USE DATABASE"])
        #expect(plan.statements.map(\.id) == [1, 2, 3, 4, 5])
        #expect(plan.statements[0].text == "IF EXISTS (SELECT 1 FROM dbo.Orders WHERE id = 1)")
        let condition = try #require(plan.statements[0].root)
        #expect(condition.operation == "Nested Loops (Left Semi Join)")
        #expect(condition.children[1].operation == "Key Lookup" && condition.children[1].symbol == "keyLookup")
        let columnstore = try #require(plan.statements[1].root)
        #expect(columnstore.operation == "Columnstore Index Scan" && columnstore.symbol == "columnstoreIndexScan" && columnstore.executionMode == "Batch")
        #expect(plan.statements[2].root == nil && plan.statements[4].root == nil)
        let cursor = try #require(plan.statements[3].root)
        #expect(cursor.operation == "Cursor (Dynamic)" && cursor.symbol == "dynamic" && cursor.id < 0)
        #expect(cursor.children.map(\.operation) == ["Fetch Query"] && cursor.children[0].children.first?.operation == "Clustered Index Scan")
        let shares = plan.statements.map { $0.costShare ?? -1 }
        #expect(abs(shares[1] - 0.5 / 0.5132831) < 1e-9 && shares[2] == -1)
    }

    @Test("Operators and attributes the reader doesn’t know are kept and never fail the plan: catches a plan from a newer server that won’t open")
    func lenient() throws {
        let plan = try plan(SQLServerShowplanFixtures.writtenUnknown)
        let root = try #require(plan.root)
        #expect(root.operation == "Quantum Seek" && root.symbol == "iteratorCatchAll" && root.object == "dbo.Docs")
        #expect(root.properties.contains { $0.name == "Future Rel Op Attribute" && $0.value == "42" })
        #expect(root.properties.contains { $0.name == "Strength" && $0.value == "11" })
        #expect(plan.statements[0].properties.contains { $0.name == "Future Element" })
        #expect(SQLServerShowplan.description(ofSymbol: "keyLookup") != nil && SQLServerShowplan.description(ofSymbol: root.symbol) != nil)
    }

    @Test("Text that isn’t a plan throws a sentence: catches a crash on a cell that only looks like XML")
    func notAPlan() {
        #expect(throws: SQLServerPlanError.self) { try SQLServerShowplan.plan(fromXML: "<html><body/></html>") }
        #expect(throws: SQLServerPlanError.self) { try SQLServerShowplan.plan(fromXML: "<ShowPlanXML><unclosed") }
        #expect(throws: SQLServerPlanError.self) { try SQLServerShowplan.plan(fromDocuments: []) }
    }

    // MARK: Documents and files

    @Test("Plans are found in results by their column, and several documents read as one plan saved as one file: catches an actual plan’s later statements dropped")
    func documents() throws {
        let showplan = RelationalResult(columns: [RelationalColumn(name: SQLServerShowplan.resultColumnName, type: RelationalTestTypes.nvarchar)],
                                        rows: [[SQLServerShowplanFixtures.writtenJoin]])
        let rows = Scripted.result(["id"], [["1"]])
        let unnamed = RelationalResult(columns: [RelationalColumn(name: "", type: RelationalTestTypes.nvarchar)], rows: [[SQLServerShowplanFixtures.writtenParallelActual]])
        #expect(SQLServerShowplan.isShowplanResult(showplan) && SQLServerShowplan.isShowplanResult(unnamed) && !SQLServerShowplan.isShowplanResult(rows))
        let documents = SQLServerShowplan.documents(in: [rows, showplan, rows, unnamed])
        #expect(documents.count == 2)
        let plan = try SQLServerDialect(server: nil).plan(from: [rows, showplan, rows, unnamed], analyze: true)
        #expect(plan.isActual && plan.statements.map(\.id) == [1, 2] && plan.statements.map(\.kind) == ["SELECT", "SELECT"])
        // The source is one document with both batches, which reads back as the same statements.
        #expect(plan.source.components(separatedBy: "<Batch>").count == 3 && plan.source.components(separatedBy: "<ShowPlanXML").count == 2)
        #expect(try SQLServerShowplan.plan(fromXML: plan.source).statements.count == 2)
        #expect(throws: SQLServerPlanError.self) { try SQLServerDialect(server: nil).plan(from: [rows], analyze: false) }
    }

    @Test("Plan files open in UTF-8 or UTF-16 with or without a byte order mark, and save as UTF-8 that says so: catches a saved plan whose utf-16 declaration breaks the parser")
    func files() throws {
        let text = SQLServerShowplanFixtures.writtenStatements
        var utf16 = Data([0xFF, 0xFE])
        utf16.append(text.data(using: .utf16LittleEndian)!)
        #expect(try SQLServerShowplan.plan(fromFile: utf16).statements.count == 5)
        #expect(try SQLServerShowplan.plan(fromFile: text.data(using: .utf16LittleEndian)!).statements.count == 5)
        #expect(try SQLServerShowplan.plan(fromFile: Data(([0xEF, 0xBB, 0xBF] as [UInt8])) + Data(text.utf8)).statements.count == 5)
        let plan = try SQLServerShowplan.plan(fromXML: text)
        let saved = SQLServerShowplan.fileData(of: plan)
        #expect(String(decoding: saved.prefix(38), as: UTF8.self) == "<?xml version=\"1.0\" encoding=\"utf-8\"?>")
        #expect(try SQLServerShowplan.plan(fromFile: saved).statements.count == 5)
        #expect(SQLServerShowplan.isShowplan(text) && !SQLServerShowplan.isShowplan("<ShowPlanXML/>"))
    }

    // MARK: Asking for plans

    @Test("The estimated plan’s batch runs alone between SHOWPLAN_XML on and off, and the actual plan’s inside a transaction that’s rolled back: catches SHOWPLAN_XML in the same batch, which the server refuses")
    func explainScripts() {
        let dialect = SQLServerDialect(server: nil)
        #expect(dialect.explainScript(for: "SELECT 1", analyze: false) == ["SET SHOWPLAN_XML ON", "SELECT 1", "SET SHOWPLAN_XML OFF"])
        #expect(dialect.explainScript(for: "DELETE t", analyze: true)
            == ["BEGIN TRANSACTION", "SET STATISTICS XML ON", "DELETE t", "SET STATISTICS XML OFF", "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION"])
        // A console that includes the actual plan in a real run turns STATISTICS XML on and off around it.
        #expect(SQLServerShowplan.includeActualPlan.before == ["SET STATISTICS XML ON"] && SQLServerShowplan.includeActualPlan.after == ["SET STATISTICS XML OFF"])
    }

    @Test("Explaining runs the script in order on one connection and reads the plan, leaving the batch’s own results apart: catches the plan shown as a grid")
    func explain() async throws {
        let log = SQLServerQueryTestLog()
        let showplan = SQLServerQueryTestSupport.showplanEvents(SQLServerShowplanFixtures.writtenParallelActual)
        let connection = ScriptedRelationalConnection(database: "shop") { sql, _, _ in
            log.append(sql)
            return sql == "SELECT COUNT(*) FROM dbo.Big GROUP BY grp" ? Scripted.resultSet(["count"], [["49000"], ["51000"]]) + showplan : []
        }
        let explanation = try await SQLServerShowplan.explain("SELECT COUNT(*) FROM dbo.Big GROUP BY grp", analyze: true, on: connection)
        #expect(log.entries == ["BEGIN TRANSACTION", "SET STATISTICS XML ON", "SELECT COUNT(*) FROM dbo.Big GROUP BY grp", "SET STATISTICS XML OFF",
                                "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION"])
        #expect(explanation.plan.isActual && explanation.wasRolledBack && explanation.results.count == 1 && explanation.results[0].rows.count == 2)
    }

    @Test("An estimated plan of a batch that makes its own temp table says why it fails and still turns SHOWPLAN_XML off: catches a console left in SHOWPLAN mode")
    func explainFailure() async throws {
        let log = SQLServerQueryTestLog()
        let sql = "CREATE TABLE #orders (id int);\nSELECT * FROM #orders;"
        let connection = ScriptedRelationalConnection(database: "shop") { text, _, _ in
            log.append(text)
            return text == sql ? [.message(Scripted.error("Invalid object name '#orders'.", number: 208, line: 2))] : []
        }
        do {
            _ = try await SQLServerShowplan.explain(sql, analyze: false, on: connection)
            Issue.record("The estimated plan should have failed.")
        } catch let error as SQLServerPlanError {
            #expect(error.message.hasPrefix("An estimated plan doesn’t run the batch, so #orders, which the batch makes itself, doesn’t exist yet."))
        }
        #expect(log.entries == ["SET SHOWPLAN_XML ON", sql, "SET SHOWPLAN_XML OFF"])
        let permission = Scripted.error("SHOWPLAN permission denied in database 'shop'.", number: 262)
        #expect(SQLServerShowplan.problem(with: permission, sql: "SELECT 1") == "Plans need the SHOWPLAN permission in “shop”. Ask the database’s owner to grant it.")
        #expect(SQLServerShowplan.problem(with: Scripted.error("Invalid object name '#t'.", number: 208), sql: "SELECT * FROM #t") == nil)
    }

    /// A showplan document with one statement per (text, type), none with operators: what a server sends for statements
    /// it can’t plan.
    static func planWithoutOperators(_ statements: [(String, String)]) -> String {
        let items = statements.enumerated().map { index, statement in
            "<StmtSimple StatementCompId=\"\(index + 1)\" StatementId=\"\(index + 1)\" StatementText=\"\(statement.0)\" StatementType=\"\(statement.1)\" />"
        }
        return """
            <ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan" Version="1.564" Build="16.0.1000.6">
            <BatchSequence><Batch><Statements>\(items.joined())</Statements></Batch></BatchSequence></ShowPlanXML>
            """
    }

    @Test("An estimated plan whose statements on the batch’s own temp table come back without operators, or not at all, says why and suggests the actual plan: catches an empty plan shown as if it were the batch’s")
    func temporaryTablesWithoutPlans() async throws {
        let sql = "CREATE TABLE #parts (id int);\nINSERT INTO #parts VALUES (1);\nSELECT * FROM #parts;"
        for statements in [[("CREATE TABLE #parts (id int)", "CREATE TABLE"), ("INSERT INTO #parts VALUES (1)", "INSERT"), ("SELECT * FROM #parts", "SELECT")],
                           [("CREATE TABLE #parts (id int)", "CREATE TABLE")]] {
            let document = Self.planWithoutOperators(statements)
            let connection = ScriptedRelationalConnection(database: "shop") { text, _, _ in
                guard text == sql else { return [] }
                return Scripted.resultSet([SQLServerShowplan.resultColumnName], [[document]])
            }
            do {
                _ = try await SQLServerShowplan.explain(sql, analyze: false, on: connection)
                Issue.record("The estimated plan should have failed.")
            } catch let error as SQLServerPlanError {
                #expect(error.message == SQLServerShowplan.temporaryTableSentence("#parts"))
            }
        }
        // A temp table made and dropped, or one only selected into, needs no plan of its own.
        let made = try SQLServerShowplan.plan(fromXML: Self.planWithoutOperators([("SELECT 1 AS a INTO #t", "SELECT"), ("DROP TABLE #t", "DROP TABLE")]))
        #expect(SQLServerShowplan.unplannedTemporaryTable(in: made, sql: "SELECT 1 AS a INTO #t;\nDROP TABLE #t;") == nil)
        #expect(SQLServerShowplan.temporaryTables(in: "INSERT INTO #a SELECT * INTO #b FROM #c; MERGE INTO #d USING #e ON 1 = 1 WHEN MATCHED THEN DELETE;").map(\.makes)
                == [false, true, false, false, false])
    }
}

/// Plans of two runs compared by their shape.
@Suite("SQL Server plan comparison", .timeLimit(.minutes(1)))
struct SQLServerPlanComparisonTests {
    @Test("A plan matches itself as one region from the top, and a seek matches a scan of the same table: catches identical plans shown as all different")
    func samePlan() throws {
        let plan = try SQLServerShowplan.plan(fromXML: SQLServerShowplanFixtures.writtenJoin)
        let comparison = SQLServerPlanComparison.compare(plan.statements[0], plan.statements[0])
        #expect(comparison.matches.count == 1 && comparison.matches[0].left == [0, 1, 2] && comparison.matches[0].right == [0, 1, 2])
        #expect(comparison.leftGroups == [0: 0, 1: 0, 2: 0] && comparison.rightGroups == comparison.leftGroups)
        // The same join reading Orders by a seek instead of a scan still matches.
        let seeking = try SQLServerShowplan.plan(fromXML: SQLServerShowplanFixtures.writtenJoin
            .replacingOccurrences(of: "PhysicalOp=\"Clustered Index Scan\" LogicalOp=\"Clustered Index Scan\"",
                                  with: "PhysicalOp=\"Index Seek\" LogicalOp=\"Index Seek\""))
        #expect(SQLServerPlanComparison.compare(plan, seeking).first?.matches.first?.left == [0, 1, 2])
    }

    @Test("A changed join leaves only its inputs matched, each in a group of its own: catches a hash join matched with a nested loops join")
    func changedJoin() throws {
        let plan = try SQLServerShowplan.plan(fromXML: SQLServerShowplanFixtures.writtenJoin)
        let merged = try SQLServerShowplan.plan(fromXML: SQLServerShowplanFixtures.writtenJoin.replacingOccurrences(of: "LogicalOp=\"Inner Join\"",
                                                                                                                       with: "LogicalOp=\"Left Outer Join\""))
        let comparison = SQLServerPlanComparison.compare(plan.statements[0], merged.statements[0])
        #expect(comparison.matches.map(\.left) == [[1], [2]] && comparison.matches.map(\.right) == [[1], [2]] && comparison.leftGroups[0] == nil)
        // Another table never matches, and the database is ignored unless asked.
        let elsewhere = try SQLServerShowplan.plan(fromXML: SQLServerShowplanFixtures.writtenJoin.replacingOccurrences(of: "Database=\"[shop]\"", with: "Database=\"[copy]\""))
        #expect(SQLServerPlanComparison.compare(plan.statements[0], elsewhere.statements[0]).matches.count == 1)
        #expect(SQLServerPlanComparison.compare(plan.statements[0], elsewhere.statements[0], ignoringDatabase: false).matches.isEmpty)
    }

    @Test("Operators that only pass rows along are looked through: catches a Compute Scalar on top keeping two plans from matching")
    func lookedThrough() throws {
        let plan = try SQLServerShowplan.plan(fromXML: SQLServerShowplanFixtures.writtenParallelActual)
        let statement = plan.statements[0]
        // Gather Streams with one input is looked through, so the hash aggregate is the top that matches.
        let comparison = SQLServerPlanComparison.compare(statement, statement)
        #expect(comparison.matches.count == 1 && comparison.matches[0].left == [1, 2])
    }

    @Test("Properties that differ between two operators are named, and one only one of them has counts: catches a changed estimate not marked")
    func differences() throws {
        let plan = try SQLServerShowplan.plan(fromXML: SQLServerShowplanFixtures.writtenJoin)
        let changed = try SQLServerShowplan.plan(fromXML: SQLServerShowplanFixtures.writtenJoin.replacingOccurrences(of: "EstimatedRowsRead=\"1000\"",
                                                                                                                        with: "EstimatedRowsRead=\"2000\""))
        let left = try #require(plan.root?.children[0])
        let right = try #require(changed.root?.children[0])
        #expect(SQLServerPlanComparison.differences(between: left, and: right) == ["Estimated Rows Read"])
        #expect(SQLServerPlanComparison.differences(between: left, and: left).isEmpty)
    }
}

/// Live Query Statistics read from a scripted server.
@Suite("SQL Server live query statistics", .timeLimit(.minutes(1)))
struct SQLServerLiveQueryStatisticsTests {
    @Test("The source follows the server: the in-flight plan from 2019 and Azure on, profiles with standard profiling on 2017: catches a 2017 query watched without profiling")
    func sources() {
        let old = SQLServerServerInfo(majorVersion: 14)
        #expect(SQLServerLiveQueryStatistics.source(for: old) == .queryProfiles)
        #expect(SQLServerLiveQueryStatistics.statementsBeforeRun(server: old) == ["SET STATISTICS XML ON"])
        #expect(SQLServerLiveQueryStatistics.statementsAfterRun(server: old) == ["SET STATISTICS XML OFF"] && SQLServerLiveQueryStatistics.note(server: old) != nil)
        for server in [SQLServerServerInfo(majorVersion: 15), SQLServerServerInfo(majorVersion: 12, engineEdition: .sqlDatabase),
                       SQLServerServerInfo(majorVersion: 12, engineEdition: .managedInstance)] {
            #expect(SQLServerLiveQueryStatistics.source(for: server) == .queryStatisticsXML)
            #expect(SQLServerLiveQueryStatistics.statementsBeforeRun(server: server).isEmpty && SQLServerLiveQueryStatistics.note(server: server) == nil)
        }
    }

    @Test("A reading of the in-flight plan gives each operator its rows against the estimate and the statement its progress: catches progress over 100%")
    func inFlight() async throws {
        let session = ScriptedRelationalSession { sql, _, _ in
            guard sql.contains("dm_exec_query_statistics_xml(r.session_id)"), sql.contains("r.session_id = 57") else { return [] }
            return Scripted.resultSet(["total_elapsed_time", "query_plan"], [["1500", SQLServerShowplanFixtures.writtenParallelActual]])
        }
        let live = SQLServerLiveQueryStatistics(session: session, database: "shop", processID: 57, server: SQLServerServerInfo(majorVersion: 16))
        let snapshot = try await live.snapshot()
        #expect(snapshot.state == .running && snapshot.source == .queryStatisticsXML && snapshot.statementIndex == 0 && snapshot.elapsed == .milliseconds(1500))
        let scan = try #require(snapshot.progress[2])
        #expect(scan.actualRows == 100_000 && scan.estimatedRows == 100_000 && scan.fraction == 1 && scan.state == .running && scan.logicalReads == 820)
        #expect(snapshot.progress.count == 3)
        let progress = try #require(snapshot.overallProgress)
        #expect(progress > 0 && progress <= 1)
    }

    @Test("A session that runs nothing reads as finished, and one whose plan isn’t there yet as waiting: catches a finished query watched forever")
    func states() async throws {
        let idle = SQLServerLiveQueryStatistics(session: ScriptedRelationalSession { _, _, _ in Scripted.resultSet(["total_elapsed_time", "query_plan"], []) },
                                                database: "shop", processID: 57, server: nil)
        #expect(try await idle.snapshot().state == .finished)
        let compiling = SQLServerLiveQueryStatistics(session: ScriptedRelationalSession { _, _, _ in
            Scripted.resultSet(["total_elapsed_time", "query_plan"], [["3", nil]])
        }, database: "shop", processID: 57, server: nil)
        #expect(try await compiling.snapshot().state == .waiting)
    }

    @Test("Profiles are added up over threads and laid over the cached plan, which is read once: catches a parallel operator’s rows counted per thread")
    func profiles() async throws {
        let log = SQLServerQueryTestLog()
        let handle = "0x06000500A1B2C3D4"
        let session = ScriptedRelationalSession { sql, _, _ in
            log.append(sql)
            if sql.contains("sys.dm_exec_query_profiles") {
                let columns = ["node_id", "thread_id", "row_count", "estimate_row_count", "elapsed_time_ms", "cpu_time_ms", "logical_read_count", "open_time",
                               "first_row_time", "close_time", "plan_handle", "statement_start_offset", "statement_end_offset", "total_elapsed_time"]
                return Scripted.resultSet(columns, [
                    ["2", "1", "20000", "50000", "40", "30", "100", "5", "6", "0", handle, "0", "-1", "800"],
                    ["2", "2", "30000", "50000", "45", "35", "110", "5", "6", "0", handle, "0", "-1", "800"],
                    ["1", "1", "0", "1", "50", "1", "0", "5", "0", "0", handle, "0", "-1", "800"],
                    ["0", "0", "0", "2", "50", "0", "0", "0", "0", "0", handle, "0", "-1", "800"],
                ])
            }
            if sql == SQLServerLiveQueryStatistics.cachedPlanSQL(handle: handle, start: 0, end: -1) {
                return Scripted.resultSet(["query_plan"], [[SQLServerShowplanFixtures.writtenParallelActual]])
            }
            return [.message(Scripted.error("Not scripted"))]
        }
        let live = SQLServerLiveQueryStatistics(session: session, database: "shop", processID: 61, server: SQLServerServerInfo(majorVersion: 14))
        #expect(live.source == .queryProfiles)
        let first = try await live.snapshot()
        _ = try await live.snapshot()
        #expect(log.entries.filter { $0.contains("dm_exec_text_query_plan") }.count == 1)
        // The statement’s offsets are the request’s: the profiles view has none.
        #expect(live.profilesSQL.contains("r.statement_start_offset, r.statement_end_offset") && !live.profilesSQL.contains("p.statement_"))
        let scan = try #require(first.progress[2])
        #expect(scan.actualRows == 50_000 && scan.elapsedMs == 45 && scan.cpuMs == 65 && scan.logicalReads == 210 && scan.state == .running)
        #expect(scan.fraction == 0.5 && first.progress[0]?.state == .notStarted && first.plan?.isActual == true && first.elapsed == .milliseconds(800))
        // Laid over the plan as plans read: rows per execution (each thread ran it once), and the hash’s own 5 ms of its 50.
        let scanNode = try #require(first.plan?.statements[0].root?.children.first?.children.first)
        #expect(scanNode.actualRows == 25_000 && scanNode.actualExecutions == 2 && scanNode.properties.first?.name == "Buffers")
        #expect(first.plan?.statements[0].root?.children.first?.actualTimeMs == 5)
    }

    @Test("Readings stream until the query ends, the last with every operator finished, and readings before it starts are skipped: catches a stream that ends before the query starts")
    func stream() async throws {
        let replies = SQLServerQueryTestReplies([[], [["10", SQLServerShowplanFixtures.writtenParallelActual]], [["20", SQLServerShowplanFixtures.writtenParallelActual]], []])
        let session = ScriptedRelationalSession { _, _, _ in Scripted.resultSet(["total_elapsed_time", "query_plan"], replies.next()) }
        let live = SQLServerLiveQueryStatistics(session: session, database: "shop", processID: 57, server: nil)
        var states: [SQLServerLivePlanSnapshot.State] = []
        var last: SQLServerLivePlanSnapshot?
        for try await snapshot in live.snapshots(every: .milliseconds(1)) {
            states.append(snapshot.state)
            last = snapshot
        }
        #expect(states == [.running, .running, .finished])
        #expect(last?.progress.values.allSatisfy { $0.state == .finished } == true && last?.plan != nil)
    }

    @Test("A login that may not read the views gets a sentence saying which permission it needs: catches a raw permission error")
    func permission() async {
        let session = ScriptedRelationalSession { _, _, _ in
            [.message(Scripted.error("VIEW SERVER STATE permission was denied on object 'server', database 'master'.", number: 300, state: 1, level: 14))]
        }
        let live = SQLServerLiveQueryStatistics(session: session, database: "shop", processID: 57, server: nil)
        await #expect(throws: SQLServerPlanError.self) { try await live.snapshot() }
    }
}

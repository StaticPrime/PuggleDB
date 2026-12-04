#if DEBUG
import Foundation
import os
import PuggleDBKit

/// The Plans area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): SHOWPLAN XML and STATISTICS
/// XML results for four batches (`SampleSQLServerPlans`), the in-flight plans Live Query Statistics reads, two Query
/// Store plans of one query and a cached plan.
///
/// The sample parses no T-SQL, so its connections remember, by session, whether SET SHOWPLAN_XML or SET STATISTICS XML
/// is on (the responder answers those SETs), and answer the batches accordingly: the estimated plan alone, or the rows
/// with each statement's actual plan after them, or the rows alone. Other areas mustn't add canned runs for those SETs.
nonisolated extension SampleSQLServerData {
    static var plans: SampleSQLServerCanned {
        var canned = SampleSQLServerCanned()
        canned.runs = ["IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION": [.transactionStatus(.idle)]]
        // An actual plan in a console's open transaction: the check of the transaction, then the savepoint around the batch.
        canned.runs[SQLServerShowplan.transactionCheck] = SampleSQLServerData.result(
            [RelationalColumn(name: "xact_state", type: RelationalColumnType(name: "smallint", category: .integer)),
             RelationalColumn(name: "xact_abort", type: RelationalColumnType(name: "int", category: .integer))], [["1", "0"]])
        let savepoint = SQLServerDialect(server: nil).explainScript(for: "", analyze: true, inTransaction: true)
        for step in [savepoint.first, savepoint.last].compactMap({ $0 }) { canned.runs[step] = [] }
        canned.respond = SampleSQLServerPlans.respond
        return canned
    }
}

/// The sample's plans, and how its sessions answer for them.
nonisolated enum SampleSQLServerPlans {
    // MARK: The batches

    /// A join with a sort, whose plan misses an index: Sort ← Hash Match (Inner Join) ← two clustered index scans.
    static let joinSQL = "SELECT c.Name, o.OrderID, o.OrderedAt, o.Total FROM dbo.Orders AS o JOIN dbo.Customers AS c ON c.CustomerID = o.CustomerID WHERE o.Total > 100 ORDER BY o.OrderedAt DESC"
    /// A parallel aggregate over 250,000 order lines, whose actual plan spills: the one Live Query Statistics watches.
    static let parallelSQL = "SELECT p.Name, SUM(l.Quantity * l.Price) AS Revenue FROM dbo.OrderLines AS l JOIN dbo.Products AS p ON p.ProductID = l.ProductID GROUP BY p.Name ORDER BY Revenue DESC"
    /// A batch of three statements: a DECLARE (no plan), a count and a top five, for the statements' cost shares.
    static let batchSQL = "DECLARE @since datetime2 = '2026-01-01'; SELECT COUNT(*) FROM dbo.Orders WHERE OrderedAt >= @since; SELECT TOP (5) Name, Price FROM dbo.Products ORDER BY Price DESC"
    /// A batch that makes a temporary table and uses it, which an estimated plan can't plan.
    static let tempTableSQL = "CREATE TABLE #recent (OrderID int PRIMARY KEY); INSERT INTO #recent (OrderID) SELECT OrderID FROM dbo.Orders WHERE OrderedAt >= '2026-03-01'; SELECT r.OrderID, o.Total FROM #recent AS r JOIN dbo.Orders AS o ON o.OrderID = r.OrderID"

    /// The Query Store query whose two plans the checks compare (its first is the join's plan, its second seeks), and
    /// a plan handle the plan cache has.
    static let storedQueryID = 917
    static let storedPlanIDs = (first: 9171, second: 9172)
    static let cachedPlanHandle = "0x06000500F1D3A9325091A3B8B201000001000000000000000000000000000000000000000000000000000000"
    /// A session whose query is always halfway, for screenshots of Live Query Statistics.
    static let screenshotSessionID = 9999

    // MARK: Answering

    /// What SET SHOWPLAN_XML or SET STATISTICS XML a session has on.
    private enum Mode {
        case estimated
        case actual
    }

    private static let modes = OSAllocatedUnfairLock(initialState: [Int: Mode]())
    /// How many times live statistics have read each session.
    private static let readings = OSAllocatedUnfairLock(initialState: [Int: Int]())

    static func respond(_ request: SampleSQLServerRequest) -> [RelationalEvent]? {
        let key = request.key
        switch key {
        case "set showplan_xml on":
            modes.withLock { $0[request.processID] = .estimated }
            return []
        case "set statistics xml on":
            modes.withLock { $0[request.processID] = .actual }
            return []
        case "set showplan_xml off", "set statistics xml off":
            modes.withLock { $0[request.processID] = nil }
            return []
        default:
            break
        }
        let mode = modes.withLock { $0[request.processID] }
        switch key {
        case SampleSQLServerData.key(joinSQL):
            return answer(mode, rows: joinRows, estimated: [joinPlan(actual: false)], actual: [joinPlan(actual: true)])
        case SampleSQLServerData.key(parallelSQL):
            return answer(mode, rows: revenueRows, estimated: [parallelPlan(stage: nil)], actual: [parallelPlan(stage: 4)])
        case SampleSQLServerData.key(batchSQL):
            switch mode {
            case .estimated?: return showplan(batchPlan(actual: false))
            case .actual?: return countRows + showplan(batchPlan(actual: true, statement: 2)) + topRows + showplan(batchPlan(actual: true, statement: 3))
            case nil: return countRows + topRows
            }
        case SampleSQLServerData.key(tempTableSQL):
            switch mode {
            case .estimated?:
                return [.message(RelationalMessage(severity: .error, code: "208", number: 208, state: 1, level: 16, message: "Invalid object name '#recent'.",
                                                   line: 1, server: request.server.serverName))]
            case .actual?:
                return [.rowsAffected(120, summary: "(120 rows affected)")] + showplan(tempInsertPlan) + recentRows + showplan(tempSelectPlan)
            case nil:
                return [.rowsAffected(120, summary: "(120 rows affected)")] + recentRows
            }
        default:
            break
        }
        if key.contains("outer apply sys.dm_exec_query_statistics_xml(r.session_id)"), let session = sessionID(in: key) {
            return liveReading(of: session)
        }
        if key.hasPrefix("select query_plan from sys.query_store_plan where plan_id = ") {
            switch key.split(separator: " ").last.flatMap({ Int($0) }) {
            case storedPlanIDs.first?: return value(joinPlan(actual: false))
            case storedPlanIDs.second?: return value(seekPlan)
            default: return SampleSQLServerData.result([RelationalColumn(name: "query_plan", type: text)], [])
            }
        }
        if key.contains("from sys.query_store_plan as p where p.query_id = \(storedQueryID) ") {
            return storedPlansResult
        }
        if key.contains("from sys.query_store_query as q"), key.contains("like n'%orderedat desc%'") {
            return storedQueriesResult
        }
        if key.contains("sys.dm_exec_text_query_plan(\(cachedPlanHandle.lowercased())") {
            return value(joinPlan(actual: false))
        }
        return nil
    }

    private static func answer(_ mode: Mode?, rows: [RelationalEvent], estimated: [String], actual: [String]) -> [RelationalEvent] {
        switch mode {
        case .estimated?: estimated.flatMap(showplan)
        case .actual?: rows + actual.flatMap(showplan)
        case nil: rows
        }
    }

    /// The session ID a live statistics query asks about.
    private static func sessionID(in key: String) -> Int? {
        guard let range = key.range(of: "r.session_id = ") else { return nil }
        return Int(key[range.upperBound...].prefix { $0.isNumber })
    }

    /// What live statistics read of a session: the screenshots' session is always halfway; any other first waits for
    /// its plan, then runs through three readings, then has finished (no request).
    private static func liveReading(of session: Int) -> [RelationalEvent] {
        let columns = [RelationalColumn(name: "total_elapsed_time", type: RelationalColumnType(name: "int", category: .integer)),
                       RelationalColumn(name: "query_plan", type: text)]
        if session == screenshotSessionID {
            return SampleSQLServerData.result(columns, [["12400", parallelPlan(stage: 2)]])
        }
        let count = readings.withLock { readings in
            defer { readings[session, default: 0] += 1 }
            return readings[session, default: 0]
        }
        switch count {
        case 0: return SampleSQLServerData.result(columns, [["120", nil]])
        case 1, 2, 3: return SampleSQLServerData.result(columns, [[String(count * 900), parallelPlan(stage: count)]])
        default: return SampleSQLServerData.result(columns, [])
        }
    }

    // MARK: Results

    private static let text = RelationalColumnType(name: "nvarchar(max)", category: .text)

    private static func value(_ xml: String) -> [RelationalEvent] {
        SampleSQLServerData.result([RelationalColumn(name: "query_plan", type: text)], [[xml]])
    }

    /// A plan as STATISTICS XML and SHOWPLAN_XML send it: a result set of one column holding the document.
    static func showplan(_ xml: String) -> [RelationalEvent] {
        SampleSQLServerData.result([RelationalColumn(name: SQLServerShowplan.resultColumnName, type: text)], [[xml]])
    }

    private static var joinRows: [RelationalEvent] {
        SampleSQLServerData.result([RelationalColumn(name: "Name", type: RelationalColumnType(name: "nvarchar(100)", category: .text)),
                                    RelationalColumn(name: "OrderID", type: RelationalColumnType(name: "int", category: .integer)),
                                    RelationalColumn(name: "OrderedAt", type: RelationalColumnType(name: "datetime2(7)", category: .timestamp)),
                                    RelationalColumn(name: "Total", type: RelationalColumnType(name: "decimal(10,2)", category: .decimal))],
                                   [["Pip Barker", "2398", "2026-11-28 18:02:11.0000000", "212.40"], ["Maple Snout", "2391", "2026-11-27 09:40:52.0000000", "130.00"],
                                    ["Biscuit Paws", "2377", "2026-11-25 14:12:09.0000000", "118.75"]])
    }

    private static var revenueRows: [RelationalEvent] {
        SampleSQLServerData.result([RelationalColumn(name: "Name", type: RelationalColumnType(name: "nvarchar(100)", category: .text)),
                                    RelationalColumn(name: "Revenue", type: RelationalColumnType(name: "money", category: .money))],
                                   [["Squeaky Bone", "48210.5000"], ["Cozy Pug Bed", "39977.0000"], ["Tug Rope", "21004.2500"]])
    }

    private static var countRows: [RelationalEvent] {
        SampleSQLServerData.result([RelationalColumn(name: "", type: RelationalColumnType(name: "int", category: .integer))], [["1680"]])
    }

    private static var topRows: [RelationalEvent] {
        SampleSQLServerData.result([RelationalColumn(name: "Name", type: RelationalColumnType(name: "nvarchar(100)", category: .text)),
                                    RelationalColumn(name: "Price", type: RelationalColumnType(name: "money", category: .money))],
                                   [["Cozy Pug Bed", "89.0000"], ["Pug Raincoat", "45.5000"], ["Travel Crate", "39.9900"], ["Squeaky Bone", "12.5000"],
                                    ["Tug Rope", "9.2500"]])
    }

    private static var recentRows: [RelationalEvent] {
        SampleSQLServerData.result([RelationalColumn(name: "OrderID", type: RelationalColumnType(name: "int", category: .integer)),
                                    RelationalColumn(name: "Total", type: RelationalColumnType(name: "decimal(10,2)", category: .decimal))],
                                   [["2280", "42.00"], ["2281", "17.50"], ["2282", "130.00"]])
    }

    private static var storedQueriesResult: [RelationalEvent] {
        let columns = ["query_id", "object_name", "query_sql_text", "plan_count", "last_run_ms"].map {
            RelationalColumn(name: $0, type: RelationalColumnType(name: "nvarchar(max)", category: .text))
        }
        return SampleSQLServerData.result(columns, [[String(storedQueryID), nil, joinSQL, "2", "1764400000000"]])
    }

    private static var storedPlansResult: [RelationalEvent] {
        let names = ["plan_id", "query_id", "is_forced_plan", "plan_forcing_type_desc", "force_failure_count", "last_force_failure_reason_desc",
                     "is_parallel_plan", "compatibility_level", "last_run_ms"]
        let columns = names.map { RelationalColumn(name: $0, type: RelationalColumnType(name: "nvarchar(max)", category: .text)) }
        return SampleSQLServerData.result(columns, [
            [String(storedPlanIDs.first), String(storedQueryID), "0", "NONE", "0", "NONE", "0", "160", "1764300000000"],
            [String(storedPlanIDs.second), String(storedQueryID), "1", "MANUAL", "0", "NONE", "0", "160", "1764400000000"],
        ])
    }

    // MARK: Showplan XML

    /// A showplan document of statements.
    private static func document(_ statements: String) -> String {
        #"<ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan" Version="1.571" Build="16.0.4135.4"><BatchSequence><Batch><Statements>"#
            + statements + "</Statements></Batch></BatchSequence></ShowPlanXML>"
    }

    /// A column of a table in pugshop's dbo schema.
    private static func column(_ table: String, _ alias: String, _ name: String) -> String {
        #"<ColumnReference Database="[pugshop]" Schema="[dbo]" Table="[\#(table)]" Alias="[\#(alias)]" Column="\#(name)"/>"#
    }

    private static func columns(_ table: String, _ alias: String, _ names: [String]) -> String {
        names.map { column(table, alias, $0) }.joined()
    }

    /// A table or index an operator reads.
    private static func object(_ table: String, _ index: String, _ alias: String, kind: String) -> String {
        #"<Object Database="[pugshop]" Schema="[dbo]" Table="[\#(table)]" Index="[\#(index)]" Alias="[\#(alias)]" IndexKind="\#(kind)" Storage="RowStore"/>"#
    }

    /// An operator's run-time counters: one thread, or one for each of several (thread 0 is the coordinator in a
    /// parallel plan).
    private static func runTime(_ threads: [(thread: Int, rows: Int, read: Int?, executions: Int, elapsed: Int, cpu: Int, reads: Int?)]) -> String {
        "<RunTimeInformation>" + threads.map { counters in
            var attributes = #"Thread="\#(counters.thread)" ActualRows="\#(counters.rows)" ActualEndOfScans="\#(counters.executions)" ActualExecutions="\#(counters.executions)""#
            if let read = counters.read { attributes += #" ActualRowsRead="\#(read)""# }
            attributes += #" ActualElapsedms="\#(counters.elapsed)" ActualCPUms="\#(counters.cpu)""#
            if let reads = counters.reads { attributes += #" ActualScans="1" ActualLogicalReads="\#(reads)" ActualPhysicalReads="0" ActualReadAheads="0""# }
            return "<RunTimeCountersPerThread " + attributes + #" ActualExecutionMode="Row"/>"#
        }.joined() + "</RunTimeInformation>"
    }

    private static func statement(id: Int, text: String, type: String, cost: String, rows: String, extra: String = "") -> String {
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return #"<StmtSimple StatementCompId="\#(id)" StatementEstRows="\#(rows)" StatementId="\#(id)" StatementOptmLevel="FULL" CardinalityEstimationModelVersion="160" StatementSubTreeCost="\#(cost)" StatementText="\#(escaped)" StatementType="\#(type)" QueryHash="0x5C1E9A2B7D3F4E\#(60 + id)" QueryPlanHash="0x2B7C9D1E3F4A5B\#(60 + id)" RetrievedFromCache="true"\#(extra)>"#
            + #"<StatementSetOptions ANSI_NULLS="true" ANSI_PADDING="true" ANSI_WARNINGS="true" ARITHABORT="true" CONCAT_NULL_YIELDS_NULL="true" NUMERIC_ROUNDABORT="false" QUOTED_IDENTIFIER="true"/>"#
    }

    /// The join's plan: estimated, or actual with its counters.
    static func joinPlan(actual: Bool) -> String {
        let out = column("Customers", "c", "Name") + columns("Orders", "o", ["OrderID", "OrderedAt", "Total"])
        let times = actual ? #"<QueryTimeStats CpuTime="4" ElapsedTime="6"/>"# + #"<WaitStats><Wait WaitType="SOS_SCHEDULER_YIELD" WaitTimeMs="1" WaitCount="2"/><Wait WaitType="PAGEIOLATCH_SH" WaitTimeMs="2" WaitCount="3"/></WaitStats>"# : ""
        let grant = actual ? #"<MemoryGrantInfo SerialRequiredMemory="512" SerialDesiredMemory="1024" RequiredMemory="512" DesiredMemory="1024" RequestedMemory="1024" GrantWaitTime="0" GrantedMemory="1024" MaxUsedMemory="640" MaxQueryMemory="207360"/>"#
            : #"<MemoryGrantInfo SerialRequiredMemory="512" SerialDesiredMemory="1024"/>"#
        return document(statement(id: 1, text: joinSQL, type: "SELECT", cost: "0.1214", rows: "420")
            + #"<QueryPlan DegreeOfParallelism="1" MemoryGrant="1024" CachedPlanSize="40" CompileTime="4" CompileCPU="4" CompileMemory="392">"#
            + #"<MissingIndexes><MissingIndexGroup Impact="61.8"><MissingIndex Database="[pugshop]" Schema="[dbo]" Table="[Orders]">"#
            + #"<ColumnGroup Usage="INEQUALITY"><Column Name="[Total]" ColumnId="5"/></ColumnGroup>"#
            + #"<ColumnGroup Usage="INCLUDE"><Column Name="[CustomerID]" ColumnId="2"/><Column Name="[OrderedAt]" ColumnId="3"/></ColumnGroup>"#
            + "</MissingIndex></MissingIndexGroup></MissingIndexes>"
            + grant
            + #"<OptimizerHardwareDependentProperties EstimatedAvailableMemoryGrant="207360" EstimatedPagesCached="51840" EstimatedAvailableDegreeOfParallelism="4" MaxCompileMemory="3240"/>"#
            + #"<OptimizerStatsUsage><StatisticsInfo Database="[pugshop]" Schema="[dbo]" Table="[Orders]" Statistics="[PK_Orders]" ModificationCount="12" SamplingPercent="100" LastUpdate="2026-11-28T09:14:02.43"/>"#
            + #"<StatisticsInfo Database="[pugshop]" Schema="[dbo]" Table="[Customers]" Statistics="[PK_Customers]" ModificationCount="0" SamplingPercent="100" LastUpdate="2026-11-28T09:14:02.41"/></OptimizerStatsUsage>"#
            + times
            + #"<RelOp NodeId="0" PhysicalOp="Sort" LogicalOp="Sort" EstimateRows="420" EstimateIO="0.0112613" EstimateCPU="0.0056387" AvgRowSize="139" EstimatedTotalSubtreeCost="0.1214" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + out + "</OutputList>" + #"<MemoryFractions Input="1" Output="1"/>"#
            + (actual ? runTime([(0, 380, nil, 1, 4, 3, nil)]) : "")
            + #"<Sort Distinct="0"><OrderBy><OrderByColumn Ascending="0">"# + column("Orders", "o", "OrderedAt") + "</OrderByColumn></OrderBy>"
            + #"<RelOp NodeId="1" PhysicalOp="Hash Match" LogicalOp="Inner Join" EstimateRows="420" EstimateIO="0" EstimateCPU="0.0755" AvgRowSize="139" EstimatedTotalSubtreeCost="0.1045" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + out + "</OutputList>" + #"<MemoryFractions Input="1" Output="1"/>"#
            + (actual ? runTime([(0, 380, nil, 1, 3, 2, nil)]) : "")
            + #"<Hash BitmapCreator="0"><DefinedValues/><HashKeysBuild>"# + column("Customers", "c", "CustomerID") + "</HashKeysBuild><HashKeysProbe>"
            + column("Orders", "o", "CustomerID") + "</HashKeysProbe>"
            + #"<ProbeResidual><ScalarOperator ScalarString="[pugshop].[dbo].[Customers].[CustomerID] as [c].[CustomerID]=[pugshop].[dbo].[Orders].[CustomerID] as [o].[CustomerID]"/></ProbeResidual>"#
            + #"<RelOp NodeId="2" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="500" EstimatedRowsRead="500" EstimateIO="0.0060" EstimateCPU="0.0009" AvgRowSize="115" EstimatedTotalSubtreeCost="0.0069" TableCardinality="500" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + columns("Customers", "c", ["CustomerID", "Name"]) + "</OutputList>"
            + (actual ? runTime([(0, 500, 500, 1, 1, 1, 6)]) : "")
            + #"<IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore"><DefinedValues><DefinedValue>"# + column("Customers", "c", "CustomerID")
            + "</DefinedValue><DefinedValue>" + column("Customers", "c", "Name") + "</DefinedValue></DefinedValues>"
            + object("Customers", "PK_Customers", "c", kind: "Clustered") + "</IndexScan></RelOp>"
            + #"<RelOp NodeId="3" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="420" EstimatedRowsRead="2400" EstimateIO="0.0193" EstimateCPU="0.0028" AvgRowSize="31" EstimatedTotalSubtreeCost="0.0221" TableCardinality="2400" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + columns("Orders", "o", ["OrderID", "CustomerID", "OrderedAt", "Total"]) + "</OutputList>"
            + (actual ? runTime([(0, 380, 2400, 1, 1, 1, 31)]) : "")
            + #"<IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore"><DefinedValues><DefinedValue>"# + column("Orders", "o", "OrderID")
            + "</DefinedValue></DefinedValues>" + object("Orders", "PK_Orders", "o", kind: "Clustered")
            + #"<Predicate><ScalarOperator ScalarString="[pugshop].[dbo].[Orders].[Total] as [o].[Total]&gt;(100.00)"/></Predicate>"#
            + "</IndexScan></RelOp></Hash></RelOp></Sort></RelOp></QueryPlan></StmtSimple>")
    }

    /// The join's second plan, once the missing index exists: Sort ← Nested Loops ← an index seek on Total and a seek
    /// of each order's customer.
    static var seekPlan: String {
        let out = column("Customers", "c", "Name") + columns("Orders", "o", ["OrderID", "OrderedAt", "Total"])
        return document(statement(id: 1, text: joinSQL, type: "SELECT", cost: "0.0712", rows: "420")
            + #"<QueryPlan DegreeOfParallelism="1" MemoryGrant="1024" CachedPlanSize="40" CompileTime="3" CompileCPU="3" CompileMemory="360">"#
            + #"<MemoryGrantInfo SerialRequiredMemory="512" SerialDesiredMemory="1024"/>"#
            + #"<RelOp NodeId="0" PhysicalOp="Sort" LogicalOp="Sort" EstimateRows="420" EstimateIO="0.0112613" EstimateCPU="0.0056387" AvgRowSize="139" EstimatedTotalSubtreeCost="0.0712" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + out + "</OutputList>"
            + #"<Sort Distinct="0"><OrderBy><OrderByColumn Ascending="0">"# + column("Orders", "o", "OrderedAt") + "</OrderByColumn></OrderBy>"
            + #"<RelOp NodeId="1" PhysicalOp="Nested Loops" LogicalOp="Inner Join" EstimateRows="420" EstimateIO="0" EstimateCPU="0.0017556" AvgRowSize="139" EstimatedTotalSubtreeCost="0.0543" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + out + "</OutputList>"
            + #"<NestedLoops Optimized="0"><OuterReferences>"# + column("Orders", "o", "CustomerID") + "</OuterReferences>"
            + #"<RelOp NodeId="2" PhysicalOp="Index Seek" LogicalOp="Index Seek" EstimateRows="420" EstimatedRowsRead="420" EstimateIO="0.0038" EstimateCPU="0.0006" AvgRowSize="31" EstimatedTotalSubtreeCost="0.0044" TableCardinality="2400" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + columns("Orders", "o", ["OrderID", "CustomerID", "OrderedAt", "Total"]) + "</OutputList>"
            + #"<IndexScan Ordered="1" ScanDirection="FORWARD" ForcedIndex="0" ForceSeek="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">"#
            + object("Orders", "IX_Orders_Total", "o", kind: "NonClustered")
            + #"<SeekPredicates><SeekPredicateNew><SeekKeys><StartRange ScanType="GT"><RangeColumns>"# + column("Orders", "o", "Total")
            + #"</RangeColumns><RangeExpressions><ScalarOperator ScalarString="(100.00)"/></RangeExpressions></StartRange></SeekKeys></SeekPredicateNew></SeekPredicates>"#
            + "</IndexScan></RelOp>"
            + #"<RelOp NodeId="3" PhysicalOp="Clustered Index Seek" LogicalOp="Clustered Index Seek" EstimateRows="1" EstimateIO="0.003125" EstimateCPU="0.0001581" AvgRowSize="115" EstimatedTotalSubtreeCost="0.0482" TableCardinality="500" Parallel="0" EstimateRebinds="419" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + column("Customers", "c", "Name") + "</OutputList>"
            + #"<IndexScan Ordered="1" ScanDirection="FORWARD" ForcedIndex="0" ForceSeek="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">"#
            + object("Customers", "PK_Customers", "c", kind: "Clustered")
            + #"<SeekPredicates><SeekPredicateNew><SeekKeys><Prefix ScanType="EQ"><RangeColumns>"# + column("Customers", "c", "CustomerID")
            + #"</RangeColumns><RangeExpressions><ScalarOperator ScalarString="[pugshop].[dbo].[Orders].[CustomerID] as [o].[CustomerID]"/></RangeExpressions></Prefix></SeekKeys></SeekPredicateNew></SeekPredicates>"#
            + "</IndexScan></RelOp></NestedLoops></RelOp></Sort></RelOp></QueryPlan></StmtSimple>")
    }

    /// The parallel aggregate's plan: estimated (`stage` nil), in flight (stages 1 to 3, as live statistics read it
    /// while it runs), or actual (stage 4), with its counters so far.
    static func parallelPlan(stage: Int?) -> String {
        let actual = stage == 4
        // Rows each operator has returned so far, by stage: order lines scanned, joined, repartitioned, groups, sorted.
        let scanned = [0, 60_000, 160_000, 250_000, 250_000][stage ?? 0]
        let joined = [0, 59_000, 158_000, 249_500, 250_000][stage ?? 0]
        let grouped = [0, 0, 0, 398, 398][stage ?? 0]
        let sorted = [0, 0, 0, 0, 398][stage ?? 0]
        func split(_ rows: Int, read: Bool = false, elapsed: Int, cpu: Int, reads: Int? = nil) -> String {
            guard stage != nil else { return "" }
            let each = rows / 4
            return runTime((1...4).map { thread in
                (thread, each + (thread == 1 ? rows - each * 4 : 0), read ? each + (thread == 1 ? rows - each * 4 : 0) : nil, 1, elapsed, cpu / 4, reads.map { $0 / 4 })
            })
        }
        let name = column("Products", "p", "Name")
        let warnings = actual ? #"<Warnings><SpillToTempDb SpillLevel="1" SpilledThreadCount="2"/><HashSpillDetails GrantedMemoryKb="1536" UsedMemoryKb="1536" WritesToTempDb="212" ReadsFromTempDb="212"/></Warnings>"# : ""
        let times = actual ? #"<QueryTimeStats CpuTime="388" ElapsedTime="96"/>"# : ""
        let elapsed = (stage ?? 0) * 25
        return document(statement(id: 1, text: parallelSQL, type: "SELECT", cost: "4.18216", rows: "398")
            + #"<QueryPlan DegreeOfParallelism="4" MemoryGrant="3072" CachedPlanSize="64" CompileTime="9" CompileCPU="9" CompileMemory="712">"#
            + #"<ThreadStat Branches="2" UsedThreads="8"><ThreadReservation NodeId="0" ReservedThreads="8"/></ThreadStat>"#
            + (actual ? #"<MemoryGrantInfo SerialRequiredMemory="1536" SerialDesiredMemory="3072" RequiredMemory="1536" DesiredMemory="3072" RequestedMemory="3072" GrantWaitTime="0" GrantedMemory="3072" MaxUsedMemory="3072" MaxQueryMemory="207360"/>"#
                : #"<MemoryGrantInfo SerialRequiredMemory="1536" SerialDesiredMemory="3072"/>"#)
            + times
            + #"<RelOp NodeId="0" PhysicalOp="Parallelism" LogicalOp="Gather Streams" EstimateRows="398" EstimateIO="0" EstimateCPU="0.0298" AvgRowSize="65" EstimatedTotalSubtreeCost="4.18216" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + name + "<ColumnReference Column=\"Expr1004\"/></OutputList>"
            + (stage == nil ? "" : runTime([(0, sorted, nil, 1, elapsed + 20, 0, nil)]))
            + #"<Parallelism><OrderBy><OrderByColumn Ascending="0"><ColumnReference Column="Expr1004"/></OrderByColumn></OrderBy>"#
            + #"<RelOp NodeId="1" PhysicalOp="Sort" LogicalOp="Sort" EstimateRows="398" EstimateIO="0.0028" EstimateCPU="0.0049" AvgRowSize="65" EstimatedTotalSubtreeCost="4.15233" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + name + "<ColumnReference Column=\"Expr1004\"/></OutputList>" + #"<MemoryFractions Input="0.2" Output="1"/>"#
            + split(sorted, elapsed: elapsed + 18, cpu: 8)
            + #"<Sort Distinct="0"><OrderBy><OrderByColumn Ascending="0"><ColumnReference Column="Expr1004"/></OrderByColumn></OrderBy>"#
            + #"<RelOp NodeId="2" PhysicalOp="Compute Scalar" LogicalOp="Compute Scalar" EstimateRows="398" EstimateIO="0" EstimateCPU="0.00004" AvgRowSize="65" EstimatedTotalSubtreeCost="4.14453" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + name + "<ColumnReference Column=\"Expr1004\"/></OutputList>"
            + split(grouped, elapsed: elapsed + 16, cpu: 4)
            + #"<ComputeScalar><DefinedValues><DefinedValue><ColumnReference Column="Expr1004"/><ScalarOperator ScalarString="CASE WHEN [Expr1009]=(0) THEN NULL ELSE [Expr1010] END"/></DefinedValue></DefinedValues>"#
            + #"<RelOp NodeId="3" PhysicalOp="Hash Match" LogicalOp="Aggregate" EstimateRows="398" EstimateIO="0" EstimateCPU="0.5326" AvgRowSize="65" EstimatedTotalSubtreeCost="4.14449" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + name + "<ColumnReference Column=\"Expr1009\"/><ColumnReference Column=\"Expr1010\"/></OutputList>" + warnings
            + #"<MemoryFractions Input="0.8" Output="0.8"/>"#
            + split(grouped, elapsed: elapsed + 15, cpu: 96)
            + #"<Hash BitmapCreator="0"><DefinedValues><DefinedValue><ColumnReference Column="Expr1010"/><ScalarOperator ScalarString="SUM([Expr1005])"/></DefinedValue></DefinedValues><HashKeysBuild>"#
            + name + "</HashKeysBuild>"
            + #"<RelOp NodeId="4" PhysicalOp="Parallelism" LogicalOp="Repartition Streams" EstimateRows="248000" EstimateIO="0" EstimateCPU="0.3021" AvgRowSize="65" EstimatedTotalSubtreeCost="3.61189" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + name + "<ColumnReference Column=\"Expr1005\"/></OutputList>"
            + split(joined, elapsed: elapsed + 9, cpu: 40)
            + #"<Parallelism PartitioningType="Hash"><PartitionColumns>"# + name + "</PartitionColumns>"
            + #"<RelOp NodeId="5" PhysicalOp="Hash Match" LogicalOp="Inner Join" EstimateRows="248000" EstimateIO="0" EstimateCPU="1.2033" AvgRowSize="65" EstimatedTotalSubtreeCost="3.30979" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + name + "<ColumnReference Column=\"Expr1005\"/></OutputList>" + #"<MemoryFractions Input="0.2" Output="0.2"/>"#
            + split(joined, elapsed: elapsed + 6, cpu: 120)
            + #"<Hash BitmapCreator="0"><DefinedValues/><HashKeysBuild>"# + column("Products", "p", "ProductID") + "</HashKeysBuild><HashKeysProbe>"
            + column("OrderLines", "l", "ProductID") + "</HashKeysProbe>"
            + #"<RelOp NodeId="6" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="400" EstimatedRowsRead="400" EstimateIO="0.0050" EstimateCPU="0.0012" AvgRowSize="61" EstimatedTotalSubtreeCost="0.0062" TableCardinality="400" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + columns("Products", "p", ["ProductID", "Name"]) + "</OutputList>"
            + split(stage == nil ? 0 : 400, read: true, elapsed: 1, cpu: 1, reads: 5)
            + #"<IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">"# + object("Products", "PK_Products", "p", kind: "Clustered")
            + "</IndexScan></RelOp>"
            + #"<RelOp NodeId="7" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="250000" EstimatedRowsRead="250000" EstimateIO="1.8431" EstimateCPU="0.2751" AvgRowSize="23" EstimatedTotalSubtreeCost="2.1182" TableCardinality="250000" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + columns("OrderLines", "l", ["ProductID", "Quantity", "Price"]) + "</OutputList>"
            + split(scanned, read: true, elapsed: elapsed + 3, cpu: 140, reads: 1650 * scanned / 250_000)
            + #"<IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">"# + object("OrderLines", "PK_OrderLines", "l", kind: "Clustered")
            + "</IndexScan></RelOp></Hash></RelOp></Parallelism></RelOp></Hash></RelOp></ComputeScalar></RelOp></Sort></RelOp></Parallelism></RelOp>"
            + "</QueryPlan></StmtSimple>")
    }

    /// The three-statement batch's plan: estimated (every statement), or a statement's actual plan.
    static func batchPlan(actual: Bool, statement number: Int? = nil) -> String {
        let declare = #"<StmtSimple StatementCompId="1" StatementId="1" StatementText="DECLARE @since datetime2 = '2026-01-01'" StatementType="ASSIGN" RetrievedFromCache="true"/>"#
        let count = statement(id: 2, text: "SELECT COUNT(*) FROM dbo.Orders WHERE OrderedAt >= @since", type: "SELECT", cost: "0.0185", rows: "1")
            + #"<QueryPlan DegreeOfParallelism="1" CachedPlanSize="24" CompileTime="1" CompileCPU="1" CompileMemory="160">"#
            + (actual ? #"<QueryTimeStats CpuTime="1" ElapsedTime="1"/>"# : "")
            + #"<RelOp NodeId="0" PhysicalOp="Compute Scalar" LogicalOp="Compute Scalar" EstimateRows="1" EstimateIO="0" EstimateCPU="0.0000001" AvgRowSize="11" EstimatedTotalSubtreeCost="0.0185" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList><ColumnReference Column=\"Expr1001\"/></OutputList>" + (actual ? runTime([(0, 1, nil, 1, 1, 1, nil)]) : "")
            + #"<ComputeScalar><DefinedValues><DefinedValue><ColumnReference Column="Expr1001"/><ScalarOperator ScalarString="CONVERT_IMPLICIT(int,[Expr1002],0)"/></DefinedValue></DefinedValues>"#
            + #"<RelOp NodeId="1" PhysicalOp="Stream Aggregate" LogicalOp="Aggregate" EstimateRows="1" EstimateIO="0" EstimateCPU="0.00101" AvgRowSize="11" EstimatedTotalSubtreeCost="0.0185" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList><ColumnReference Column=\"Expr1002\"/></OutputList>" + (actual ? runTime([(0, 1, nil, 1, 1, 1, nil)]) : "")
            + #"<StreamAggregate><DefinedValues><DefinedValue><ColumnReference Column="Expr1002"/><ScalarOperator ScalarString="Count(*)"/></DefinedValue></DefinedValues>"#
            + #"<RelOp NodeId="2" PhysicalOp="Index Scan" LogicalOp="Index Scan" EstimateRows="1680" EstimatedRowsRead="2400" EstimateIO="0.0127" EstimateCPU="0.0028" AvgRowSize="9" EstimatedTotalSubtreeCost="0.0155" TableCardinality="2400" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList/>" + (actual ? runTime([(0, 1680, 2400, 1, 1, 0, 9)]) : "")
            + #"<IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">"# + object("Orders", "IX_Orders_CustomerID", "Orders", kind: "NonClustered")
            + #"<Predicate><ScalarOperator ScalarString="[pugshop].[dbo].[Orders].[OrderedAt]&gt;=[@since]"/></Predicate></IndexScan></RelOp></StreamAggregate></RelOp></ComputeScalar></RelOp>"#
            + #"<ParameterList><ColumnReference Column="@since" ParameterDataType="datetime2(7)" ParameterCompiledValue="'2026-01-01 00:00:00.0000000'""#
            + (actual ? #" ParameterRuntimeValue="'2026-01-01 00:00:00.0000000'""# : "") + "/></ParameterList></QueryPlan></StmtSimple>"
        let top = statement(id: 3, text: "SELECT TOP (5) Name, Price FROM dbo.Products ORDER BY Price DESC", type: "SELECT", cost: "0.0143", rows: "5")
            + #"<QueryPlan DegreeOfParallelism="1" MemoryGrant="1024" CachedPlanSize="24" CompileTime="1" CompileCPU="1" CompileMemory="168">"#
            + (actual ? #"<QueryTimeStats CpuTime="1" ElapsedTime="1"/>"# : "")
            + #"<RelOp NodeId="0" PhysicalOp="Sort" LogicalOp="TopN Sort" EstimateRows="5" EstimateIO="0.0112613" EstimateCPU="0.0001" AvgRowSize="65" EstimatedTotalSubtreeCost="0.0143" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + columns("Products", "Products", ["Name", "Price"]) + "</OutputList>" + (actual ? runTime([(0, 5, nil, 1, 1, 1, nil)]) : "")
            + #"<TopSort Distinct="0" Rows="5"><OrderBy><OrderByColumn Ascending="0">"# + column("Products", "Products", "Price") + "</OrderByColumn></OrderBy>"
            + #"<RelOp NodeId="1" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="400" EstimatedRowsRead="400" EstimateIO="0.0028" EstimateCPU="0.0002" AvgRowSize="65" EstimatedTotalSubtreeCost="0.0030" TableCardinality="400" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + columns("Products", "Products", ["Name", "Price"]) + "</OutputList>" + (actual ? runTime([(0, 400, 400, 1, 0, 0, 5)]) : "")
            + #"<IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">"# + object("Products", "PK_Products", "Products", kind: "Clustered")
            + "</IndexScan></RelOp></TopSort></RelOp></QueryPlan></StmtSimple>"
        switch number {
        case 2?: return document(count)
        case 3?: return document(top)
        default: return document(declare + count + top)
        }
    }

    /// The temporary table batch's INSERT, as its actual plan.
    static var tempInsertPlan: String {
        document(statement(id: 2, text: "INSERT INTO #recent (OrderID) SELECT OrderID FROM dbo.Orders WHERE OrderedAt >= '2026-03-01'", type: "INSERT",
                           cost: "0.0362", rows: "120")
            + #"<QueryPlan DegreeOfParallelism="1" CachedPlanSize="32" CompileTime="2" CompileCPU="2" CompileMemory="240"><QueryTimeStats CpuTime="2" ElapsedTime="3"/>"#
            + #"<RelOp NodeId="0" PhysicalOp="Clustered Index Insert" LogicalOp="Insert" EstimateRows="120" EstimateIO="0.0172" EstimateCPU="0.0001" AvgRowSize="9" EstimatedTotalSubtreeCost="0.0362" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList/>" + runTime([(0, 120, nil, 1, 2, 1, 4)])
            + #"<Update DMLRequestSort="0"><Object Database="[tempdb]" Schema="[dbo]" Table="[#recent]" Index="[PK__#recent]" IndexKind="Clustered" Storage="RowStore"/>"#
            + #"<RelOp NodeId="1" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="120" EstimatedRowsRead="2400" EstimateIO="0.0168" EstimateCPU="0.0028" AvgRowSize="11" EstimatedTotalSubtreeCost="0.0196" TableCardinality="2400" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + column("Orders", "Orders", "OrderID") + "</OutputList>" + runTime([(0, 120, 2400, 1, 1, 1, 31)])
            + #"<IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">"# + object("Orders", "PK_Orders", "Orders", kind: "Clustered")
            + #"<Predicate><ScalarOperator ScalarString="[pugshop].[dbo].[Orders].[OrderedAt]&gt;='2026-03-01 00:00:00.0000000'"/></Predicate></IndexScan></RelOp></Update></RelOp></QueryPlan></StmtSimple>"#)
    }

    /// The temporary table batch's SELECT, as its actual plan.
    static var tempSelectPlan: String {
        document(statement(id: 3, text: "SELECT r.OrderID, o.Total FROM #recent AS r JOIN dbo.Orders AS o ON o.OrderID = r.OrderID", type: "SELECT",
                           cost: "0.0391", rows: "120")
            + #"<QueryPlan DegreeOfParallelism="1" CachedPlanSize="32" CompileTime="2" CompileCPU="2" CompileMemory="232"><QueryTimeStats CpuTime="1" ElapsedTime="2"/>"#
            + #"<RelOp NodeId="0" PhysicalOp="Nested Loops" LogicalOp="Inner Join" EstimateRows="120" EstimateIO="0" EstimateCPU="0.0005" AvgRowSize="17" EstimatedTotalSubtreeCost="0.0391" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + column("Orders", "o", "Total") + "</OutputList>" + runTime([(0, 120, nil, 1, 2, 1, nil)])
            + #"<NestedLoops Optimized="0"><OuterReferences><ColumnReference Database="[tempdb]" Schema="[dbo]" Table="[#recent]" Alias="[r]" Column="OrderID"/></OuterReferences>"#
            + #"<RelOp NodeId="1" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="120" EstimatedRowsRead="120" EstimateIO="0.0031" EstimateCPU="0.0003" AvgRowSize="11" EstimatedTotalSubtreeCost="0.0034" TableCardinality="120" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + #"<OutputList><ColumnReference Database="[tempdb]" Schema="[dbo]" Table="[#recent]" Alias="[r]" Column="OrderID"/></OutputList>"# + runTime([(0, 120, 120, 1, 0, 0, 2)])
            + #"<IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore"><Object Database="[tempdb]" Schema="[dbo]" Table="[#recent]" Index="[PK__#recent]" Alias="[r]" IndexKind="Clustered" Storage="RowStore"/></IndexScan></RelOp>"#
            + #"<RelOp NodeId="2" PhysicalOp="Clustered Index Seek" LogicalOp="Clustered Index Seek" EstimateRows="1" EstimateIO="0.003125" EstimateCPU="0.0001581" AvgRowSize="13" EstimatedTotalSubtreeCost="0.0352" TableCardinality="2400" Parallel="0" EstimateRebinds="119" EstimateRewinds="0" EstimatedExecutionMode="Row">"#
            + "<OutputList>" + column("Orders", "o", "Total") + "</OutputList>" + runTime([(0, 120, 120, 120, 1, 1, 240)])
            + #"<IndexScan Ordered="1" ScanDirection="FORWARD" ForcedIndex="0" ForceSeek="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">"# + object("Orders", "PK_Orders", "o", kind: "Clustered")
            + #"<SeekPredicates><SeekPredicateNew><SeekKeys><Prefix ScanType="EQ"><RangeColumns>"# + column("Orders", "o", "OrderID")
            + #"</RangeColumns><RangeExpressions><ScalarOperator ScalarString="[tempdb].[dbo].[#recent].[OrderID] as [r].[OrderID]"/></RangeExpressions></Prefix></SeekKeys></SeekPredicateNew></SeekPredicates>"#
            + "</IndexScan></RelOp></NestedLoops></RelOp></QueryPlan></StmtSimple>")
    }
}

/// The sample's dialect shows plans as SQL Server's does.
nonisolated extension SampleSQLServerDialect: RelationalPlanSupport {
    var planFileExtension: String { base.planFileExtension }
    var planFileKind: String { base.planFileKind }
    var planSourceName: String { base.planSourceName }
    func plan(fromFile data: Data) throws -> RelationalPlan { try base.plan(fromFile: data) }
    func plan(fromText text: String) throws -> RelationalPlan { try base.plan(fromText: text) }
    func isPlanText(_ text: String) -> Bool { base.isPlanText(text) }
    func fileData(of plan: RelationalPlan) -> Data { base.fileData(of: plan) }
    func readableSource(of plan: RelationalPlan) -> String { base.readableSource(of: plan) }
    func isPlanColumns(_ columns: [RelationalColumn]) -> Bool { base.isPlanColumns(columns) }
    func plan(fromResults results: [RelationalResult], isActual: Bool) throws -> RelationalPlan { try base.plan(fromResults: results, isActual: isActual) }
    func batchesAroundRun(actualPlan: Bool, liveStatistics: Bool, session: any RelationalSession) -> (before: [String], after: [String]) {
        base.batchesAroundRun(actualPlan: actualPlan, liveStatistics: liveStatistics, session: session)
    }
    func explain(_ batch: String, analyze: Bool, on connection: any RelationalConnection) async throws -> RelationalPlanExplanation {
        try await base.explain(batch, analyze: analyze, on: connection)
    }
    var explainsInsideTransactions: Bool { base.explainsInsideTransactions }
    func offersActualPlan(after error: any Error) -> Bool { base.offersActualPlan(after: error) }
    var rolledBackNote: String { base.rolledBackNote }
    func operatorDescription(of node: RelationalPlanNode) -> String? { base.operatorDescription(of: node) }
    func iconName(of node: RelationalPlanNode) -> String? { base.iconName(of: node) }
    func missingIndexScript(_ index: RelationalMissingIndex) -> String { base.missingIndexScript(index) }
    func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool) -> [RelationalPlanMatch] {
        base.compare(left, right, ignoringDatabase: ignoringDatabase)
    }
    func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String> { base.differences(between: left, and: right) }
    var storedPlansName: String? { base.storedPlansName }
    func storedQueries(matching text: String, in database: String, session: any RelationalSession) async throws -> [RelationalStoredQuery] {
        try await base.storedQueries(matching: text, in: database, session: session)
    }
    func storedPlans(of query: Int, in database: String, session: any RelationalSession) async throws -> [RelationalStoredPlan] {
        try await base.storedPlans(of: query, in: database, session: session)
    }
    func storedPlan(_ id: Int, in database: String, session: any RelationalSession) async throws -> RelationalPlan {
        try await base.storedPlan(id, in: database, session: session)
    }
    func supportsLiveStatistics(session: any RelationalSession) -> Bool { base.supportsLiveStatistics(session: session) }
    func liveStatisticsNote(session: any RelationalSession) -> String? { base.liveStatisticsNote(session: session) }
    func sessionID(of connection: any RelationalConnection) -> Int? { base.sessionID(of: connection) }
    func liveReadings(of sessionID: Int, in database: String, session: any RelationalSession, every interval: Duration)
        -> AsyncThrowingStream<RelationalLivePlanReading, any Error> {
        base.liveReadings(of: sessionID, in: database, session: session, every: interval)
    }
}
#endif

import Foundation

/// Reads showplan XML (estimated, actual or in flight, any version from SQL Server 2005’s 1.0 to 2025’s) into a
/// `RelationalPlan`.
///
/// **Statements.** Every statement becomes one, in order, numbered from 1 across all the documents: plain statements;
/// an IF’s condition, then the statements of its THEN and ELSE; the statements of procedures and functions a statement
/// runs, after it. A cursor’s statement gets a Cursor node over its operations’ plans. Each statement’s share of the
/// batch is its estimated cost over all of theirs (estimated even in an actual plan).
///
/// **Operators.** Each RelOp becomes a node with its NodeId, its name (see `SQLServerPlanOperators`), the object and
/// index it reads, its estimates (its own cost is its subtree’s less its children’s, never below zero; executions are
/// rebinds and rewinds plus one), and in an actual plan what happened, added up over its threads: rows, rows read,
/// executions, CPU time and reads are summed, while elapsed time is the longest thread’s. In row mode an operator’s
/// time includes its children’s; in batch mode it’s its own. Parsing is lenient: unknown elements, attributes and
/// operators are kept as properties and never fail the plan.
struct SQLServerShowplanReader {
    typealias Element = SQLServerPlanXML.Element

    private var statements: [RelationalPlanStatement] = []
    private var sawRunTime = false
    private var nextSyntheticID = -1

    /// Reads documents (one per batch for an estimated plan, one per statement for an actual one) into one plan; nil
    /// `isActual` decides from the documents (run-time counters mean an actual plan).
    static func plan(documents: [String], isActual: Bool?) throws -> RelationalPlan {
        var reader = SQLServerShowplanReader()
        for document in documents {
            let root = try SQLServerPlanXML.parse(withoutDeclaration(document))
            guard root.name == "ShowPlanXML" else {
                throw SQLServerPlanError("This isn’t a SQL Server plan: its XML starts with <\(root.name)>, not <ShowPlanXML>.")
            }
            for batch in root.child("BatchSequence")?.children("Batch") ?? [] {
                for block in batch.children("Statements") { reader.readBlock(block) }
            }
        }
        let total = reader.statements.compactMap(\.estimatedCost).reduce(0, +)
        if total > 0 {
            for index in reader.statements.indices {
                reader.statements[index].costShare = reader.statements[index].estimatedCost.map { $0 / total }
            }
        }
        return RelationalPlan(statements: reader.statements, isActual: isActual ?? reader.sawRunTime, source: mergedSource(documents), sourceFormat: .xml)
    }

    // MARK: Statements

    private mutating func readBlock(_ block: Element) {
        for statement in block.children {
            switch statement.name {
            case "StmtSimple":
                add(statement, queryPlan: statement.child("QueryPlan"))
                readFunctions(statement)
            case "StmtCond":
                add(statement, queryPlan: statement.path("Condition", "QueryPlan"))
                if let condition = statement.child("Condition") { readFunctions(condition) }
                if let then = statement.path("Then", "Statements") { readBlock(then) }
                if let otherwise = statement.path("Else", "Statements") { readBlock(otherwise) }
            case "StmtCursor":
                add(statement, queryPlan: nil, root: cursorNode(statement.child("CursorPlan")))
            case "StmtReceive":
                add(statement, queryPlan: nil, root: operationsNode(statement.child("ReceivePlan"), name: "Receive", symbol: "iteratorCatchAll"))
            case "StmtUseDb":
                add(statement, queryPlan: nil)
            case "ExternalDistributedComputation":
                readBlock(statement)
            default:
                break
            }
        }
    }

    /// The statements of the procedures and functions a statement runs, after it.
    private mutating func readFunctions(_ element: Element) {
        for function in element.children("UDF") + element.children("StoredProc") {
            if let block = function.child("Statements") { readBlock(block) }
        }
    }

    private mutating func add(_ element: Element, queryPlan: Element?, root: RelationalPlanNode? = nil) {
        let statementCost = element.double("StatementSubTreeCost")
        var statement = RelationalPlanStatement(id: statements.count + 1)
        statement.text = (element["StatementText"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        statement.kind = element["StatementType"] ?? ""
        statement.estimatedCost = statementCost
        statement.earlyAbortReason = element["StatementOptmEarlyAbortReason"]
        if let root {
            statement.root = root
        } else if let relOp = queryPlan?.child("RelOp") {
            statement.root = node(relOp, statementCost: statementCost ?? relOp.double("EstimatedTotalSubtreeCost"))
        }
        var properties = SQLServerPlanProperties.attributes(of: element, skipping: ["StatementText"])
        if let options = element.child("StatementSetOptions") { properties.append(SQLServerPlanProperties.property(options)) }
        if let queryPlan {
            statement.compileTime = queryPlan.double("CompileTime")
            statement.executionTime = queryPlan.child("QueryTimeStats")?.double("ElapsedTime")
            statement.degreeOfParallelism = queryPlan.int("DegreeOfParallelism")
            statement.memoryGrantKB = queryPlan.int("MemoryGrant") ?? queryPlan.child("MemoryGrantInfo")?.int("GrantedMemory")
            statement.missingIndexes = Self.missingIndexes(queryPlan)
            statement.warnings = SQLServerPlanProperties.warnings(queryPlan.child("Warnings"))
            statement.parameters = (queryPlan.child("ParameterList")?.children("ColumnReference") ?? []).map { reference in
                RelationalPlanParameter(name: reference["Column"] ?? "", compiledValue: reference["ParameterCompiledValue"].map(Self.unwrapped),
                                        runtimeValue: reference["ParameterRuntimeValue"].map(Self.unwrapped), type: reference["ParameterDataType"])
            }
            properties += SQLServerPlanProperties.attributes(of: queryPlan)
            properties += queryPlan.children.filter { !["RelOp", "Warnings", "MissingIndexes", "ParameterList"].contains($0.name) }.map { child in
                child.name == "WaitStats" ? Self.waitStats(child) : SQLServerPlanProperties.property(child)
            }
            if let list = queryPlan.child("ParameterList") { properties.append(Self.parameterList(list)) }
        }
        if let dispatcher = element.child("Dispatcher") { properties.append(SQLServerPlanProperties.property(dispatcher)) }
        statement.properties = properties
        statements.append(statement)
    }

    /// The waits of an execution, longest first (the server lists them shortest first).
    private static func waitStats(_ element: Element) -> RelationalPlanProperty {
        let waits = element.children("Wait").sorted { ($0.double("WaitTimeMs") ?? 0) > ($1.double("WaitTimeMs") ?? 0) }
        return RelationalPlanProperty(name: SQLServerPlanProperties.displayName("WaitStats"), children: waits.map { wait in
            RelationalPlanProperty(name: wait["WaitType"] ?? "", value: (wait["WaitTimeMs"] ?? "") + " ms", children: SQLServerPlanProperties.attributes(of: wait))
        })
    }

    /// The parameters with the values the plan was compiled for and, in an actual plan, ran with.
    private static func parameterList(_ element: Element) -> RelationalPlanProperty {
        RelationalPlanProperty(name: SQLServerPlanProperties.displayName("ParameterList"), children: element.children("ColumnReference").map { reference in
            RelationalPlanProperty(name: reference["Column"] ?? "", value: reference["ParameterCompiledValue"].map(unwrapped) ?? "",
                                   children: SQLServerPlanProperties.attributes(of: reference, skipping: ["Column"]))
        })
    }

    /// A parameter value without the parentheses the plan puts around it: `(5)` → `5`, `(N'abc')` → `N'abc'`.
    static func unwrapped(_ value: String) -> String {
        guard value.hasPrefix("("), value.hasSuffix(")"), value.count >= 2 else { return value }
        return String(value.dropFirst().dropLast())
    }

    // MARK: Cursors

    /// A cursor statement’s Cursor node, over a node for each of its operations (fetch, population, refresh).
    private mutating func cursorNode(_ plan: Element?) -> RelationalPlanNode? {
        guard let plan else { return nil }
        let type = plan["CursorActualType"] ?? plan["CursorRequestedType"]
        let symbol = switch type {
        case "Dynamic": "dynamic"
        case "Keyset": "keyset"
        case "SnapShot": "snapshot"
        case "FastForward": "fastForward"
        default: "cursorCatchAll"
        }
        let name = type.map { "Cursor (\($0))" } ?? "Cursor"
        return operationsNode(plan, name: name, symbol: symbol)
    }

    /// A node of PuggleDB’s own (with a negative ID) over the plans of a cursor’s or RECEIVE’s operations.
    private mutating func operationsNode(_ plan: Element?, name: String, symbol: String) -> RelationalPlanNode? {
        guard let plan else { return nil }
        var children: [RelationalPlanNode] = []
        for operation in plan.children("Operation") {
            guard let queryPlan = operation.child("QueryPlan"), let relOp = queryPlan.child("RelOp") else { continue }
            let type = operation["OperationType"] ?? "Operation"
            let label = switch type {
            case "FetchQuery": "Fetch Query"
            case "PopulateQuery": "Population Query"
            case "RefreshQuery": "Refresh Query"
            default: SQLServerPlanProperties.displayName(type)
            }
            let inner = node(relOp, statementCost: relOp.double("EstimatedTotalSubtreeCost"))
            children.append(RelationalPlanNode(id: syntheticID(), operation: label, symbol: SQLServerPlanOperators.symbolKey(label),
                                               properties: SQLServerPlanProperties.attributes(of: queryPlan), estimatedCost: inner.estimatedCost,
                                               operatorCost: 0, children: [inner]))
        }
        return RelationalPlanNode(id: syntheticID(), operation: name, symbol: symbol, properties: SQLServerPlanProperties.attributes(of: plan),
                                  estimatedCost: children.compactMap(\.estimatedCost).reduce(0, +), operatorCost: 0, children: children)
    }

    private mutating func syntheticID() -> Int {
        defer { nextSyntheticID -= 1 }
        return nextSyntheticID
    }

    // MARK: Operators

    /// The elements of a RelOp that aren’t its operator-specific element.
    private static let commonChildren: Set<String> = ["OutputList", "Warnings", "MemoryFractions", "RunTimeInformation", "RunTimePartitionSummary",
                                                      "InternalInfo"]

    private mutating func node(_ relOp: Element, statementCost: Double?) -> RelationalPlanNode {
        let operation = relOp.children.first { !Self.commonChildren.contains($0.name) }
        let physical = relOp["PhysicalOp"] ?? operation?.name ?? "Unknown"
        let logical = relOp["LogicalOp"]
        let description = SQLServerPlanOperators.describe(physical: physical, logical: logical, operation: operation)
        var children: [RelationalPlanNode] = []
        for child in operation?.children("RelOp") ?? [] {
            children.append(node(child, statementCost: statementCost))
        }
        let subtree = relOp.double("EstimatedTotalSubtreeCost")
        let objects = operation?.children("Object") ?? []
        let id: Int
        if let nodeID = relOp.int("NodeId") { id = nodeID } else { id = syntheticID() }
        var node = RelationalPlanNode(id: id, operation: description.name, physicalOperation: description.physical, logicalOperation: logical,
                                      symbol: description.symbol)
        if let object = objects.first {
            let name = [object["Schema"], object["Table"]].compactMap { $0.map(Self.unbracketed) }.joined(separator: ".")
            node.object = name.isEmpty ? nil : name
            node.index = object["Index"].map(Self.unbracketed)
        }
        node.estimatedRows = relOp.double("EstimateRows")
        node.estimatedRowsRead = relOp.double("EstimatedRowsRead")
        node.estimatedCost = subtree
        node.estimatedIO = relOp.double("EstimateIO")
        node.estimatedCPU = relOp.double("EstimateCPU")
        node.estimatedExecutions = (relOp.double("EstimateRebinds") ?? 0) + (relOp.double("EstimateRewinds") ?? 0) + 1
        if let subtree {
            node.operatorCost = max(0, subtree - children.compactMap(\.estimatedCost).reduce(0, +))
        }
        node.isParallel = relOp.flag("Parallel") ?? false
        node.executionMode = relOp["EstimatedExecutionMode"]
        node.warnings = SQLServerPlanProperties.warnings(relOp.child("Warnings"))
        node.children = children
        let runTime = Self.runTime(relOp.child("RunTimeInformation"))
        if let runTime {
            sawRunTime = true
            node.actualRows = runTime.rows
            node.actualRowsRead = runTime.rowsRead
            node.actualExecutions = runTime.executions
            node.actualTimeMs = runTime.elapsed
            node.actualCPUms = runTime.cpu
            node.actualLogicalReads = runTime.logicalReads
            if let mode = runTime.mode { node.executionMode = mode }
        }
        node.properties = properties(relOp, operation: operation, node: node, runTime: runTime, statementCost: statementCost)
        node.summary = summary(relOp, operation: operation)
        return node
    }

    /// A few properties for a tooltip: the object, seek keys, predicate, join and sort columns, and output.
    private func summary(_ relOp: Element, operation: Element?) -> [RelationalPlanProperty] {
        var summary: [RelationalPlanProperty] = []
        func add(_ name: String, _ value: String?) {
            if let value, !value.isEmpty { summary.append(RelationalPlanProperty(name: name, value: value)) }
        }
        if let operation {
            add("Object", operation.children("Object").map(SQLServerPlanProperties.objectText).joined(separator: ", "))
            add("Seek Predicates", operation.child("SeekPredicates").flatMap(SQLServerPlanProperties.summary))
            for name in ["Predicate", "HashKeysBuild", "HashKeysProbe", "ProbeResidual", "OuterReferences", "OrderBy", "GroupBy", "TopExpression"] {
                add(SQLServerPlanProperties.displayName(name), operation.child(name).flatMap(SQLServerPlanProperties.summary))
            }
        }
        add("Output List", relOp.child("OutputList").flatMap(SQLServerPlanProperties.summary))
        return summary
    }

    /// Every property of an operator: the figures worked out from its attributes first, then its attributes, its
    /// operator-specific element’s, what happened in an actual plan, and the rest of its elements.
    private func properties(_ relOp: Element, operation: Element?, node: RelationalPlanNode, runTime: RunTime?, statementCost: Double?)
        -> [RelationalPlanProperty] {
        var properties: [RelationalPlanProperty] = []
        if let cost = node.operatorCost {
            let share = statementCost.map { $0 > 0 ? " (" + Self.percent(cost / $0) + ")" : "" } ?? ""
            properties.append(RelationalPlanProperty(name: "Estimated Operator Cost", value: Self.number(cost) + share))
        }
        if let executions = node.estimatedExecutions {
            properties.append(RelationalPlanProperty(name: "Estimated Executions", value: Self.number(executions)))
            if let rows = node.estimatedRows {
                properties.append(RelationalPlanProperty(name: "Estimated Rows for All Executions", value: Self.number(rows * executions)))
                if let size = relOp.double("AvgRowSize") {
                    properties.append(RelationalPlanProperty(name: "Estimated Data Size (bytes)", value: Self.number(size * rows)))
                }
            }
        }
        properties += SQLServerPlanProperties.attributes(of: relOp)
        if let runTime { properties += runTime.properties }
        if let operation {
            properties += SQLServerPlanProperties.attributes(of: operation)
            properties += operation.children.filter { $0.name != "RelOp" }.map { SQLServerPlanProperties.property($0) }
        }
        for child in relOp.children where Self.commonChildren.contains(child.name) && child.name != "RunTimeInformation" {
            properties.append(SQLServerPlanProperties.property(child))
        }
        return properties
    }

    // MARK: Run time

    /// What an operator did, added up over its threads.
    struct RunTime {
        var rows: Double
        var rowsRead: Double?
        var executions: Double
        var elapsed: Double?
        var cpu: Double?
        var logicalReads: Double?
        var mode: String?
        var properties: [RelationalPlanProperty]
    }

    /// Counters summed over threads, except elapsed time, which is the longest thread’s. Nil without run-time information.
    static func runTime(_ element: Element?) -> RunTime? {
        guard let threads = element?.children("RunTimeCountersPerThread"), !threads.isEmpty else { return nil }
        func sum(_ name: String) -> Double? {
            let values = threads.compactMap { $0.double(name) }
            return values.isEmpty ? nil : values.reduce(0, +)
        }
        func thread(_ counters: Element) -> String {
            let number = counters["Thread"] ?? "?"
            guard let brick = counters["BrickId"] else { return "Thread " + number }
            return "Thread \(number) on Instance \(brick)"
        }
        func perThread(_ name: String) -> RelationalPlanProperty? {
            guard let total = sum(name) else { return nil }
            let children = threads.count > 1 ? threads.compactMap { counters in
                counters[name].map { RelationalPlanProperty(name: thread(counters), value: $0) }
            } : []
            return RelationalPlanProperty(name: SQLServerPlanProperties.displayName(name), value: number(total), children: children)
        }
        let elapsed = threads.compactMap { $0.double("ActualElapsedms") }.max()
        var properties: [RelationalPlanProperty] = []
        for name in ["ActualRows", "ActualRowsRead", "ActualExecutions", "Batches", "ActualRebinds", "ActualRewinds", "ActualEndOfScans"] {
            if let property = perThread(name) { properties.append(property) }
        }
        if let mode = threads.first?["ActualExecutionMode"] {
            properties.append(RelationalPlanProperty(name: SQLServerPlanProperties.displayName("ActualExecutionMode"), value: mode))
        }
        var time: [RelationalPlanProperty] = []
        if let elapsed {
            let children = threads.count > 1 ? threads.compactMap { counters in
                counters["ActualElapsedms"].map { RelationalPlanProperty(name: thread(counters), value: $0) }
            } : []
            time.append(RelationalPlanProperty(name: SQLServerPlanProperties.displayName("ActualElapsedms"), value: number(elapsed), children: children))
        }
        if let cpu = perThread("ActualCPUms") { time.append(cpu) }
        if !time.isEmpty { properties.append(RelationalPlanProperty(name: "Actual Time", children: time)) }
        let reads = ["ActualScans", "ActualLogicalReads", "ActualPhysicalReads", "ActualReadAheads", "ActualPageServerReads", "ActualPageServerReadAheads",
                     "ActualLobLogicalReads", "ActualLobPhysicalReads", "ActualLobReadAheads", "ActualLobPageServerReads",
                     "ActualLobPageServerReadAheads", "SegmentReads", "SegmentSkips"].compactMap(perThread)
        if !reads.isEmpty { properties.append(RelationalPlanProperty(name: "Actual I/O", children: reads)) }
        let memory = ["InputMemoryGrant", "OutputMemoryGrant", "UsedMemoryGrant"].compactMap(perThread)
        if !memory.isEmpty { properties.append(RelationalPlanProperty(name: "Memory Use", children: memory)) }
        if let aggregated = perThread("ActualLocallyAggregatedRows") { properties.append(aggregated) }
        if let join = threads.compactMap({ $0["ActualJoinType"] }).first {
            properties.append(RelationalPlanProperty(name: SQLServerPlanProperties.displayName("ActualJoinType"), value: join))
        }
        return RunTime(rows: sum("ActualRows") ?? 0, rowsRead: sum("ActualRowsRead"), executions: sum("ActualExecutions") ?? 0, elapsed: elapsed,
                       cpu: sum("ActualCPUms"), logicalReads: sum("ActualLogicalReads"), mode: threads.first?["ActualExecutionMode"], properties: properties)
    }

    // MARK: Missing indexes

    /// Every missing index the plan names, each once, with a CREATE INDEX that makes it.
    static func missingIndexes(_ queryPlan: Element) -> [RelationalMissingIndex] {
        var indexes: [RelationalMissingIndex] = []
        let memoryOptimized = Set(queryPlan.descendants("Object").filter { $0["Storage"] == "MemoryOptimized" }.map { object in
            [object["Database"], object["Schema"], object["Table"]].map { ($0 ?? "").lowercased() }.joined(separator: ".")
        })
        for group in queryPlan.child("MissingIndexes")?.children("MissingIndexGroup") ?? [] {
            let impact = group.double("Impact") ?? 0
            for missing in group.children("MissingIndex") {
                func columns(_ usage: String) -> [String] {
                    missing.children("ColumnGroup").filter { $0["Usage"] == usage }.flatMap { $0.children("Column") }.compactMap { $0["Name"].map(unbracketed) }
                }
                var index = RelationalMissingIndex(impact: impact, database: unbracketed(missing["Database"] ?? ""), schema: unbracketed(missing["Schema"] ?? ""),
                                                   table: unbracketed(missing["Table"] ?? ""), equality: columns("EQUALITY"), inequality: columns("INEQUALITY"),
                                                   include: columns("INCLUDE"))
                let key = [missing["Database"], missing["Schema"], missing["Table"]].map { ($0 ?? "").lowercased() }.joined(separator: ".")
                index.createStatement = createStatement(for: index, memoryOptimized: memoryOptimized.contains(key))
                if !indexes.contains(where: { $0.database == index.database && $0.schema == index.schema && $0.table == index.table
                    && $0.equality == index.equality && $0.inequality == index.inequality && $0.include == index.include }) {
                    indexes.append(index)
                }
            }
        }
        return indexes
    }

    /// `CREATE NONCLUSTERED INDEX [IX_Orders_CustomerID] ON [dbo].[Orders] ([CustomerID]) INCLUDE ([Total]);`, keys
    /// compared for equality first; for a memory-optimized table, `ALTER TABLE … ADD INDEX`, which takes no INCLUDE. To
    /// run in the index’s database.
    static func createStatement(for index: RelationalMissingIndex, memoryOptimized: Bool = false) -> String {
        let keys = index.equality + index.inequality
        let table = SQLServerQueryText.qualified(RelationalObjectRef(database: index.database, schema: index.schema, name: index.table))
        let name = SQLServerQueryText.bracketed(indexName(table: index.table, keys: keys))
        let keyList = "(" + keys.map(SQLServerQueryText.bracketed).joined(separator: ", ") + ")"
        if memoryOptimized { return "ALTER TABLE \(table) ADD INDEX \(name) NONCLUSTERED \(keyList);" }
        let include = index.include.isEmpty ? "" : " INCLUDE (" + index.include.map(SQLServerQueryText.bracketed).joined(separator: ", ") + ")"
        return "CREATE NONCLUSTERED INDEX \(name) ON \(table) \(keyList)\(include);"
    }

    /// `IX_<table>_<keys>`, letters, digits and underscores only, at most 128 characters.
    static func indexName(table: String, keys: [String]) -> String {
        let raw = (["IX", table] + keys).joined(separator: "_")
        let cleaned = String(raw.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" })
        return String(cleaned.prefix(128))
    }

    // MARK: Text

    /// A name without its brackets: `[Order Lines]` → `Order Lines`.
    static func unbracketed(_ name: String) -> String {
        guard name.hasPrefix("["), name.hasSuffix("]"), name.count >= 2 else { return name }
        return String(name.dropFirst().dropLast()).replacingOccurrences(of: "]]", with: "]")
    }

    /// A cost with up to seven decimals, as plans show them: `0.0032831`.
    static func number(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        var text = String(format: "%.7f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// A share as a percentage: `25%`, `0.4%`.
    static func percent(_ share: Double) -> String {
        let value = share * 100
        if value >= 10 || value == 0 { return String(Int(value.rounded())) + "%" }
        return String(format: "%.1f%%", value)
    }

    /// The document without an XML declaration, whose encoding (often utf-16 in saved plans) would no longer be true of
    /// the text.
    static func withoutDeclaration(_ document: String) -> String {
        var text = Substring(document)
        if text.hasPrefix("\u{FEFF}") { text = text.dropFirst() }
        let trimmed = text.drop { $0.isWhitespace }
        guard trimmed.hasPrefix("<?xml"), let end = trimmed.range(of: "?>") else { return String(text) }
        return String(trimmed[end.upperBound...])
    }

    /// Several documents as one: the later documents’ batches added to the first’s batch sequence, so the plan saves and
    /// opens as one file.
    static func mergedSource(_ documents: [String]) -> String {
        guard documents.count > 1 else { return documents.first.map(withoutDeclaration) ?? "" }
        var merged = withoutDeclaration(documents[0])
        guard let end = merged.range(of: "</BatchSequence>", options: .backwards) else { return documents.joined(separator: "\n") }
        var batches = ""
        for document in documents.dropFirst() {
            guard let start = document.range(of: "<Batch>"), let close = document.range(of: "</Batch>", options: .backwards),
                  start.lowerBound < close.upperBound else { continue }
            batches += document[start.lowerBound..<close.upperBound]
        }
        merged.insert(contentsOf: batches, at: end.lowerBound)
        return merged
    }
}

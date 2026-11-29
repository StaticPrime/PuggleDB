import Foundation

/// A query plan: each statement’s tree of operators, with estimates and, for an actual plan, what really happened.
public struct RelationalPlan: Hashable, Sendable {
    /// What the server sent the plan as.
    public enum SourceFormat: String, Hashable, Sendable, Codable, CaseIterable {
        /// SQL Server’s showplan XML.
        case xml
        /// PostgreSQL’s `EXPLAIN (FORMAT JSON)`.
        case json
        case text
    }

    /// The batch’s statements, in order: several for a T-SQL batch, one for a PostgreSQL statement.
    public var statements: [RelationalPlanStatement]
    /// Measured while running (an actual plan, PostgreSQL’s ANALYZE), rather than estimated.
    public var isActual: Bool
    /// The plan as the server sent it, for saving and for showing as text.
    public var source: String
    public var sourceFormat: SourceFormat

    public init(statements: [RelationalPlanStatement], isActual: Bool = false, source: String = "", sourceFormat: SourceFormat = .text) {
        self.statements = statements
        self.isActual = isActual
        self.source = source
        self.sourceFormat = sourceFormat
    }

    /// The first statement’s top operator.
    public var root: RelationalPlanNode? { statements.first?.root }

    /// Every statement’s operators, depth first.
    public var nodes: [RelationalPlanNode] { statements.flatMap(\.nodes) }
}

/// One statement’s plan.
public struct RelationalPlanStatement: Hashable, Sendable, Identifiable {
    /// Its number in the batch, from 1.
    public var id: Int
    /// The statement’s text.
    public var text: String
    /// What kind of statement it is, as the server says: "SELECT", "INSERT", "COND", "ASSIGN".
    public var kind: String
    /// Its top operator; nil for a statement without a plan (a SET, a DECLARE).
    public var root: RelationalPlanNode?
    /// The estimated cost of the whole statement, in the server’s units.
    public var estimatedCost: Double?
    /// Its share of the batch’s estimated cost, from 0 to 1.
    public var costShare: Double?
    /// Milliseconds spent planning, running and compiling, when the server says.
    public var planningTime: Double?
    public var executionTime: Double?
    public var compileTime: Double?
    /// How many threads ran it.
    public var degreeOfParallelism: Int?
    /// The memory granted to run it, in kilobytes.
    public var memoryGrantKB: Int?
    public var missingIndexes: [RelationalMissingIndex]
    public var warnings: [RelationalPlanWarning]
    public var parameters: [RelationalPlanParameter]
    /// Everything else the server said about the statement, nested as it says it.
    public var properties: [RelationalPlanProperty]
    /// Why the optimizer stopped looking for a better plan early ("TimeOut", "MemoryLimitExceeded"), when it did.
    public var earlyAbortReason: String?

    public init(id: Int, text: String = "", kind: String = "", root: RelationalPlanNode? = nil, estimatedCost: Double? = nil, costShare: Double? = nil,
                planningTime: Double? = nil, executionTime: Double? = nil, compileTime: Double? = nil, degreeOfParallelism: Int? = nil,
                memoryGrantKB: Int? = nil, missingIndexes: [RelationalMissingIndex] = [], warnings: [RelationalPlanWarning] = [],
                parameters: [RelationalPlanParameter] = [], properties: [RelationalPlanProperty] = [], earlyAbortReason: String? = nil) {
        self.id = id
        self.text = text
        self.kind = kind
        self.root = root
        self.estimatedCost = estimatedCost
        self.costShare = costShare
        self.planningTime = planningTime
        self.executionTime = executionTime
        self.compileTime = compileTime
        self.degreeOfParallelism = degreeOfParallelism
        self.memoryGrantKB = memoryGrantKB
        self.missingIndexes = missingIndexes
        self.warnings = warnings
        self.parameters = parameters
        self.properties = properties
        self.earlyAbortReason = earlyAbortReason
    }

    /// Every operator, depth first.
    public var nodes: [RelationalPlanNode] {
        var nodes: [RelationalPlanNode] = []
        func visit(_ node: RelationalPlanNode) {
            nodes.append(node)
            node.children.forEach(visit)
        }
        root.map(visit)
        return nodes
    }
}

/// One operator of a plan, with its inputs as children.
public struct RelationalPlanNode: Hashable, Sendable, Identifiable {
    /// Its number in the statement’s plan (SQL Server’s NodeId; PostgreSQL’s nodes are numbered depth first).
    public var id: Int
    /// The name to show: "Clustered Index Seek", "Hash Match (Inner Join)", "Seq Scan".
    public var operation: String
    /// SQL Server’s physical and logical operator names.
    public var physicalOperation: String?
    public var logicalOperation: String?
    /// The operator’s key for its icon ("clusteredIndexSeek", "hashMatch", "seqScan"), as the kind names them.
    public var symbol: String
    /// The table or view it reads, as the plan names it.
    public var object: String?
    /// The index it uses.
    public var index: String?
    /// A few properties for a tooltip: the predicate, the seek keys, the output.
    public var summary: [RelationalPlanProperty]
    /// Every property, nested as the server gives them.
    public var properties: [RelationalPlanProperty]
    /// Rows the optimizer expected it to return (per execution) and to read.
    public var estimatedRows: Double?
    public var estimatedRowsRead: Double?
    /// The estimated cost of it and everything under it.
    public var estimatedCost: Double?
    /// The estimated cost of this operator alone.
    public var operatorCost: Double?
    public var estimatedIO: Double?
    public var estimatedCPU: Double?
    public var estimatedExecutions: Double?
    /// What happened, in an actual plan: rows returned and read, executions (PostgreSQL’s loops), and time.
    public var actualRows: Double?
    public var actualRowsRead: Double?
    public var actualExecutions: Double?
    /// Milliseconds it ran, and its CPU time, in an actual plan.
    public var actualTimeMs: Double?
    public var actualCPUms: Double?
    /// Pages read from memory, in an actual plan.
    public var actualLogicalReads: Double?
    /// It ran on several threads.
    public var isParallel: Bool
    /// "Row" or "Batch", for SQL Server.
    public var executionMode: String?
    public var warnings: [RelationalPlanWarning]
    public var children: [RelationalPlanNode]

    public init(id: Int, operation: String, physicalOperation: String? = nil, logicalOperation: String? = nil, symbol: String = "", object: String? = nil,
                index: String? = nil, summary: [RelationalPlanProperty] = [], properties: [RelationalPlanProperty] = [], estimatedRows: Double? = nil,
                estimatedRowsRead: Double? = nil, estimatedCost: Double? = nil, operatorCost: Double? = nil, estimatedIO: Double? = nil,
                estimatedCPU: Double? = nil, estimatedExecutions: Double? = nil, actualRows: Double? = nil, actualRowsRead: Double? = nil,
                actualExecutions: Double? = nil, actualTimeMs: Double? = nil, actualCPUms: Double? = nil, actualLogicalReads: Double? = nil,
                isParallel: Bool = false, executionMode: String? = nil, warnings: [RelationalPlanWarning] = [], children: [RelationalPlanNode] = []) {
        self.id = id
        self.operation = operation
        self.physicalOperation = physicalOperation
        self.logicalOperation = logicalOperation
        self.symbol = symbol
        self.object = object
        self.index = index
        self.summary = summary
        self.properties = properties
        self.estimatedRows = estimatedRows
        self.estimatedRowsRead = estimatedRowsRead
        self.estimatedCost = estimatedCost
        self.operatorCost = operatorCost
        self.estimatedIO = estimatedIO
        self.estimatedCPU = estimatedCPU
        self.estimatedExecutions = estimatedExecutions
        self.actualRows = actualRows
        self.actualRowsRead = actualRowsRead
        self.actualExecutions = actualExecutions
        self.actualTimeMs = actualTimeMs
        self.actualCPUms = actualCPUms
        self.actualLogicalReads = actualLogicalReads
        self.isParallel = isParallel
        self.executionMode = executionMode
        self.warnings = warnings
        self.children = children
    }
}

/// A named value of a plan, nested: "Seek Keys" holding "Prefix" holding the columns.
public struct RelationalPlanProperty: Hashable, Sendable {
    public var name: String
    /// Its value as text; empty for a property that only groups others.
    public var value: String
    public var children: [RelationalPlanProperty]

    public init(name: String, value: String = "", children: [RelationalPlanProperty] = []) {
        self.name = name
        self.value = value
        self.children = children
    }
}

/// Something the server flagged about a plan or an operator: an implicit conversion, a spill, a missing statistic.
public struct RelationalPlanWarning: Hashable, Sendable {
    /// The warning’s kind, in the server’s words: "SpillToTempDb", "PlanAffectingConvert", "NoJoinPredicate".
    public var kind: String
    /// What it means, in a sentence.
    public var message: String

    public init(kind: String, message: String) {
        self.kind = kind
        self.message = message
    }
}

/// An index the optimizer would have liked to use.
public struct RelationalMissingIndex: Hashable, Sendable {
    /// How much it expects the statement’s cost to drop, in percent.
    public var impact: Double
    public var database: String
    public var schema: String
    public var table: String
    /// Columns compared for equality, then those compared otherwise, as keys; then columns to include.
    public var equality: [String]
    public var inequality: [String]
    public var include: [String]
    /// A CREATE INDEX statement that makes it, with a name.
    public var createStatement: String

    public init(impact: Double, database: String, schema: String, table: String, equality: [String] = [], inequality: [String] = [],
                include: [String] = [], createStatement: String = "") {
        self.impact = impact
        self.database = database
        self.schema = schema
        self.table = table
        self.equality = equality
        self.inequality = inequality
        self.include = include
        self.createStatement = createStatement
    }
}

/// A parameter of a planned statement, with the value the plan was compiled for and, in an actual plan, the one it
/// ran with.
public struct RelationalPlanParameter: Hashable, Sendable {
    public var name: String
    public var compiledValue: String?
    public var runtimeValue: String?
    /// Its type as the server writes it: "int", "nvarchar(40)".
    public var type: String?

    public init(name: String, compiledValue: String? = nil, runtimeValue: String? = nil, type: String? = nil) {
        self.name = name
        self.compiledValue = compiledValue
        self.runtimeValue = runtimeValue
        self.type = type
    }
}

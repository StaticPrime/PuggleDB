import Foundation

// MARK: A table's rows

/// What a table tab shows: a relation's rows, filtered by a WHERE clause and sorted by an ORDER BY, both typed as
/// SQL (the filter bar) or made by the visual query builder, a page at a time.
public struct PGTableQuery: Hashable, Sendable, Codable {
    public var relation: PGRelationRef
    /// The condition without the word WHERE ("status = 'shipped' AND total > 100"); empty for every row.
    public var whereClause: String
    /// Without the words ORDER BY ("created_at DESC, id"); empty for the server's order.
    public var orderBy: String
    /// The columns to show (names, quoted as needed), empty for all of them (`*`).
    public var columns: [String]

    public init(relation: PGRelationRef, whereClause: String = "", orderBy: String = "", columns: [String] = []) {
        self.relation = relation
        self.whereClause = whereClause
        self.orderBy = orderBy
        self.columns = columns
    }

    /// The SELECT for one page: `SELECT … FROM schema.table WHERE … ORDER BY … LIMIT n OFFSET m`. `identity` (the
    /// row identity columns, when editing) are selected too, so edited rows can be found again even when `columns`
    /// leaves them out, and sorted by after a sort that doesn't name them, so rows that tie on it don't move from page
    /// to page; without a sort there's no ORDER BY. A clause's own keywords typed with it (`WHERE status = 'a'`,
    /// `ORDER BY id`) are taken off, and a clause ending in a `--` comment ends its line, so the comment can't swallow
    /// what follows.
    public func pageSQL(offset: Int, limit: Int, identity: [String] = []) -> String {
        pageSQL(offset: offset, limit: limit, identity: identity, tieBreakers: identity)
    }

    /// The same, with the columns that follow a sort given apart from those read: a tab that can't change rows still
    /// breaks a sort's ties by the table's key (`tieBreakers`) without reading the key into the page (`identity` empty).
    public func pageSQL(offset: Int, limit: Int, identity: [String], tieBreakers: [String]) -> String {
        PGTableQuerySQL.page(self, offset: offset, limit: limit, identity: identity, tieBreakers: tieBreakers)
    }

    /// `SELECT count(*) FROM … WHERE …`.
    public var countSQL: String {
        PGTableQuerySQL.count(self)
    }

    /// The whole SELECT without paging, for exports, Query Code and "Open in Console".
    public var selectSQL: String {
        PGTableQuerySQL.select(self)
    }

    /// Why the WHERE or ORDER BY text can't be sent as it is (an unbalanced parenthesis or quote, a semicolon that
    /// would end the statement, a second statement), with its range in that text; nil when it may be sent (the
    /// server checks the rest). Typing never sends text with a problem.
    public func problems() -> (whereProblem: (String, NSRange)?, orderByProblem: (String, NSRange)?) {
        PGTableQuerySQL.problems(self)
    }
}

// MARK: The visual query builder

/// The visual query builder: the shared model (`RelationalQueryBuilder`), under the name PostgreSQL’s code knows. The
/// types are the same, and so is their JSON, so saved table filters read as before.
public typealias PGQueryBuilder = RelationalQueryBuilder
/// A group of conditions: `RelationalConditionGroup`.
public typealias PGConditionGroup = RelationalConditionGroup
/// A condition or a group: `RelationalConditionItem`.
public typealias PGConditionItem = RelationalConditionItem
/// The comparisons a condition makes: `RelationalConditionOperator`.
public typealias PGConditionOperator = RelationalConditionOperator
/// One condition: `RelationalCondition`.
public typealias PGCondition = RelationalCondition
/// A sort column: `RelationalSortColumn`.
public typealias PGSortColumn = RelationalSortColumn
/// A column to show: `RelationalSelectColumn`.
public typealias PGSelectColumn = RelationalSelectColumn

/// The builder’s SQL as PostgreSQL writes and reads it. Members without a PostgreSQL type in their signature have a
/// `postgres` prefix, so another kind’s code can’t pick up PostgreSQL’s quoting by accident.
extension PGQueryBuilder {
    /// The WHERE condition the enabled, complete rows make ("" for none, or when the section is switched off). Column
    /// names and values are quoted and typed with the columns' types when known: a value is a string literal, which
    /// takes the column's type without a cast, a number or true/false bare for a numeric or boolean column, an
    /// expression as written. Casts go where an operator needs one: text for LIKE and `~` on a column that isn't text,
    /// jsonb for json with `@>` and `?`, `'{"a":1}'::jsonb`, `ARRAY['a']` cast to the column's array type. Groups go
    /// in parentheses, a none group as `NOT (… OR …)`, a custom row as written (in parentheses when it holds an AND or
    /// OR of its own).
    public func whereClause(types: [String: PGType]) -> String {
        whereClause(types: PGColumnTypes(types))
    }

    /// The same, with the columns' types told apart scalar by scalar: of two columns whose names differ only in how an
    /// accent is written, each is written by its own type.
    public func whereClause(types: PGColumnTypes) -> String {
        isWhereEnabled ? PGConditionWriter(types: types).whereClause(root) : ""
    }

    /// The ORDER BY list ("" for none, or when the section is switched off): names quoted, DESC and NULLS FIRST/LAST
    /// as set, expressions as written.
    public func postgresOrderByClause() -> String {
        isSortEnabled ? PGConditionWriter(types: [:]).orderBy(sort) : ""
    }

    /// The columns to show as `PGTableQuery.columns` takes them: quoted as needed, each once (scalar by scalar, so two
    /// columns whose names differ only in how an accent is written are both shown), empty for all.
    public func postgresSelectColumns() -> [String] {
        var seen: Set<ScalarName> = []
        return columns.map(\.column).filter { !$0.isEmpty && seen.insert(ScalarName($0)).inserted }.map(PostgresSQL.quoteIdentifier)
    }

    /// The table query this builder makes for a relation: its WHERE (typed with `types`), ORDER BY and columns.
    public func tableQuery(for relation: PGRelationRef, types: [String: PGType] = [:]) -> PGTableQuery {
        tableQuery(for: relation, types: PGColumnTypes(types))
    }

    /// The same, with the columns' types told apart scalar by scalar.
    public func tableQuery(for relation: PGRelationRef, types: PGColumnTypes) -> PGTableQuery {
        PGTableQuery(relation: relation, whereClause: whereClause(types: types), orderBy: postgresOrderByClause(), columns: postgresSelectColumns())
    }

    /// The builder for this WHERE and ORDER BY text, keeping this builder's rows (their IDs, switched-off rows) where
    /// the text still says the same thing. Parts it can't read become custom rows.
    ///
    /// AND, OR and NOT nest as SQL nests them; parentheses make a group, NOT a none group. A row is a column compared
    /// with a value (`=`, `<>`, `<`, `<=`, `>`, `>=`, either way round), `[NOT] LIKE`/`ILIKE`, `~`/`~*`, `[NOT] IN`
    /// (…), `[NOT] BETWEEN`, `IS [NOT] NULL`, `IS TRUE`/`FALSE`, `@>` or `?`; `LIKE '%x%'`, `'x%'` and `'%x'` are
    /// contains, starts with and ends with. A row that writes the same SQL as before stays exactly as it was, a row
    /// that changed keeps the ID of the one it replaced, and rows that write nothing (switched off, incomplete, empty
    /// groups) stay among their neighbors; a section that's switched off stays as it is. Writing, then reading, gives
    /// the same builder.
    public func postgresReading(whereClause: String, orderBy: String) -> PGQueryBuilder {
        readingText(whereClause: whereClause, orderBy: orderBy)
    }

    /// A column (and a value from a cell, when one was dragged) dropped onto a condition: the condition takes the
    /// column, and the value when it has none yet. A custom row becomes "equals", and so does an operator the column's
    /// type can't take (`@>` and `?` but for JSON, arrays and ranges; IS TRUE but for booleans).
    public mutating func dropColumn(_ column: String, value: String?, type: PGType?, onto conditionID: UUID) {
        dropColumn(column, value: value, category: type.map { RelationalValueCategory(rawValue: $0.category.rawValue) ?? .other }, onto: conditionID)
    }
}

// MARK: Editing rows

/// Changes made in a table tab and not sent yet: the shared model (`RelationalRowChanges`, keyed by `ScalarName` as
/// PostgreSQL tells names apart), under the name PostgreSQL’s code knows.
public typealias PGRowChanges = RelationalRowChanges

extension PGRowChanges {
    /// The statements that make the changes, in order (deletes, updates, inserts), each with its parameters (text
    /// values, nil for NULL, cast to the columns' types in the SQL). Each UPDATE and DELETE must touch one row, which
    /// the caller checks with its tag. Throws when the table has no row identity and rows were changed or deleted.
    ///
    /// Casts leave out length and precision, so a value too long fails rather than being cut short. INSERT leaves out
    /// the columns left to their defaults, generated columns, and identity columns without a value (an identity
    /// GENERATED ALWAYS column given one adds OVERRIDING SYSTEM VALUE); with nothing left it's DEFAULT VALUES. INSERT
    /// and UPDATE end with `RETURNING *`, so the row comes back as the server stored it (generated keys, defaults,
    /// what triggers changed) to show in place of the edited one.
    public func statements(for table: PGTableDetails) throws -> [(sql: String, parameters: [String?])] {
        try PGRowChangeStatements(changes: self, table: table, literals: false).statements()
    }

    /// The same as SQL to read (literals in place of parameters), between `BEGIN;` and `COMMIT;` as they're sent, for
    /// "Preview SQL"; "" for no changes.
    public func previewSQL(for table: PGTableDetails) throws -> String {
        try PGRowChangeStatements(changes: self, table: table, literals: true).preview()
    }
}

// MARK: Copying rows

/// Rows as text for the pasteboard or a quick export: CSV, TSV, JSON, SQL INSERTs, Markdown or an HTML table.
public enum PGRowsText {
    public enum Format: String, Hashable, Sendable, CaseIterable {
        case csv, tsv, json, sqlInsert, markdown, html
    }

    /// The rows in `format`; `table` names the table in INSERTs (`schema.table`, "my_table" when nil). Values keep
    /// their exact text; JSON writes numbers and booleans as such, and json/jsonb columns as JSON.
    ///
    /// CSV follows RFC 4180 (CRLF between records, cells quoted when they must be, NULL empty and an empty string
    /// `""`); TSV quotes the same way with tabs and LF. JSON is an array of objects, indented, NULL as null. SQL is an
    /// INSERT a row, numbers and booleans bare. Markdown escapes pipes and writes line breaks as `<br>`, numbers
    /// aligned right; HTML escapes its text. Both write NULL as `NULL`. `includesHeader` is for CSV, TSV and HTML;
    /// a Markdown table always has its header.
    public static func text(columns: [PGColumn], rows: [PGRow], format: Format, table: PGRelationRef? = nil, includesHeader: Bool = true) -> String {
        PGRowsTextWriter.text(columns: columns, rows: rows, format: format, table: table, includesHeader: includesHeader)
    }
}

// MARK: Explain

/// A plan from `EXPLAIN (FORMAT JSON …)`, as a tree, with timings when it was ANALYZEd.
public struct PGExplainPlan: Hashable, Sendable {
    public var root: PGPlanNode
    public var planningTime: Double?
    public var executionTime: Double?
    /// The JSON as the server sent it.
    public var json: String
    /// With ANALYZE: the triggers that fired and how long they took (AFTER triggers run once the plan is done, so
    /// their time is in `executionTime` but in no node's).
    public var triggers: [PGPlanTrigger]
    /// With ANALYZE, when the plan was compiled: how long compiling took (also in `executionTime`).
    public var jit: PGPlanJIT?

    public init(root: PGPlanNode, planningTime: Double? = nil, executionTime: Double? = nil, json: String = "", triggers: [PGPlanTrigger] = [],
                jit: PGPlanJIT? = nil) {
        self.root = root
        self.planningTime = planningTime
        self.executionTime = executionTime
        self.json = json
        self.triggers = triggers
        self.jit = jit
    }

    /// Reads `EXPLAIN (FORMAT JSON)` output (one row, one column).
    public static func parse(json: String) throws -> PGExplainPlan {
        try PGExplainReader.parse(json: json)
    }

    /// The EXPLAIN statement for `statement`: `EXPLAIN (FORMAT JSON, ANALYZE, BUFFERS, VERBOSE) …`, the statement's
    /// final semicolon and any comment after its last word left out. ANALYZE runs the statement; for one that changes
    /// data, the caller wraps it in a transaction it rolls back. BUFFERS goes only with ANALYZE, which every version
    /// takes.
    public static func explainSQL(for statement: String, analyze: Bool, buffers: Bool = true, verbose: Bool = false) -> String {
        PGExplainReader.explainSQL(for: statement, analyze: analyze, buffers: buffers, verbose: verbose)
    }

    /// Every node, depth first.
    public var nodes: [PGPlanNode] {
        var nodes: [PGPlanNode] = []
        func visit(_ node: PGPlanNode) {
            nodes.append(node)
            node.children.forEach(visit)
        }
        visit(root)
        return nodes
    }
}

public struct PGPlanNode: Hashable, Sendable, Identifiable {
    public var id: UUID
    /// "Seq Scan", "Index Scan", "Hash Join", "Sort", "Aggregate"…, as text plans name them: "Parallel Seq Scan",
    /// "HashAggregate", "Hash Left Join", "Finalize GroupAggregate", "Update".
    public var nodeType: String
    /// "orders" for scans.
    public var relation: String?
    public var alias: String?
    public var index: String?
    /// Join, scan and sort details as label–value pairs ("Filter": "(total > 100)", "Sort Key": "created_at"): the
    /// conditions and rows they removed, sort and hash details, memory and disk, workers (and each worker's time with
    /// VERBOSE), blocks beyond the shared hits and reads, the output columns with VERBOSE.
    public var details: [(String, String)]
    public var startupCost: Double
    public var totalCost: Double
    public var planRows: Double
    public var planWidth: Int
    /// With ANALYZE: per loop.
    public var actualStartupTime: Double?
    public var actualTotalTime: Double?
    public var actualRows: Double?
    public var loops: Double?
    /// Time spent in this node alone, in ms, with ANALYZE: its total (a loop's time by its loops, shared by the
    /// processes running it under a Gather) minus its children's. A CTE's plan runs as its CTE Scans read it, so its
    /// time comes off those scans rather than off the node it hangs from.
    public var exclusiveTime: Double?
    public var sharedHitBlocks: Int?
    public var sharedReadBlocks: Int?
    public var children: [PGPlanNode]
    /// How it hangs from its parent: "Outer", "Inner", "Member", "Subquery", "InitPlan", "SubPlan".
    public var parentRelationship: String?
    /// An InitPlan's, SubPlan's or CTE's name: "InitPlan 1", "SubPlan 2", "CTE recent".
    public var subplanName: String?
    /// The CTE a CTE Scan reads.
    var cteName: String?
    /// How many processes run the node at once: the workers and the leader under a Gather.
    var processes: Double = 1

    public init(id: UUID = UUID(), nodeType: String, relation: String? = nil, alias: String? = nil, index: String? = nil, details: [(String, String)] = [],
                startupCost: Double = 0, totalCost: Double = 0, planRows: Double = 0, planWidth: Int = 0, actualStartupTime: Double? = nil,
                actualTotalTime: Double? = nil, actualRows: Double? = nil, loops: Double? = nil, exclusiveTime: Double? = nil,
                sharedHitBlocks: Int? = nil, sharedReadBlocks: Int? = nil, children: [PGPlanNode] = []) {
        self.id = id
        self.nodeType = nodeType
        self.relation = relation
        self.alias = alias
        self.index = index
        self.details = details
        self.startupCost = startupCost
        self.totalCost = totalCost
        self.planRows = planRows
        self.planWidth = planWidth
        self.actualStartupTime = actualStartupTime
        self.actualTotalTime = actualTotalTime
        self.actualRows = actualRows
        self.loops = loops
        self.exclusiveTime = exclusiveTime
        self.sharedHitBlocks = sharedHitBlocks
        self.sharedReadBlocks = sharedReadBlocks
        self.children = children
    }

    public static func == (lhs: PGPlanNode, rhs: PGPlanNode) -> Bool {
        lhs.id == rhs.id && lhs.nodeType == rhs.nodeType && lhs.totalCost == rhs.totalCost && lhs.children == rhs.children
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    /// A scan of a whole table (Seq Scan), worth an index.
    public var isFullScan: Bool { nodeType == "Seq Scan" || nodeType == "Parallel Seq Scan" }
}

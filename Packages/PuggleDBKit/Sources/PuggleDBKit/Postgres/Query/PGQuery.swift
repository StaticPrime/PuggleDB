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
    /// leaves them out. A clause's own keywords typed with it (`WHERE status = 'a'`, `ORDER BY id`) are taken off,
    /// and a clause ending in a `--` comment ends its line, so the comment can't swallow what follows.
    public func pageSQL(offset: Int, limit: Int, identity: [String] = []) -> String {
        PGTableQuerySQL.page(self, offset: offset, limit: limit, identity: identity)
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

/// The visual query builder for SQL tables: conditions in nested AND/OR groups that write the WHERE clause, sort
/// columns that write the ORDER BY, and columns to show. Reading the filter bar's text back keeps the rows that didn't
/// change, so the two follow each other live, as MongoDB's builder does; whatever it has no condition for is kept as
/// a custom row, as written.
public struct PGQueryBuilder: Hashable, Sendable, Codable {
    public var root: PGConditionGroup
    public var sort: [PGSortColumn]
    public var columns: [PGSelectColumn]
    public var isWhereEnabled: Bool
    public var isSortEnabled: Bool

    public init(root: PGConditionGroup = PGConditionGroup(), sort: [PGSortColumn] = [], columns: [PGSelectColumn] = [],
                isWhereEnabled: Bool = true, isSortEnabled: Bool = true) {
        self.root = root
        self.sort = sort
        self.columns = columns
        self.isWhereEnabled = isWhereEnabled
        self.isSortEnabled = isSortEnabled
    }

    public var isEmpty: Bool { root.items.isEmpty && sort.isEmpty && columns.isEmpty }

    /// The WHERE condition the enabled, complete rows make ("" for none, or when the section is switched off). Column
    /// names and values are quoted and typed with the columns' types when known: a value is a string literal, which
    /// takes the column's type without a cast, a number or true/false bare for a numeric or boolean column, an
    /// expression as written. Casts go where an operator needs one: text for LIKE and `~` on a column that isn't text,
    /// jsonb for json with `@>` and `?`, `'{"a":1}'::jsonb`, `ARRAY['a']` cast to the column's array type. Groups go
    /// in parentheses, a none group as `NOT (… OR …)`, a custom row as written (in parentheses when it holds an AND or
    /// OR of its own).
    public func whereClause(types: [String: PGType] = [:]) -> String {
        isWhereEnabled ? PGConditionWriter(types: types).whereClause(root) : ""
    }

    /// The ORDER BY list ("" for none, or when the section is switched off): names quoted, DESC and NULLS FIRST/LAST
    /// as set, expressions as written.
    public var orderByClause: String {
        isSortEnabled ? PGConditionWriter(types: [:]).orderBy(sort) : ""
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
    public func reading(whereClause: String, orderBy: String) -> PGQueryBuilder {
        readingText(whereClause: whereClause, orderBy: orderBy)
    }

    public func group(_ id: UUID) -> PGConditionGroup? {
        root.group(id)
    }

    public func condition(_ id: UUID) -> PGCondition? {
        root.condition(id)
    }

    /// Adds a condition to a group (the root by default), at the end or at `index`.
    public mutating func add(_ condition: PGCondition, to groupID: UUID? = nil, at index: Int? = nil) {
        insert(.condition(condition), into: groupID, at: index)
    }

    /// Adds an empty group matching `match`, holding `conditions`.
    public mutating func addGroup(_ match: PGConditionGroup.Match, to groupID: UUID? = nil, at index: Int? = nil, conditions: [PGCondition] = []) {
        insert(.group(PGConditionGroup(match: match, items: conditions.map(PGConditionItem.condition))), into: groupID, at: index)
    }

    public mutating func remove(_ id: UUID) {
        _ = root.removeItem(id)
    }

    /// Moves a condition or group (by drag and drop) into a group, at an index.
    public mutating func move(_ id: UUID, to groupID: UUID, at index: Int) {
        moveItem(id, to: groupID, at: index)
    }

    public mutating func updateCondition(_ id: UUID, _ change: (inout PGCondition) -> Void) {
        root.updateCondition(id, change)
    }

    public mutating func updateGroup(_ id: UUID, _ change: (inout PGConditionGroup) -> Void) {
        root.updateGroup(id, change)
    }

    /// A column (and a value from a cell, when one was dragged) dropped onto a condition: the condition takes the
    /// column, and the value when it has none yet. A custom row becomes "equals", and so does an operator the column's
    /// type can't take (`@>` and `?` but for JSON, arrays and ranges; IS TRUE but for booleans).
    public mutating func dropColumn(_ column: String, value: String?, type: PGType?, onto conditionID: UUID) {
        drop(column: column, value: value, type: type, onto: conditionID)
    }

    /// Sorts by a column (dropped on the sort area), replacing an earlier sort on it (moved to `index` when one is
    /// given).
    public mutating func sortBy(_ column: String, ascending: Bool, at index: Int? = nil) {
        sort(by: column, ascending: ascending, at: index)
    }

    /// Changes one sort column in place (its column, direction or NULLs), found by its ID, so two rows on the same
    /// column (or on none yet) are told apart.
    public mutating func updateSort(_ id: UUID, _ change: (inout PGSortColumn) -> Void) {
        guard let index = sort.firstIndex(where: { $0.id == id }) else { return }
        change(&sort[index])
    }

    /// Changes one of the columns to show in place, found by its ID.
    public mutating func updateColumn(_ id: UUID, _ change: (inout PGSelectColumn) -> Void) {
        guard let index = columns.firstIndex(where: { $0.id == id }) else { return }
        change(&columns[index])
    }

    /// Removes every condition, sort and column, and switches both sections back on.
    public mutating func clear() {
        root = PGConditionGroup(id: root.id)
        sort = []
        columns = []
        isWhereEnabled = true
        isSortEnabled = true
    }
}

public struct PGConditionGroup: Hashable, Sendable, Codable, Identifiable {
    public enum Match: String, Hashable, Sendable, Codable, CaseIterable {
        /// AND
        case all
        /// OR
        case any
        /// NOT (… OR …)
        case none
    }

    public var id: UUID
    public var match: Match
    public var items: [PGConditionItem]
    public var isEnabled: Bool

    public init(id: UUID = UUID(), match: Match = .all, items: [PGConditionItem] = [], isEnabled: Bool = true) {
        self.id = id
        self.match = match
        self.items = items
        self.isEnabled = isEnabled
    }
}

public enum PGConditionItem: Hashable, Sendable, Codable, Identifiable {
    case condition(PGCondition)
    case group(PGConditionGroup)

    public var id: UUID {
        switch self {
        case .condition(let condition): condition.id
        case .group(let group): group.id
        }
    }
}

/// The comparisons a condition makes.
public enum PGConditionOperator: String, Hashable, Sendable, Codable, CaseIterable {
    case equals = "="
    case notEquals = "<>"
    case less = "<"
    case lessOrEqual = "<="
    case greater = ">"
    case greaterOrEqual = ">="
    case like = "LIKE"
    case notLike = "NOT LIKE"
    case iLike = "ILIKE"
    case notILike = "NOT ILIKE"
    /// Contains, starts with, ends with: LIKE with the value escaped and wrapped in `%`.
    case contains
    case startsWith
    case endsWith
    /// `~` and `~*`.
    case matchesRegex = "~"
    case matchesRegexIgnoringCase = "~*"
    case isIn = "IN"
    case notIn = "NOT IN"
    case between = "BETWEEN"
    case notBetween = "NOT BETWEEN"
    case isNull = "IS NULL"
    case isNotNull = "IS NOT NULL"
    case isTrue = "IS TRUE"
    case isFalse = "IS FALSE"
    /// jsonb and arrays: `@>`.
    case containsValue = "@>"
    /// jsonb: `?` (has this key).
    case hasKey = "?"
    /// Written as typed, from the filter bar: `value` holds the SQL.
    case custom

    /// How many values it takes: 0 (IS NULL), 1, 2 (BETWEEN) or any number (IN).
    public var valueCount: Int? {
        switch self {
        case .isNull, .isNotNull, .isTrue, .isFalse: 0
        case .between, .notBetween: 2
        case .isIn, .notIn: nil
        default: 1
        }
    }
}

/// One condition: a column, an operator and its values (as text; quoted and cast when written out).
public struct PGCondition: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    public var column: String
    public var op: PGConditionOperator
    /// The values as typed: one, two for BETWEEN, any number for IN. For `.custom`, the SQL in `values[0]`.
    public var values: [String]
    /// A value is an expression, written without quotes (`now() - interval '7 days'`), not a literal.
    public var valuesAreExpressions: Bool
    public var isEnabled: Bool

    public init(id: UUID = UUID(), column: String = "", op: PGConditionOperator = .equals, values: [String] = [], valuesAreExpressions: Bool = false,
                isEnabled: Bool = true) {
        self.id = id
        self.column = column
        self.op = op
        self.values = values
        self.valuesAreExpressions = valuesAreExpressions
        self.isEnabled = isEnabled
    }

    /// Ready to be written: a column, and as many values as the operator takes (expressions not blank); a custom row
    /// needs only its SQL.
    public var isComplete: Bool {
        isCompleteForWriting
    }
}

public struct PGSortColumn: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    /// A column's name, or with `isExpression` the SQL to sort by.
    public var column: String
    public var ascending: Bool
    /// NULLS FIRST / NULLS LAST, nil for the default.
    public var nullsFirst: Bool?
    /// Written as typed, from the filter bar: `column` holds an expression (`lower(name)`, `2`), the way a custom
    /// condition holds its SQL.
    public var isExpression: Bool

    public init(id: UUID = UUID(), column: String, ascending: Bool = true, nullsFirst: Bool? = nil, isExpression: Bool = false) {
        self.id = id
        self.column = column
        self.ascending = ascending
        self.nullsFirst = nullsFirst
        self.isExpression = isExpression
    }

    private enum CodingKeys: String, CodingKey {
        case id, column, ascending, nullsFirst, isExpression
    }

    /// Sorts saved before `isExpression` existed read as columns.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        column = try container.decode(String.self, forKey: .column)
        ascending = try container.decodeIfPresent(Bool.self, forKey: .ascending) ?? true
        nullsFirst = try container.decodeIfPresent(Bool.self, forKey: .nullsFirst)
        isExpression = try container.decodeIfPresent(Bool.self, forKey: .isExpression) ?? false
    }
}

public struct PGSelectColumn: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    public var column: String

    public init(id: UUID = UUID(), column: String) {
        self.id = id
        self.column = column
    }
}

// MARK: Editing rows

/// Changes made in a table tab and not sent yet: edited cells, new rows, deleted rows. Sent together, in one
/// transaction, as UPDATE, INSERT and DELETE statements that find rows by `rowIdentity`.
public struct PGRowChanges: Hashable, Sendable {
    /// A row as it was read: its identity columns' values, to find it with.
    public struct RowKey: Hashable, Sendable {
        public var values: [String: String?]

        public init(values: [String: String?]) {
            self.values = values
        }
    }

    public var updates: [RowKey: [String: String?]]
    public var inserts: [[String: String?]]
    /// Columns of new rows left to their defaults (not written in the INSERT).
    public var insertDefaults: [Set<String>]
    public var deletes: Set<RowKey>

    public init(updates: [RowKey: [String: String?]] = [:], inserts: [[String: String?]] = [], insertDefaults: [Set<String>] = [], deletes: Set<RowKey> = []) {
        self.updates = updates
        self.inserts = inserts
        self.insertDefaults = insertDefaults
        self.deletes = deletes
    }

    public var isEmpty: Bool { updates.isEmpty && inserts.isEmpty && deletes.isEmpty }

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

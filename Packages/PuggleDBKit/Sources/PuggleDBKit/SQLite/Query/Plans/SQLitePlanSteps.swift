import Foundation

/// A step of SQLite's plan read from its words (EXPLAIN QUERY PLAN's `detail`): what kind of work it is, and the table,
/// index and condition it names.
///
/// SQLite's words for a loop are "SCAN t", "SCAN t USING [COVERING] INDEX i", "SEARCH t USING [COVERING] INDEX i
/// (a=? AND b>?)", "SEARCH t USING INTEGER PRIMARY KEY (rowid=?)", "SEARCH t USING PRIMARY KEY (a=?)" (a WITHOUT ROWID
/// table), "SEARCH t USING AUTOMATIC [PARTIAL] COVERING INDEX (b=?)" and "SCAN t VIRTUAL TABLE INDEX 1:…", where `t` is
/// the table's alias when it has one, and " EXISTS" or " LEFT-JOIN" may follow. Other steps are temporary b-trees ("USE
/// TEMP B-TREE FOR ORDER BY"), subqueries ("CORRELATED SCALAR SUBQUERY 2"), co-routines and materialized views
/// ("CO-ROUTINE v", "MATERIALIZE (subquery-1)"), compound queries ("COMPOUND QUERY", "LEFT-MOST SUBQUERY", "UNION ALL",
/// "UNION USING TEMP B-TREE", "MERGE (UNION)"), constant rows, OR terms by several indexes ("MULTI-INDEX OR", "INDEX 1"),
/// Bloom filters, IN operators, recursive queries ("SETUP", "RECURSIVE STEP") and right joins.
struct SQLitePlanStep: Hashable, Sendable {
    /// The kind of work, as the plan's icon key (`RelationalPlanNode.symbol`).
    enum Kind: String, Hashable, Sendable, CaseIterable {
        case queryPlan, tableScan, indexScan, coveringIndexScan, indexSearch, coveringIndexSearch, rowidSearch, primaryKeySearch, automaticIndex
        case virtualTable, constantRow, valuesScan, subqueryScan, sort, groupBy, distinct, temporaryBTree, subquery, correlatedSubquery
        case coroutine, materialize, compound, multiIndexOr, bloomFilter, inOperator, recursive, rightJoin, step
    }

    var kind: Kind
    /// The table (or alias, subquery or view) it reads, as SQLite names it.
    var object: String?
    /// The index it uses, as SQLite names it.
    var index: String?
    /// What it looks up, as SQLite writes it: "(customer_id=? AND placed>?)".
    var condition: String?
    /// A subquery's, co-routine's or materialized view's name: "(subquery-1)", "recent", "2".
    var subplan: String?
    /// " LEFT-JOIN" closed its words: the table is the right side of a LEFT JOIN.
    var isLeftJoin = false
    /// " EXISTS" followed its table: the loop reads a WHERE EXISTS turned into a join.
    var isExists = false

    /// The step SQLite's words describe.
    init(_ detail: String) {
        var text = detail.trimmingCharacters(in: .whitespaces)
        kind = .step
        if text.hasSuffix(" LEFT-JOIN") {
            isLeftJoin = true
            text = String(text.dropLast(" LEFT-JOIN".count))
        }
        if text.hasPrefix("SCAN ") || text.hasPrefix("SEARCH ") {
            readLoop(text)
            return
        }
        if text.hasPrefix("USE TEMP B-TREE FOR ") {
            let usage = String(text.dropFirst("USE TEMP B-TREE FOR ".count))
            if usage.hasSuffix("ORDER BY") || usage.hasSuffix("(ORDER BY)") {
                kind = .sort
            } else if usage == "GROUP BY" {
                kind = .groupBy
            } else if usage.hasSuffix("DISTINCT") || usage.hasSuffix("(DISTINCT)") {
                kind = .distinct
            } else {
                kind = .temporaryBTree
            }
            return
        }
        for (prefix, kind) in [("CORRELATED SCALAR SUBQUERY ", Kind.correlatedSubquery), ("CORRELATED LIST SUBQUERY ", .correlatedSubquery),
                               ("SCALAR SUBQUERY ", .subquery), ("LIST SUBQUERY ", .subquery), ("REUSE LIST SUBQUERY ", .subquery),
                               ("REUSE SUBQUERY ", .subquery), ("CO-ROUTINE ", .coroutine), ("MATERIALIZE ", .materialize)] where text.hasPrefix(prefix) {
            self.kind = kind
            subplan = String(text.dropFirst(prefix.count))
            return
        }
        if text == "COMPOUND QUERY" || text == "LEFT-MOST SUBQUERY" || text == "UNION ALL" || text == "LEFT" || text == "RIGHT" || text.hasPrefix("MERGE (")
            || (text.hasSuffix(" USING TEMP B-TREE") && ["UNION", "INTERSECT", "EXCEPT"].contains(where: { text.hasPrefix($0 + " ") })) {
            kind = .compound
        } else if text == "MULTI-INDEX OR" || (text.hasPrefix("INDEX ") && Int(text.dropFirst("INDEX ".count)) != nil) {
            kind = .multiIndexOr
        } else if text.hasPrefix("BLOOM FILTER ON ") {
            kind = .bloomFilter
            let rest = text.dropFirst("BLOOM FILTER ON ".count)
            let (name, tail) = Self.name(rest)
            object = name
            condition = tail.isEmpty ? nil : tail
        } else if text == "CREATE BLOOM FILTER" {
            kind = .bloomFilter
        } else if text.hasSuffix(" FOR IN-OPERATOR") {
            kind = .inOperator
            if text.hasPrefix("USING INDEX ") {
                index = String(text.dropFirst("USING INDEX ".count).dropLast(" FOR IN-OPERATOR".count))
            } else if text.hasPrefix("USING ROWID SEARCH ON TABLE ") {
                object = String(text.dropFirst("USING ROWID SEARCH ON TABLE ".count).dropLast(" FOR IN-OPERATOR".count))
            }
        } else if text == "SETUP" || text == "RECURSIVE STEP" {
            kind = .recursive
        } else if text.hasPrefix("RIGHT-JOIN ") {
            kind = .rightJoin
            object = String(text.dropFirst("RIGHT-JOIN ".count))
        } else if text.hasPrefix("CREATE AUTOMATIC INDEX ON ") {
            kind = .automaticIndex
            let rest = text.dropFirst("CREATE AUTOMATIC INDEX ON ".count)
            if let open = rest.firstIndex(of: "(") {
                object = String(rest[..<open])
                condition = String(rest[open...])
            } else {
                object = String(rest)
            }
        }
    }

    /// Reads a loop: "SCAN t …" or "SEARCH t …".
    private mutating func readLoop(_ text: String) {
        let isSearch = text.hasPrefix("SEARCH ")
        let rest = text.dropFirst(isSearch ? "SEARCH ".count : "SCAN ".count)
        if !isSearch, rest == "CONSTANT ROW" || (rest.hasSuffix(" CONSTANT ROWS") && Int(rest.dropLast(" CONSTANT ROWS".count)) != nil) {
            kind = .constantRow
            return
        }
        if !isSearch, rest.hasSuffix("-ROW VALUES CLAUSE") {
            kind = .valuesScan
            return
        }
        var (name, tail) = Self.name(rest)
        object = name
        if tail.hasPrefix("EXISTS") {
            isExists = true
            tail = String(tail.dropFirst("EXISTS".count)).trimmingCharacters(in: .whitespaces)
        }
        if tail.hasPrefix("VIRTUAL TABLE INDEX ") {
            kind = .virtualTable
            condition = String(tail.dropFirst("VIRTUAL TABLE INDEX ".count))
            return
        }
        guard tail.hasPrefix("USING ") else {
            kind = name.hasPrefix("(") ? .subqueryScan : .tableScan
            return
        }
        var using = String(tail.dropFirst("USING ".count))
        if let open = using.range(of: " (", options: .backwards), using.hasSuffix(")") {
            condition = String(using[using.index(after: open.lowerBound)...])
            using = String(using[..<open.lowerBound])
        } else if using.hasPrefix("INTEGER PRIMARY KEY ("), let open = using.firstIndex(of: "(") {
            condition = String(using[open...])
            using = "INTEGER PRIMARY KEY"
        }
        if using.hasPrefix("AUTOMATIC ") {
            kind = .automaticIndex
            index = "automatic index"
        } else if using.hasPrefix("COVERING INDEX ") {
            kind = isSearch ? .coveringIndexSearch : .coveringIndexScan
            index = String(using.dropFirst("COVERING INDEX ".count))
        } else if using.hasPrefix("INDEX ") {
            kind = isSearch ? .indexSearch : .indexScan
            index = String(using.dropFirst("INDEX ".count))
        } else if using == "INTEGER PRIMARY KEY" {
            kind = .rowidSearch
        } else if using == "PRIMARY KEY" {
            kind = .primaryKeySearch
            index = "PRIMARY KEY"
        } else {
            kind = isSearch ? .indexSearch : .indexScan
        }
    }

    /// A name at the start of SQLite's words, and what follows it: a plain name, a quoted one, "schema.name", or a
    /// subquery's "(subquery-1)".
    private static func name(_ text: Substring) -> (String, String) {
        if text.hasPrefix("("), let close = text.firstIndex(of: ")") {
            return (String(text[...close]), String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces))
        }
        // SQLite writes names as they are, spaces included, so the words that may follow mark where a name ends.
        for marker in [" EXISTS", " USING ", " VIRTUAL TABLE INDEX ", " ("] {
            if let range = text.range(of: marker) {
                return (String(text[..<range.lowerBound]), String(text[range.lowerBound...]).trimmingCharacters(in: .whitespaces))
            }
        }
        return (String(text), "")
    }

    // MARK: Words

    /// Whether the step is a loop over a table or an index: the steps SQLite counts loops and rows for.
    var isLoop: Bool {
        switch kind {
        case .tableScan, .indexScan, .coveringIndexScan, .indexSearch, .coveringIndexSearch, .rowidSearch, .primaryKeySearch, .automaticIndex,
             .virtualTable, .subqueryScan, .constantRow, .valuesScan:
            true
        default:
            false
        }
    }

    /// A step that reads every row of a table, or of an index, by the names the shared plan views flag.
    var physicalOperation: String? {
        switch kind {
        case .tableScan: "Table Scan"
        case .indexScan, .coveringIndexScan: "Index Scan"
        default: nil
        }
    }

    /// The kind of work in a few words, for the plan's details.
    var kindName: String {
        Self.names[kind] ?? "Step"
    }

    static let names: [Kind: String] = [
        .queryPlan: "Query plan", .tableScan: "Full table scan", .indexScan: "Full index scan", .coveringIndexScan: "Full covering index scan",
        .indexSearch: "Index search", .coveringIndexSearch: "Covering index search", .rowidSearch: "Rowid search",
        .primaryKeySearch: "Primary key search", .automaticIndex: "Automatic index", .virtualTable: "Virtual table", .constantRow: "Constant row",
        .valuesScan: "VALUES rows", .subqueryScan: "Subquery scan", .sort: "Temporary b-tree for ORDER BY",
        .groupBy: "Temporary b-tree for GROUP BY", .distinct: "Temporary b-tree for DISTINCT", .temporaryBTree: "Temporary b-tree",
        .subquery: "Subquery", .correlatedSubquery: "Correlated subquery", .coroutine: "Co-routine", .materialize: "Materialized view",
        .compound: "Compound query", .multiIndexOr: "OR by several indexes", .bloomFilter: "Bloom filter", .inOperator: "IN operator",
        .recursive: "Recursive query", .rightJoin: "Right join", .step: "Step",
    ]

    /// What each kind of step does, in a sentence, by its icon key.
    static let descriptions: [String: String] = [
        Kind.queryPlan.rawValue: "The statement’s plan: the steps under it run in order, each loop inside the one listed before it.",
        Kind.tableScan.rawValue: "Reads every row of the table, in rowid order (or key order for a WITHOUT ROWID table).",
        Kind.indexScan.rawValue: "Reads every entry of an index, in its order, and looks up each row in the table.",
        Kind.coveringIndexScan.rawValue: "Reads every entry of an index that holds every column the statement needs, so the table itself isn’t read.",
        Kind.indexSearch.rawValue: "Looks up the rows that match the condition in an index, then reads each of them from the table.",
        Kind.coveringIndexSearch.rawValue: "Looks up the rows that match the condition in an index that holds every column the statement needs, so the "
            + "table itself isn’t read.",
        Kind.rowidSearch.rawValue: "Looks up rows by their rowid (the table’s INTEGER PRIMARY KEY), the fastest way to find a row.",
        Kind.primaryKeySearch.rawValue: "Looks up rows of a WITHOUT ROWID table by its primary key, which is how the table is stored.",
        Kind.automaticIndex.rawValue: "Builds a temporary index for this statement alone, then searches it: SQLite expected that to be faster "
            + "than reading the table again for each row. A lasting index on these columns spares building it each time.",
        Kind.virtualTable.rawValue: "Reads a virtual table (full-text search, an R*Tree, a table-valued function) through the module that "
            + "implements it, with the index plan it chose.",
        Kind.constantRow.rawValue: "Gives rows written in the statement itself, without reading a table.",
        Kind.valuesScan.rawValue: "Reads the rows of a VALUES clause.",
        Kind.subqueryScan.rawValue: "Reads the rows a subquery, view or common table expression gives.",
        Kind.sort.rawValue: "Sorts rows in a temporary b-tree for an ORDER BY no index gives them in.",
        Kind.groupBy.rawValue: "Groups rows in a temporary b-tree, for a GROUP BY no index gives them in order for.",
        Kind.distinct.rawValue: "Removes repeated rows with a temporary b-tree, for DISTINCT.",
        Kind.temporaryBTree.rawValue: "Keeps rows in a temporary b-tree while the statement runs.",
        Kind.subquery.rawValue: "Runs a subquery once and keeps its result for the statement.",
        Kind.correlatedSubquery.rawValue: "Runs a subquery again for each row of the query around it, since it refers to that row.",
        Kind.coroutine.rawValue: "Runs a subquery or view side by side with the query that reads it, handing over a row at a time.",
        Kind.materialize.rawValue: "Runs a subquery or view once and keeps its rows in a temporary table that the statement reads.",
        Kind.compound.rawValue: "Combines the rows of several SELECTs (UNION, UNION ALL, INTERSECT or EXCEPT).",
        Kind.multiIndexOr.rawValue: "Finds rows for each term of an OR with its own index, then joins the rowids found.",
        Kind.bloomFilter.rawValue: "Builds a Bloom filter that quickly rules out rows with no match in a join, before they’re looked up.",
        Kind.inOperator.rawValue: "Steps through the values of an IN list or subquery to look up each one.",
        Kind.recursive.rawValue: "Runs a recursive common table expression: its first SELECT, then its recursive one until no rows are left.",
        Kind.rightJoin.rawValue: "Finds the rows of the right side of a RIGHT or FULL JOIN that matched nothing, after the join.",
        Kind.step.rawValue: "A step of the plan, as SQLite names it.",
    ]
}

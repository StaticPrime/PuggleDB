import Foundation

/// MySQL’s plan steps in one vocabulary for every form of plan: the tree that `EXPLAIN FORMAT=TREE` and `EXPLAIN ANALYZE`
/// print (and the version-2 JSON’s `operation` text) read into an operation, the table and index it uses and its
/// details; the icon key each operation has; what each does, in a sentence; and the warnings a step earns.
enum MySQLPlanSteps {
    /// A step as its words say it: “Index lookup on o using idx_customer (customer_id=c.id)” is the operation “Index
    /// lookup” on the object `o` using the index `idx_customer`, with the lookup as a detail.
    struct Step: Hashable {
        /// The operation’s name: “Table scan”, “Nested loop inner join”, “Filter”.
        var operation: String
        /// The table it reads, as the plan names it (its alias when it has one).
        var object: String?
        /// The index it uses.
        var index: String?
        /// What else its words say, each named: (“Condition”, “(t.a > 5)”), (“Lookup”, “customer_id=c.id”).
        var details: [(name: String, value: String)]

        static func == (lhs: Step, rhs: Step) -> Bool {
            lhs.operation == rhs.operation && lhs.object == rhs.object && lhs.index == rhs.index
                && lhs.details.map(\.name) == rhs.details.map(\.name) && lhs.details.map(\.value) == rhs.details.map(\.value)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(operation)
            hasher.combine(object)
            hasher.combine(index)
        }
    }

    // MARK: Reading a step’s words

    /// The labels of steps written “Label: details”, by the label’s first word, and what their details are called.
    private static let labels: [(prefix: String, detail: String)] = [
        ("filter", "Condition"), ("sort", "Sort keys"), ("limit", "Limit"), ("aggregate", "Functions"), ("group aggregate", "Functions"),
        ("window", "Functions"), ("remove duplicates from input grouped", "Keys"),
    ]

    /// A step read from its words.
    static func step(_ description: String) -> Step {
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        // Select #2 (subquery in condition; run only once)
        if lower.hasPrefix("select #") {
            let (head, inside) = splitTrailingParentheses(text)
            return Step(operation: head, details: inside.map { [("Runs as", $0)] } ?? [])
        }
        let parenthesis = text.firstIndex(of: "(") ?? text.endIndex
        let head = text[..<parenthesis]
        let colon = head.range(of: ": ")
        let on = head.range(of: " on ")
        if let colon, on == nil || colon.lowerBound < on!.lowerBound {
            let label = String(text[..<colon.lowerBound])
            let rest = String(text[colon.upperBound...]).trimmingCharacters(in: .whitespaces)
            if let known = labels.first(where: { label.lowercased().hasPrefix($0.prefix) }) {
                return Step(operation: label, details: rest.isEmpty ? [] : [(known.detail, rest)])
            }
        }
        if !lower.hasPrefix("remove duplicate"), let on, head[..<on.lowerBound].allSatisfy({ $0 != ":" }) {
            return access(String(text[..<on.lowerBound]), rest: String(text[on.upperBound...]))
        }
        // Inner hash join (t2.a = t1.a), Hash antijoin (…), Hash semijoin (…)
        if lower.contains("hash join") || lower.hasPrefix("hash antijoin") || lower.hasPrefix("hash semijoin") {
            let (operation, inside) = splitTrailingParentheses(text)
            return Step(operation: operation, details: inside.map { [("Condition", $0)] } ?? [])
        }
        for prefix in ["Materialize recursive CTE ", "Materialize union CTE ", "Materialize CTE "] where text.hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count))
            let (name, inside) = splitTrailingParentheses(rest)
            return Step(operation: String(prefix.dropLast()), object: name, details: inside.map { [("Details", $0)] } ?? [])
        }
        for (prefix, operation) in [("Update ", "Update"), ("Delete from ", "Delete"), ("Insert into ", "Insert"), ("Constant row from ", "Constant row")]
        where text.hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count))
            let (name, inside) = splitTrailingParentheses(rest)
            return Step(operation: operation, object: name, details: inside.map { [("Details", $0)] } ?? [])
        }
        let (operation, inside) = splitTrailingParentheses(text)
        if let inside {
            let name = operation.lowercased().hasPrefix("zero") ? "Reason" : "Details"
            return Step(operation: operation, details: [(name, inside)])
        }
        return Step(operation: text, details: [])
    }

    /// `<operation> on <table> [using <index>] [(<lookup>) | over (<ranges>)] [, with index condition: <condition>]`.
    private static func access(_ operation: String, rest: String) -> Step {
        var details: [(name: String, value: String)] = []
        var rest = rest
        if let range = rest.range(of: ", with index condition: ") {
            details.append(("Index condition", String(rest[range.upperBound...])))
            rest = String(rest[..<range.lowerBound])
        }
        var object = rest
        var index: String?
        if let using = rest.range(of: " using ") {
            object = String(rest[..<using.lowerBound])
            var tail = Substring(rest[using.upperBound...])
            // An index merge names its indexes in parentheses: union(idx_a,idx_b).
            let merged = ["union(", "intersect(", "sort_union("].first { tail.lowercased().hasPrefix($0) }
            if merged != nil, let close = matchingParenthesis(in: tail, from: tail.firstIndex(of: "(")!) {
                index = String(tail[...close])
                tail = tail[tail.index(after: close)...]
            } else {
                let end = [tail.range(of: " (")?.lowerBound, tail.range(of: " over ")?.lowerBound].compactMap { $0 }.min() ?? tail.endIndex
                index = String(tail[..<end])
                tail = tail[end...]
            }
            appendTail(String(tail), to: &details)
        } else if let open = rest.range(of: " (") {
            object = String(rest[..<open.lowerBound])
            appendTail(String(rest[open.lowerBound...]), to: &details)
        }
        return Step(operation: operation, object: object.trimmingCharacters(in: .whitespaces), index: index, details: details)
    }

    /// What follows a step’s index: `(lookup)`, `over (ranges)`, `(reverse)`.
    private static func appendTail(_ tail: String, to details: inout [(name: String, value: String)]) {
        var text = tail.trimmingCharacters(in: .whitespaces)
        while !text.isEmpty {
            if text.hasPrefix("over ") {
                details.append(("Ranges", stripParentheses(String(text.dropFirst(5)))))
                return
            }
            guard text.hasPrefix("("), let close = matchingParenthesis(in: Substring(text), from: text.startIndex) else {
                details.append(("Details", text))
                return
            }
            let inside = String(text[text.index(after: text.startIndex)..<close])
            details.append((inside == "reverse" ? "Order" : "Lookup", inside == "reverse" ? "Reverse" : inside))
            text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
    }

    /// The text before a last top-level `(…)` and what it holds: (“Zero rows”, “Impossible WHERE”); the whole text and nil
    /// when it doesn’t end in one.
    static func splitTrailingParentheses(_ text: String) -> (head: String, inside: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasSuffix(")") else { return (trimmed, nil) }
        var depth = 0
        var index = trimmed.index(before: trimmed.endIndex)
        while true {
            let character = trimmed[index]
            if character == ")" { depth += 1 }
            if character == "(" {
                depth -= 1
                if depth == 0 { break }
            }
            guard index > trimmed.startIndex else { return (trimmed, nil) }
            index = trimmed.index(before: index)
        }
        let head = trimmed[..<index].trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty else { return (trimmed, nil) }
        return (head, String(trimmed[trimmed.index(after: index)..<trimmed.index(before: trimmed.endIndex)]))
    }

    /// The `)` that closes the `(` at `open`, skipping quoted text; nil when it isn’t closed.
    static func matchingParenthesis(in text: Substring, from open: Substring.Index) -> Substring.Index? {
        var depth = 0
        var quote: Character?
        var index = open
        while index < text.endIndex {
            let character = text[index]
            if let current = quote {
                if character == current { quote = nil }
            } else if character == "'" || character == "\"" || character == "`" {
                quote = character
            } else if character == "(" {
                depth += 1
            } else if character == ")" {
                depth -= 1
                if depth == 0 { return index }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// The text without one pair of parentheses around it.
    static func stripParentheses(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("("), let close = matchingParenthesis(in: Substring(trimmed), from: trimmed.startIndex),
              close == trimmed.index(before: trimmed.endIndex) else { return trimmed }
        return String(trimmed.dropFirst().dropLast())
    }

    // MARK: Icon keys

    /// The operation’s key for its icon and description: “tableScan”, “indexLookup”, “hashJoin”.
    static func symbol(_ operation: String, object: String? = nil) -> String {
        let name = operation.lowercased()
        if name.hasPrefix("select #") || name == "subquery" { return "subquery" }
        if name.hasPrefix("query block") || name == "select" { return "select" }
        if name.contains("hash join") || name.hasPrefix("hash antijoin") || name.hasPrefix("hash semijoin") { return "hashJoin" }
        if name == "hash" { return "hash" }
        if name.contains("nested loop") || name.contains("batched key access") || name.hasSuffix(" join") { return "nestedLoop" }
        if name.hasPrefix("single-row") || name == "constant row lookup" { return "singleRowLookup" }
        if name.contains("full-text") { return "fullTextSearch" }
        if name.contains("index range scan") || name.contains("skip scan") || name.contains("index merge") { return "indexRangeScan" }
        if name.contains("lookup") { return "indexLookup" }
        if name.contains("index scan") { return "indexScan" }
        if name.hasPrefix("table scan") {
            // `<temporary>`, `<union temporary>`: a table an earlier step filled.
            let isTemporary = object.map { $0.hasPrefix("<") && $0.contains("temporary") } ?? false
            return isTemporary ? "temporaryTableScan" : "tableScan"
        }
        if name.hasPrefix("filter") { return "filter" }
        if name.hasPrefix("sort") || name.hasPrefix("order") { return "sort" }
        if name.hasPrefix("limit") { return "limit" }
        if name.hasPrefix("remove duplicate") || name.hasPrefix("duplicates removal") { return "removeDuplicates" }
        if name.contains("using temporary table") { return "temporaryAggregate" }
        if name.hasPrefix("window") { return "window" }
        if name.contains("aggregate") || name.hasPrefix("group") { return "aggregate" }
        if name.hasPrefix("materialize") || name.hasPrefix("temporary table") || name.hasPrefix("buffer result") { return "materialize" }
        if name.hasPrefix("stream") { return "stream" }
        if name.hasPrefix("zero") || name.hasPrefix("no matching") || name.hasPrefix("impossible") { return "zeroRows" }
        if name.hasPrefix("rows fetched before execution") || name.hasPrefix("constant row") || name.hasPrefix("no tables")
            || name.hasPrefix("select tables optimized away") { return "constantRow" }
        if name.hasPrefix("union") || name.hasPrefix("append") || name.hasPrefix("intersect") || name.hasPrefix("except") { return "union" }
        if name.hasPrefix("update") { return "update" }
        if name.hasPrefix("delete") { return "delete" }
        if name.hasPrefix("insert") || name.hasPrefix("replace") { return "insert" }
        let words = operation.split { !$0.isLetter && !$0.isNumber }
        guard let first = words.first else { return "" }
        return first.lowercased() + words.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }.joined()
    }

    /// What each kind of step does, in a sentence, by its icon key.
    static let descriptions: [String: String] = [
        "select": "A query block: one SELECT and everything it reads, with its total estimated cost.",
        "subquery": "A subquery, run where the plan says: once, or again for each row when it depends on the outer query.",
        "tableScan": "Reads every row of the table, in the order they’re stored.",
        "temporaryTableScan": "Reads back the rows an earlier step kept in a temporary table.",
        "indexScan": "Reads every entry of an index, in index order; a covering index scan finds every column it needs in the index.",
        "indexRangeScan": "Reads the entries of an index that fall in the ranges the query asks for.",
        "indexLookup": "Finds the rows whose index entries equal the lookup’s values; the index isn’t unique, so there may be several.",
        "singleRowLookup": "Finds at most one row by a unique index or the primary key.",
        "fullTextSearch": "Finds rows through a full-text index.",
        "filter": "Passes on only the rows that meet its condition.",
        "nestedLoop": "Joins two inputs by reading the inner one again for each row of the outer one, usually through an index.",
        "hashJoin": "Joins two inputs by building a hash table of one in memory and probing it with each row of the other.",
        "hash": "Builds the hash table a hash join probes.",
        "sort": "Sorts its rows (a filesort), in memory or, when they don’t fit, on disk.",
        "limit": "Passes on only the first rows, after skipping any offset.",
        "aggregate": "Groups rows and computes aggregates such as COUNT and SUM.",
        "temporaryAggregate": "Groups rows in a temporary table and computes aggregates there.",
        "window": "Computes window functions over its rows.",
        "materialize": "Runs its input once and keeps the rows in a temporary table: a derived table, a CTE, a subquery or a UNION.",
        "stream": "Passes rows on as they come, without keeping them.",
        "zeroRows": "Returns no rows: MySQL found before running the query that nothing can match.",
        "constantRow": "Returns a row that MySQL read while planning, such as one found by its primary key.",
        "union": "Puts together the rows of several queries.",
        "removeDuplicates": "Leaves out rows that repeat earlier ones.",
        "update": "Changes the rows it’s given.",
        "delete": "Deletes the rows it’s given.",
        "insert": "Adds rows to the table.",
    ]

    // MARK: Warnings

    /// The warning kinds MySQL’s plans earn.
    enum WarningKind {
        static let fullTableScan = "FullTableScan"
        static let filesort = "Filesort"
        static let temporaryTable = "TemporaryTable"
        static let noJoinPredicate = "NoJoinPredicate"
        static let joinBuffer = "JoinBuffer"
        static let rangeChecked = "RangeChecked"
    }

    /// Whether a table the plan names is a base table, not a temporary or derived one (`<temporary>`, `<derived2>`,
    /// `<subquery2>`, `<union1,2>`).
    static func isBaseTable(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        return !name.hasPrefix("<")
    }

    /// A full scan of a table.
    static func fullScanWarning(_ table: String, possibleKeys: [String]? = nil) -> RelationalPlanWarning {
        let message: String
        switch possibleKeys {
        case .some(let keys) where !keys.isEmpty:
            message = "Reads every row of “\(table)” though the query could use an index (\(keys.joined(separator: ", "))): MySQL expects reading them all "
                + "to be cheaper, as it is when most rows match."
        case .some:
            message = "Reads every row of “\(table)”: no index could be used. An index on the columns the query filters or joins on lets MySQL read only "
                + "the rows it needs."
        case .none:
            message = "Reads every row of “\(table)” (a full table scan). That’s fine for a small table; on a big one, an index on the columns the query "
                + "filters or joins on lets MySQL read only the rows it needs."
        }
        return RelationalPlanWarning(kind: WarningKind.fullTableScan, message: message)
    }

    /// A sort after reading.
    static let filesortWarning = RelationalPlanWarning(kind: WarningKind.filesort, message: "Sorts the rows after reading them (a filesort). An index in "
        + "the order of the ORDER BY or GROUP BY lets MySQL read them in order instead.")

    /// A temporary table.
    static let temporaryTableWarning = RelationalPlanWarning(kind: WarningKind.temporaryTable, message: "Keeps rows in a temporary table while the query "
        + "runs (for GROUP BY, DISTINCT, UNION or a derived table); it moves to disk when it outgrows memory.")

    /// A join without a condition.
    static let noJoinPredicateWarning = RelationalPlanWarning(kind: WarningKind.noJoinPredicate, message: "The join has no condition, so every row of "
        + "one input is paired with every row of the other.")

    /// A join through a join buffer.
    static func joinBufferWarning(_ table: String, method: String) -> RelationalPlanWarning {
        RelationalPlanWarning(kind: WarningKind.joinBuffer, message: "Rows of “\(table)” are joined through a join buffer (\(method)): no index finds them "
            + "by the join’s columns.")
    }

    /// An index chosen again for each row.
    static func rangeCheckedWarning(_ table: String) -> RelationalPlanWarning {
        RelationalPlanWarning(kind: WarningKind.rangeChecked, message: "No index suits every row of “\(table)”, so MySQL chooses one again for each row "
            + "it joins (range checked for each record).")
    }

    /// The warnings a step earns from its operation and the table it reads: a full table scan (not of a table an input
    /// materializes), a filesort, a temporary table, or a join without a condition.
    static func warnings(for step: Step, children: [RelationalPlanNode] = []) -> [RelationalPlanWarning] {
        let symbol = symbol(step.operation, object: step.object)
        let operation = step.operation.lowercased()
        var warnings: [RelationalPlanWarning] = []
        if symbol == "tableScan", let object = step.object, isBaseTable(object), !children.contains(where: { $0.symbol == "materialize" }) {
            warnings.append(fullScanWarning(object))
        }
        if symbol == "sort", operation.hasPrefix("sort") { warnings.append(filesortWarning) }
        if symbol == "temporaryAggregate" || (symbol == "materialize" && !operation.hasPrefix("buffer")) { warnings.append(temporaryTableWarning) }
        if symbol == "hashJoin", step.details.contains(where: { $0.name == "Condition" && $0.value == "no condition" }) {
            warnings.append(noJoinPredicateWarning)
        }
        return warnings
    }

    // MARK: Numbers

    /// A number as the plan views write it: whole numbers without a fraction, others as the server wrote them.
    static func number(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }

    /// A number from the text a plan writes it in: `1.25`, `"100.00"`, `1e3`.
    static func double(_ text: String?) -> Double? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        return Double(text)
    }
}

import Foundation

/// Works out what's being typed at the cursor from the statement around it: the clause it's in, the tables the
/// statement names (by alias too), and whether a name, a keyword or a type fits there.
struct PGCompleter {
    /// A relation or CTE the statement reads, as it names it.
    struct TableReference {
        var relation: PGRelation?
        var cte: CTE?
        /// The name as written (its last part), folded as PostgreSQL folds it.
        var name: String
        var alias: String?
        /// What its columns are written after: the alias, else the name.
        var qualifier: String { alias ?? name }
    }

    /// A WITH query: its name and its columns as far as they can be told.
    struct CTE {
        var name: String
        var columns: [String]
    }

    private let source: PGSource
    private let list: PGTokenList
    private let cursor: Int
    private let catalog: PostgresSQL.CompletionCatalog
    /// The statement holding the cursor, as positions in `list`.
    private let statement: Range<Int>

    init(script: String, cursor: Int, catalog: PostgresSQL.CompletionCatalog) {
        source = PGSource(script)
        list = PGTokenList(source)
        self.cursor = min(max(cursor, 0), source.units.count)
        self.catalog = catalog
        var start = 0
        var end = list.count
        for position in 0..<list.count {
            guard let token = list.token(position) else { continue }
            if token.endsStatement || token.kind == .copyData {
                if token.end <= self.cursor {
                    start = position + 1
                } else {
                    end = position
                    break
                }
            }
        }
        statement = start..<max(start, end)
    }

    func completions() -> (completions: ShellCompletions, missingColumns: [PGRelationRef]) {
        let tables = tableReferences(in: statement)
        var missing = Self.missing(tables.compactMap(\.relation), catalog)
        let empty = ShellCompletions(range: NSRange(location: cursor, length: 0), items: [])
        var partial = ""
        var range = NSRange(location: cursor, length: 0)
        var quoted = false
        var start = cursor
        if let token = source.tokens.first(where: { $0.range.location < cursor && (cursor < $0.end || ($0.isUnterminated && cursor == $0.end)) }) {
            switch token.kind {
            case .word:
                start = token.range.location
                range = NSRange(location: start, length: cursor - start)
                partial = source.text(range)
            case .quotedIdentifier where source.units[token.range.location] == 0x22:
                start = token.range.location
                range = NSRange(location: start + 1, length: cursor - start - 1)
                partial = source.text(range)
                quoted = true
            default:
                // Nothing inside a string, a comment, a number, a parameter or COPY's data.
                return (empty, missing)
            }
        } else if let token = source.tokens.last(where: { $0.end == cursor }) {
            switch token.kind {
            case .word:
                start = token.range.location
                range = token.range
                partial = source.text(of: token)
            case .string, .dollarString, .number, .comment, .positionalParameter, .namedParameter, .copyData:
                return (empty, missing)
            default:
                break
            }
        }
        let before = statement.filter { (list.token($0)?.end ?? .max) <= start }
        let candidates = self.candidates(before: before, partial: partial, quoted: quoted, tables: tables, missing: &missing)
        return (ShellCompletions(range: range, items: ShellCompleter.filter(candidates, by: partial)), missing)
    }

    // MARK: Context

    private enum Clause {
        case start, select, relation, condition, set, orderBy, groupBy, returning, values, limit, with
    }

    private func candidates(before: [Int], partial: String, quoted: Bool, tables: [TableReference],
                            missing: inout [PGRelationRef]) -> [ShellCompletion] {
        let lowercase = !partial.isEmpty && partial == partial.lowercased() && partial.contains(where: \.isLetter)
        let uppercase = !partial.isEmpty && partial == partial.uppercased() && partial.contains(where: \.isLetter)
        func keywords(_ words: [String]) -> [ShellCompletion] {
            quoted ? [] : words.map { ShellCompletion(text: lowercase ? $0.lowercased() : $0, kind: .keyword) }
        }
        func types() -> [ShellCompletion] {
            quoted ? [] : PGVocabulary.typeNames.map { ShellCompletion(text: uppercase ? $0.uppercased() : $0, kind: .keyword, detail: "Type") }
        }
        guard let last = before.last else { return keywords(Self.statementStarts) }
        // `alias.`, `table.`, `schema.`, `schema.table.`
        if list.isMark(last, ".") {
            return members(path: qualifierPath(before: before), tables: tables, quoted: quoted, missing: &missing)
        }
        if list.isMark(last, "::") { return types() }
        let previousWord = list.word(last)
        let expression = startsOperand(last)
        func values() -> [ShellCompletion] {
            columns(of: tables, quoted: quoted, missing: &missing) + functions(quoted: quoted)
                + keywords(["CASE", "CAST", "NOT", "NULL", "TRUE", "FALSE", "EXISTS", "ARRAY", "INTERVAL", "CURRENT_DATE", "CURRENT_TIMESTAMP"])
        }
        let operandFollowers = ["AND", "OR", "IS NULL", "IS NOT NULL", "IN", "NOT IN", "LIKE", "ILIKE", "NOT LIKE", "BETWEEN", "IS"]
        // The innermost parentheses still open, and what they hold.
        let scope = self.scope(before)
        switch scope.kind {
        case .columnsOf(let table):
            guard list.isMark(last, "(") || list.isMark(last, ",") else { return [] }
            return columns(of: table.map { [$0] } ?? tables, quoted: quoted, missing: &missing)
        case .type:
            return types()
        case .columnDefinitions:
            // A column's name, then its type.
            if let previous = before.dropLast().last, list.isMark(previous, "(") || list.isMark(previous, ","), list.isName(last) { return types() }
            return []
        case .expression(let opener):
            // A function's arguments, a list, or parentheses that group.
            guard expression else { return keywords(operandFollowers) }
            let query = list.isMark(last, "(") && ["in", "exists", "any", "all", "some", "array"].contains(list.word(opener - 1) ?? "")
            return values() + keywords(query ? ["SELECT"] : [])
        case .window:
            if list.isMark(last, "(") { return keywords(["PARTITION BY", "ORDER BY"]) }
        case .options(let names):
            return list.isMark(last, "(") || list.isMark(last, ",") ? keywords(names) : []
        case .query:
            break
        }
        let region = Array(before.drop { $0 < scope.start })
        let first = list.word(statement.lowerBound)
        if region.isEmpty, scope.start > statement.lowerBound {
            // A subquery or a WITH query, about to start.
            let writes = first == "with" && list.isWord(scope.start - 2, "as") || list.isWord(scope.start - 2, "materialized")
            return keywords(["SELECT", "VALUES", "WITH", "TABLE"] + (writes ? ["INSERT INTO", "UPDATE", "DELETE FROM"] : []))
        }
        let (clause, keyword) = self.clause(in: region)
        switch clause {
        case .start:
            if first == "explain" {
                let options = previousWord == "explain" ? ["ANALYZE", "VERBOSE"] : []
                return keywords(options + ["SELECT", "INSERT INTO", "UPDATE", "DELETE FROM", "WITH", "VALUES", "MERGE INTO"])
            }
            if let previousWord, let next = Self.followers[previousWord] { return keywords(next) }
            return []
        case .with:
            if previousWord == "with" { return keywords(["RECURSIVE"]) }
            if previousWord == "as" { return keywords(["MATERIALIZED", "NOT MATERIALIZED"]) }
            if list.isMark(last, ")") { return keywords(["SELECT", "INSERT INTO", "UPDATE", "DELETE FROM", "MERGE INTO"]) }
            return list.isName(last) && !list.isWord(last, "recursive") ? keywords(["AS"]) : []
        case .select:
            if expression {
                let star = previousWord == "select" || previousWord == "distinct" || list.isMark(last, ",")
                return values() + keywords((previousWord == "select" ? ["DISTINCT"] : []) + (star ? ["*"] : []))
            }
            if previousWord == "as" { return [] }
            return keywords(["FROM", "AS", "INTO", "UNION", "UNION ALL", "ORDER BY", "GROUP BY", "LIMIT"])
        case .relation:
            if let keyword, keyword == last || list.isMark(last, ",") || ["only", "lateral"].contains(previousWord ?? "") {
                return relations(quoted: quoted, tables: tables, canHoldCTEs: !["update", "into", "truncate", "references"].contains(list.word(keyword) ?? ""))
                    + keywords(list.isWord(keyword, "from") || list.isWord(keyword, "join") ? ["ONLY", "LATERAL"] : [])
            }
            if previousWord == "as" { return [] }
            return keywords(afterRelation(first: first, keyword: keyword, region: region))
        case .condition:
            if previousWord == "is" { return keywords(["NULL", "NOT NULL", "TRUE", "FALSE", "NOT TRUE", "NOT FALSE", "DISTINCT FROM", "NOT DISTINCT FROM"]) }
            if expression { return values() }
            var next = operandFollowers
            if list.isWord(keyword ?? -1, "on") { next += ["JOIN", "LEFT JOIN", "INNER JOIN", "WHERE"] }
            next += ["GROUP BY", "ORDER BY", "LIMIT"]
            if first == "update" || first == "delete" { next.append("RETURNING") }
            return keywords(next)
        case .set:
            if previousWord == "set" || list.isMark(last, ",") {
                return columns(of: tables.first.map { [$0] } ?? [], quoted: quoted, missing: &missing)
            }
            if expression { return values() + keywords(["DEFAULT"]) }
            return keywords(["WHERE", "FROM", "RETURNING"])
        case .orderBy, .groupBy:
            if previousWord == "by" || list.isMark(last, ",") { return values() }
            if previousWord == "nulls" { return keywords(["FIRST", "LAST"]) }
            if clause == .groupBy { return keywords(["HAVING", "ORDER BY", "LIMIT"]) }
            return keywords(["ASC", "DESC", "NULLS FIRST", "NULLS LAST", "LIMIT", "OFFSET"])
        case .returning, .values:
            if expression { return values() + keywords(clause == .values ? ["DEFAULT"] : ["*"]) }
            return keywords(clause == .values ? ["ON CONFLICT", "RETURNING"] : [])
        case .limit:
            return list.token(last)?.kind == .number ? keywords(["OFFSET"]) : keywords(previousWord == "limit" ? ["ALL"] : [])
        }
    }

    /// The clause the end of `region` is in: its last clause keyword outside parentheses.
    private func clause(in region: [Int]) -> (Clause, Int?) {
        var depth = 0
        for position in region.reversed() {
            if list.isMark(position, ")") { depth += 1 }
            if list.isMark(position, "(") { depth -= 1 }
            guard depth <= 0, let word = list.word(position) else { continue }
            switch word {
            case "select": return (.select, position)
            case "from" where list.isWord(position - 1, "distinct"):
                // IS DISTINCT FROM compares.
                continue
            case "from", "join", "into", "only", "truncate", "references": return (.relation, position)
            case "update" where !list.isWord(position - 1, "do") && !list.isWord(position - 1, "for") && !list.isWord(position - 1, "on"):
                return (.relation, position)
            case "table":
                // CREATE TABLE names a new table.
                if list.isWord(statement.lowerBound, "create") { return (.start, nil) }
                return (.relation, position)
            case "using":
                if list.isMark(position + 1, "(") { continue }
                return (.relation, position)
            case "where", "having", "when", "then", "else": return (.condition, position)
            case "on":
                if list.isWord(position + 1, "conflict") { return (.start, nil) }
                return isIndexDefinition(region) ? (.relation, position) : (.condition, position)
            case "set": return list.isWord(position - 1, "update") || hasUpdate(region) ? (.set, position) : (.start, nil)
            case "by":
                if list.isWord(position - 1, "group") { return (.groupBy, position) }
                return (.orderBy, position)
            case "returning": return (.returning, position)
            case "values": return (.values, position)
            case "limit", "offset", "fetch": return (.limit, position)
            case "with": return (.with, position)
            default: continue
            }
        }
        return (.start, nil)
    }

    private func isIndexDefinition(_ region: [Int]) -> Bool {
        guard let first = region.first else { return false }
        return list.isWord(first, "create") && region.prefix(4).contains { list.isWord($0, "index") }
    }

    private func hasUpdate(_ region: [Int]) -> Bool {
        region.contains { list.isWord($0, "update") }
    }

    /// Whether a value can start after this token.
    private func startsOperand(_ position: Int) -> Bool {
        guard let token = list.token(position) else { return true }
        switch token.kind {
        case .operator: return !list.isMark(position, "::")
        case .punctuation: return list.isMark(position, "(") || list.isMark(position, ",")
        case .word:
            if list.isWord(position, "from") { return list.isWord(position - 1, "distinct") }
            return ["select", "distinct", "all", "where", "and", "or", "not", "on", "by", "when", "then", "else", "having", "returning", "set",
                    "in", "between", "like", "ilike", "similar", "case", "values", "any", "some", "exists"].contains(list.word(position) ?? "")
        default: return false
        }
    }

    /// The keywords that can follow a relation's name, for the statement it's in.
    private func afterRelation(first: String?, keyword: Int?, region: [Int]) -> [String] {
        switch first {
        case "update": return ["SET", "AS"]
        case "insert": return ["VALUES", "SELECT", "DEFAULT VALUES", "OVERRIDING SYSTEM VALUE"]
        case "delete": return ["WHERE", "USING", "RETURNING", "AS"]
        case "truncate": return ["CASCADE", "RESTART IDENTITY"]
        case "drop": return ["CASCADE", "RESTRICT"]
        case "alter": return ["ADD COLUMN", "DROP COLUMN", "ALTER COLUMN", "RENAME COLUMN", "RENAME TO", "ADD CONSTRAINT", "DROP CONSTRAINT", "OWNER TO", "SET SCHEMA"]
        case "copy": return ["FROM", "TO", "FROM STDIN", "TO STDOUT"]
        case "lock": return ["IN", "NOWAIT"]
        default:
            var words = ["AS", "WHERE", "JOIN", "LEFT JOIN", "INNER JOIN", "RIGHT JOIN", "FULL JOIN", "CROSS JOIN"]
            if let keyword, list.isWord(keyword, "join") { words.insert(contentsOf: ["ON", "USING"], at: 1) }
            return words + ["GROUP BY", "ORDER BY", "LIMIT", "OFFSET", "UNION", "FOR UPDATE"]
        }
    }

    private enum ScopeKind {
        /// A query, from the statement's start or a subquery's.
        case query
        /// A function's arguments, an IN list or parentheses that group, opened at a position.
        case expression(Int)
        /// An INSERT's column list, ON CONFLICT's or JOIN … USING's: the columns of a table (all the statement's when
        /// nil).
        case columnsOf(TableReference?)
        /// CAST(… AS
        case type
        /// CREATE TABLE's column list.
        case columnDefinitions
        /// OVER ( and WINDOW … AS (
        case window
        /// An option list: EXPLAIN's, VACUUM's, COPY's.
        case options([String])
    }

    /// The innermost parentheses open before the cursor that set the context, and where the region they set starts.
    private func scope(_ before: [Int]) -> (kind: ScopeKind, start: Int) {
        var depth = 0
        for index in before.indices.reversed() {
            let position = before[index]
            if list.isMark(position, ")") { depth += 1; continue }
            guard list.isMark(position, "(") else { continue }
            if depth > 0 {
                depth -= 1
                continue
            }
            if let word = list.word(position + 1), ["select", "with", "values", "table"].contains(word) { return (.query, position + 1) }
            let opener = list.word(position - 1)
            if opener == "cast" || opener == "treat", let last = before.last, list.isWord(last, "as") { return (.type, position + 1) }
            if opener == "over" || (opener == "as" && list.isWord(position - 3, "window")) { return (.window, position + 1) }
            if position - 1 == statement.lowerBound, let options = Self.options[opener ?? ""] { return (.options(options), position + 1) }
            if opener == "with", list.isWord(statement.lowerBound, "copy") { return (.options(Self.copyOptions), position + 1) }
            if opener == "conflict" { return (.columnsOf(insertTarget(before: position)), position + 1) }
            if opener == "using", !list.isWord(statement.lowerBound, "delete") { return (.columnsOf(nil), position + 1) }
            if opener == "as" || opener == "materialized", list.isWord(statement.lowerBound, "with") { return (.query, position + 1) }
            if list.isName(position - 1), let target = tableBefore(paren: position) {
                return target.isDefinition ? (.columnDefinitions, position + 1) : (.columnsOf(target.reference), position + 1)
            }
            return (.expression(position), position + 1)
        }
        return (.query, statement.lowerBound)
    }

    /// The table whose columns parentheses after a name list: `INSERT INTO t (`, `CREATE INDEX … ON t (`; or a new
    /// table's definitions, `CREATE TABLE t (`.
    private func tableBefore(paren: Int) -> (reference: TableReference?, isDefinition: Bool)? {
        var start = paren - 1
        while list.isMark(start - 1, "."), list.isName(start - 2) { start -= 2 }
        let keyword = start - 1
        if list.isWord(keyword, "into") || list.isWord(keyword, "on") || list.isWord(keyword, "references") {
            if list.isWord(keyword, "on"), !isIndexDefinition(Array(statement)) { return nil }
            return (reference(at: start, end: paren + 1).map { $0.0 }, false)
        }
        if list.isWord(keyword, "table") || (list.isWord(keyword, "exists") && list.isWord(keyword - 3, "table")) {
            let creating = Array(statement.lowerBound..<keyword).contains { list.isWord($0, "create") }
            return creating ? (nil, true) : nil
        }
        return nil
    }

    /// The table an INSERT before `position` writes.
    private func insertTarget(before position: Int) -> TableReference? {
        guard let into = (statement.lowerBound..<position).first(where: { list.isWord($0, "into") }) else { return nil }
        return reference(at: into + 1, end: statement.upperBound)?.0
    }

    /// The names before the dot at the end: `o` in `o.`, `sales`, `orders` in `sales.orders.`.
    private func qualifierPath(before: [Int]) -> [String] {
        var path: [String] = []
        var index = before.count - 2
        while index >= 0 {
            let position = before[index]
            guard let token = list.token(position), let name = source.name(token), token.kind == .word || token.kind == .quotedIdentifier else { break }
            path.insert(name, at: 0)
            guard index >= 2, list.isMark(before[index - 1], ".") else { break }
            index -= 2
        }
        return path
    }

    // MARK: Candidates

    private func members(path: [String], tables: [TableReference], quoted: Bool, missing: inout [PGRelationRef]) -> [ShellCompletion] {
        guard let first = path.first else { return [] }
        if path.count >= 2 {
            let schema = path[path.count - 2]
            let name = path[path.count - 1]
            guard let relation = catalog.relations.first(where: { ScalarName.same($0.ref.schema, schema) && ScalarName.same($0.ref.name, name) }) else { return [] }
            return columns(of: [TableReference(relation: relation, name: name)], quoted: quoted, qualified: false, missing: &missing)
        }
        if let table = tables.first(where: { ScalarName.same($0.qualifier, first) && ($0.relation != nil || $0.cte != nil) }) {
            return columns(of: [table], quoted: quoted, qualified: false, missing: &missing)
        }
        if catalog.schemas.containsByScalars(first) || catalog.relations.contains(where: { ScalarName.same($0.ref.schema, first) }) {
            let relations = catalog.relations.filter { ScalarName.same($0.ref.schema, first) && $0.kind.hasRows }.map { relation in
                ShellCompletion(text: Self.written(relation.ref.name, quoted: quoted), kind: .collection,
                                detail: relation.kind.displayName)
            }
            let functions = catalog.functions.filter { ScalarName.same($0.schema, first) && $0.kind != .procedure }.map { function in
                ShellCompletion(text: Self.written(function.name, quoted: quoted), kind: .method, detail: Self.detail(function))
            }
            return relations + functions
        }
        if let relation = lookUp(first) {
            return columns(of: [TableReference(relation: relation, name: first)], quoted: quoted, qualified: false, missing: &missing)
        }
        return []
    }

    /// The columns of the tables: bare, or after their table's alias (or name) when more than one table has a column
    /// of that name.
    private func columns(of tables: [TableReference], quoted: Bool, qualified: Bool = true, missing: inout [PGRelationRef]) -> [ShellCompletion] {
        var lists: [(table: TableReference, columns: [(name: String, type: String?)])] = []
        for table in tables {
            if let cte = table.cte {
                lists.append((table, cte.columns.map { ($0, nil) }))
            } else if let relation = table.relation {
                if let columns = catalog.columns[relation.ref] {
                    lists.append((table, columns.map { ($0.name, $0.type.name) }))
                } else if !missing.contains(relation.ref) {
                    missing.append(relation.ref)
                }
            }
        }
        // By the names' scalars: PostgreSQL keeps two names that differ only in how an accent is written apart.
        var counts: [ScalarName: Int] = [:]
        for entry in lists { for column in entry.columns { counts[ScalarName(column.name), default: 0] += 1 } }
        var items: [ShellCompletion] = []
        for entry in lists {
            for column in entry.columns {
                let name = Self.written(column.name, quoted: quoted)
                let detail = lists.count > 1 ? [entry.table.qualifier, column.type].compactMap { $0 }.joined(separator: " · ") : column.type
                if qualified, !quoted, counts[ScalarName(column.name), default: 0] > 1 {
                    items.append(ShellCompletion(text: PostgresSQL.quoteIdentifier(entry.table.qualifier) + "." + name, kind: .field, detail: detail))
                } else {
                    items.append(ShellCompletion(text: name, kind: .field, detail: detail))
                }
            }
        }
        return items
    }

    /// Schemas, then the tables and views: bare when the search path finds them, else after their schema.
    private func relations(quoted: Bool, tables: [TableReference], canHoldCTEs: Bool) -> [ShellCompletion] {
        var items: [ShellCompletion] = []
        if canHoldCTEs {
            items += commonTableExpressions(in: statement).values.sorted { $0.name < $1.name }.map {
                ShellCompletion(text: Self.written($0.name, quoted: quoted), kind: .collection, detail: "CTE")
            }
        }
        let path = catalog.searchPath.filter { !$0.hasPrefix("$") }
        var visible: Set<ScalarName> = []
        var named: [ShellCompletion] = []
        var qualified: [ShellCompletion] = []
        for schema in path {
            for relation in catalog.relations where ScalarName.same(relation.ref.schema, schema) && relation.kind.hasRows
                && visible.insert(ScalarName(relation.ref.name)).inserted {
                named.append(ShellCompletion(text: Self.written(relation.ref.name, quoted: quoted), kind: .collection,
                                             detail: relation.kind.displayName))
            }
        }
        if !quoted {
            for relation in catalog.relations where relation.kind.hasRows
                && !(path.containsByScalars(relation.ref.schema) && visible.contains(ScalarName(relation.ref.name))) {
                qualified.append(ShellCompletion(text: relation.ref.qualifiedName, kind: .collection, detail: relation.kind.displayName))
            }
        }
        let schemas = catalog.schemas.map { ShellCompletion(text: Self.written($0, quoted: quoted), kind: .database, detail: "Schema") }
        return items + named + schemas + qualified
    }

    private func functions(quoted: Bool) -> [ShellCompletion] {
        guard !quoted else { return [] }
        let path = catalog.searchPath
        let own = catalog.functions.filter { $0.kind != .procedure }.map { function in
            let name = PostgresSQL.quoteIdentifier(function.name)
            return ShellCompletion(text: path.containsByScalars(function.schema) ? name : PostgresSQL.quoteIdentifier(function.schema) + "." + name, kind: .method,
                                   detail: Self.detail(function))
        }
        return own + Self.builtInFunctions
    }

    /// A name as it's completed: quoted when it must be, or, inside quotes already, with its own quotes doubled.
    private static func written(_ name: String, quoted: Bool) -> String {
        quoted ? ScalarText.doubling("\"", in: name) : PostgresSQL.quoteIdentifier(name)
    }

    private static func detail(_ function: PGFunction) -> String {
        function.name + "(" + function.arguments + ")" + (function.result.isEmpty ? "" : " → " + function.result)
    }

    private static let builtInFunctions: [ShellCompletion] = PGVocabulary.functions.map { ShellCompletion(text: $0.name, kind: .method, detail: $0.detail) }
        + [("coalesce", "coalesce(value, …)"), ("nullif", "nullif(value1, value2)"), ("greatest", "greatest(value, …)"), ("least", "least(value, …)"),
           ("extract", "extract(field FROM source)"), ("substring", "substring(text FROM start FOR count)"), ("position", "position(substring IN text)"),
           ("trim", "trim([LEADING | TRAILING | BOTH] [characters] FROM text)"), ("overlay", "overlay(text PLACING new FROM start [FOR count])")]
        .map { ShellCompletion(text: $0.0, kind: .method, detail: $0.1) }

    // MARK: The statement's tables

    /// The relations and CTEs the statement reads or writes, with their aliases.
    private func tableReferences(in range: Range<Int>) -> [TableReference] {
        let ctes = commonTableExpressions(in: range)
        // A WITH query's tables are its own: they count only with the cursor inside it.
        let bodies = range == statement ? queryBodies(in: range).filter { body in
            !((list.token(body.lowerBound - 1)?.end ?? 0) <= cursor && cursor <= (list.token(body.upperBound)?.range.location ?? .max))
        } : []
        var references: [TableReference] = []
        var inFrom = false
        var position = range.lowerBound
        while position < range.upperBound {
            if let body = bodies.first(where: { $0.contains(position) }) {
                position = body.upperBound
                continue
            }
            defer { position += 1 }
            let word = list.word(position)
            var starts = false
            switch word {
            case "from":
                inFrom = true
                starts = true
            case "join", "into", "truncate", "references":
                starts = true
            case "update":
                starts = !list.isWord(position - 1, "do") && !list.isWord(position - 1, "for") && !list.isWord(position - 1, "on")
            case "table":
                starts = !Array(range.lowerBound..<position).contains { list.isWord($0, "create") } || list.isWord(position - 1, "alter")
            case "using":
                starts = !list.isMark(position + 1, "(")
            case "where", "group", "order", "having", "limit", "on", "set", "returning", "window", "union", "values", "select":
                inFrom = false
            default:
                starts = inFrom && list.isMark(position, ",")
            }
            guard starts, let (reference, _) = reference(at: position + 1, end: range.upperBound, ctes: ctes) else { continue }
            references.append(reference)
        }
        return references
    }

    /// The relation or CTE named at `start` (`[ONLY] [schema.]name [*] [[AS] alias]`), resolved through the catalog
    /// and the search path, and where it ends.
    private func reference(at start: Int, end: Int, ctes: [ScalarName: CTE] = [:]) -> (TableReference, Int)? {
        var position = start
        while let word = list.word(position), word == "only" || word == "lateral" { position += 1 }
        if list.isWord(position, "if"), list.isWord(position + 1, "exists") { position += 2 }
        if list.isWord(position, "if"), list.isWord(position + 1, "not"), list.isWord(position + 2, "exists") { position += 3 }
        guard position < end, list.isName(position), let first = list.token(position).flatMap(source.name),
              !(list.word(position).map(PostgresSQL.quotedKeywords.contains) ?? false) else { return nil }
        var parts = [first]
        position += 1
        while position + 1 < end, list.isMark(position, "."), list.isName(position + 1), let name = list.token(position + 1).flatMap(source.name) {
            parts.append(name)
            position += 2
        }
        // A function in FROM isn't a relation.
        if list.isMark(position, "("), !list.isWord(start - 1, "into"), !list.isWord(start - 1, "references") { return nil }
        if list.isMark(position, "*") { position += 1 }
        if list.isWord(position, "as") { position += 1 }
        var alias: String?
        if position < end, list.isName(position), let name = list.token(position).flatMap(source.name),
           !(list.word(position).map { PostgresSQL.quotedKeywords.contains($0) || Self.notAliases.contains($0) } ?? false) {
            alias = name
            position += 1
        }
        let name = parts[parts.count - 1]
        if parts.count == 1, let cte = ctes[ScalarName(name)] {
            return (TableReference(cte: cte, name: name, alias: alias), position)
        }
        let relation = parts.count == 1 ? lookUp(name)
            : catalog.relations.first { ScalarName.same($0.ref.schema, parts[parts.count - 2]) && ScalarName.same($0.ref.name, name) }
        return (TableReference(relation: relation, name: name, alias: alias), position)
    }

    /// Words after a table that aren't its alias.
    private static let notAliases: Set<String> = [
        "set", "default", "overriding", "inner", "left", "right", "full", "cross", "natural", "join", "on", "using", "where", "group", "order", "limit",
        "offset", "returning", "values", "select", "window", "union", "except", "intersect", "fetch", "for", "tablesample", "cascade", "restrict",
        "restart", "continue", "nowait", "in", "add", "drop", "alter", "rename", "owner", "enable", "disable", "attach", "detach", "inherit", "no",
        "cluster", "reset", "validate", "replica", "force", "of", "partition",
    ]

    /// The relation an unqualified name finds on the search path.
    private func lookUp(_ name: String) -> PGRelation? {
        for schema in catalog.searchPath where !schema.hasPrefix("$") {
            if let relation = catalog.relations.first(where: { ScalarName.same($0.ref.schema, schema) && ScalarName.same($0.ref.name, name) }) { return relation }
        }
        return nil
    }

    /// The positions inside the parentheses of the statement's WITH queries.
    private func queryBodies(in range: Range<Int>) -> [Range<Int>] {
        guard list.isWord(range.lowerBound, "with") else { return [] }
        var bodies: [Range<Int>] = []
        var depth = 0
        for position in range {
            if list.isMark(position, "(") {
                if depth == 0, list.isWord(position - 1, "as") || list.isWord(position - 1, "materialized") {
                    bodies.append((position + 1)..<list.closing(position, limit: range.upperBound))
                }
                depth += 1
            }
            if list.isMark(position, ")") { depth -= 1 }
            if depth == 0, let word = list.word(position), ["select", "insert", "update", "delete", "merge", "values", "table"].contains(word),
               !list.isMark(position - 1, "(") {
                break
            }
        }
        return bodies
    }

    /// The statement's WITH queries and their columns, by name (its scalars: PostgreSQL keeps two names that differ only
    /// in how an accent is written apart): a column list, or the names its SELECT gives its columns (`*` and `t.*` from
    /// the tables it reads).
    private func commonTableExpressions(in range: Range<Int>) -> [ScalarName: CTE] {
        guard list.isWord(range.lowerBound, "with") else { return [:] }
        var ctes: [ScalarName: CTE] = [:]
        var position = range.lowerBound + 1
        if list.isWord(position, "recursive") { position += 1 }
        while position < range.upperBound, list.isName(position), let name = list.token(position).flatMap(source.name) {
            position += 1
            var columns: [String] = []
            if list.isMark(position, "(") {
                let close = list.closing(position, limit: range.upperBound)
                columns = ((position + 1)..<close).filter { list.isName($0) }.compactMap { list.token($0).flatMap(source.name) }
                position = close + 1
            }
            guard list.isWord(position, "as") else { break }
            position += 1
            if list.isWord(position, "not") { position += 1 }
            if list.isWord(position, "materialized") { position += 1 }
            guard list.isMark(position, "(") else { break }
            let close = list.closing(position, limit: range.upperBound)
            if columns.isEmpty { columns = selectColumns((position + 1)..<close, ctes: ctes) }
            ctes[ScalarName(name)] = CTE(name: name, columns: columns)
            position = close + 1
            guard list.isMark(position, ",") else { break }
            position += 1
        }
        return ctes
    }

    /// The names a SELECT's columns get.
    private func selectColumns(_ range: Range<Int>, ctes: [ScalarName: CTE]) -> [String] {
        guard list.isWord(range.lowerBound, "select") else { return [] }
        var start = range.lowerBound + 1
        if list.isWord(start, "distinct") || list.isWord(start, "all") {
            start += 1
            if list.isWord(start, "on"), list.isMark(start + 1, "(") { start = list.closing(start + 1, limit: range.upperBound) + 1 }
        }
        var end = range.upperBound
        var depth = 0
        for position in start..<range.upperBound {
            if list.isMark(position, "(") { depth += 1 }
            if list.isMark(position, ")") { depth -= 1 }
            if depth == 0, list.isWord(position, "from") || list.isWord(position, "into") {
                end = position
                break
            }
        }
        var items: [Range<Int>] = []
        var itemStart = start
        depth = 0
        for position in start..<end {
            if list.isMark(position, "(") { depth += 1 }
            if list.isMark(position, ")") { depth -= 1 }
            if depth == 0, list.isMark(position, ",") {
                items.append(itemStart..<position)
                itemStart = position + 1
            }
        }
        items.append(itemStart..<end)
        let tables = tableReferences(in: range)
        var names: [String] = []
        for item in items where !item.isEmpty {
            let last = item.upperBound - 1
            if list.isMark(last, "*") {
                if item.count == 3, let qualifier = list.token(item.lowerBound).flatMap(source.name) {
                    names += columnNames(of: tables.filter { ScalarName.same($0.qualifier, qualifier) })
                } else {
                    names += columnNames(of: tables)
                }
                continue
            }
            if let cast = item.first(where: { list.isMark($0, "::") }), cast > item.lowerBound, !list.isWord(last - 1, "as") {
                if let name = list.token(cast - 1).flatMap(source.name), list.isName(cast - 1) { names.append(name) }
                continue
            }
            if list.isName(last), let name = list.token(last).flatMap(source.name) {
                names.append(name)
            } else if list.isMark(last, ")"), list.isMark(item.lowerBound + 1, "("), let name = list.word(item.lowerBound) {
                names.append(name)
            }
        }
        return names
    }

    private func columnNames(of tables: [TableReference]) -> [String] {
        tables.flatMap { table -> [String] in
            if let cte = table.cte { return cte.columns }
            return table.relation.flatMap { catalog.columns[$0.ref] }?.map(\.name) ?? []
        }
    }

    /// The relations whose columns aren't loaded yet, each once.
    private static func missing(_ relations: [PGRelation], _ catalog: PostgresSQL.CompletionCatalog) -> [PGRelationRef] {
        var missing: [PGRelationRef] = []
        for relation in relations where catalog.columns[relation.ref] == nil && !missing.contains(relation.ref) {
            missing.append(relation.ref)
        }
        return missing
    }

    // MARK: Keywords

    private static let statementStarts = [
        "SELECT", "INSERT INTO", "UPDATE", "DELETE FROM", "WITH", "CREATE", "ALTER", "DROP", "TRUNCATE", "EXPLAIN", "EXPLAIN ANALYZE", "BEGIN",
        "COMMIT", "ROLLBACK", "SET", "SHOW", "GRANT", "REVOKE", "VACUUM", "ANALYZE", "COPY", "VALUES", "TABLE", "CALL", "DO", "COMMENT ON",
        "REFRESH MATERIALIZED VIEW", "MERGE INTO", "LISTEN", "NOTIFY", "PREPARE", "EXECUTE", "DEALLOCATE", "DECLARE", "FETCH", "CLOSE", "LOCK TABLE",
        "REINDEX", "CLUSTER", "CHECKPOINT", "DISCARD ALL", "RESET", "SAVEPOINT", "RELEASE SAVEPOINT", "START TRANSACTION",
    ]

    /// The options a statement takes in parentheses after its first word.
    private static let options: [String: [String]] = [
        "explain": ["ANALYZE", "VERBOSE", "BUFFERS", "COSTS", "SETTINGS", "WAL", "TIMING", "SUMMARY", "MEMORY", "SERIALIZE", "GENERIC_PLAN",
                    "FORMAT JSON", "FORMAT TEXT", "FORMAT YAML", "FORMAT XML"],
        "vacuum": ["FULL", "FREEZE", "VERBOSE", "ANALYZE", "DISABLE_PAGE_SKIPPING", "SKIP_LOCKED", "INDEX_CLEANUP", "PROCESS_MAIN", "PROCESS_TOAST",
                   "TRUNCATE", "PARALLEL", "BUFFER_USAGE_LIMIT"],
        "analyze": ["VERBOSE", "SKIP_LOCKED", "BUFFER_USAGE_LIMIT"],
    ]

    private static let copyOptions = ["FORMAT csv", "FORMAT text", "FORMAT binary", "HEADER", "DELIMITER", "NULL", "DEFAULT", "QUOTE", "ESCAPE",
                                      "FORCE_QUOTE", "FORCE_NOT_NULL", "FORCE_NULL", "ENCODING", "FREEZE", "ON_ERROR"]

    /// The keywords that follow a statement's first words.
    private static let followers: [String: [String]] = [
        "create": ["TABLE", "VIEW", "MATERIALIZED VIEW", "INDEX", "UNIQUE INDEX", "SCHEMA", "SEQUENCE", "FUNCTION", "PROCEDURE", "TRIGGER", "TYPE",
                   "DOMAIN", "EXTENSION", "ROLE", "DATABASE", "POLICY", "OR REPLACE", "TEMP TABLE", "UNLOGGED TABLE", "RULE", "PUBLICATION",
                   "SUBSCRIPTION", "SERVER", "FOREIGN TABLE", "EVENT TRIGGER", "AGGREGATE", "STATISTICS", "TABLESPACE"],
        "replace": ["VIEW", "FUNCTION", "PROCEDURE", "TRIGGER", "RULE", "AGGREGATE"],
        "drop": ["TABLE", "VIEW", "MATERIALIZED VIEW", "INDEX", "SCHEMA", "SEQUENCE", "FUNCTION", "PROCEDURE", "TRIGGER", "TYPE", "DOMAIN",
                 "EXTENSION", "ROLE", "DATABASE", "POLICY", "OWNED BY", "RULE", "PUBLICATION", "SUBSCRIPTION", "SERVER", "FOREIGN TABLE"],
        "alter": ["TABLE", "VIEW", "MATERIALIZED VIEW", "INDEX", "SCHEMA", "SEQUENCE", "FUNCTION", "PROCEDURE", "TYPE", "DOMAIN", "EXTENSION", "ROLE",
                  "DATABASE", "DEFAULT PRIVILEGES", "SYSTEM", "FOREIGN TABLE", "PUBLICATION", "SUBSCRIPTION", "SERVER"],
        "insert": ["INTO"], "delete": ["FROM"], "merge": ["INTO"],
        "grant": ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER", "USAGE", "CREATE", "CONNECT", "TEMPORARY", "EXECUTE",
                  "ALL PRIVILEGES"],
        "revoke": ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER", "USAGE", "CREATE", "CONNECT", "TEMPORARY", "EXECUTE",
                   "ALL PRIVILEGES", "GRANT OPTION FOR"],
        "begin": ["TRANSACTION", "ISOLATION LEVEL", "READ ONLY", "READ WRITE"],
        "start": ["TRANSACTION"],
        "rollback": ["TO SAVEPOINT", "PREPARED"],
        "set": ["search_path", "statement_timeout", "lock_timeout", "work_mem", "TIME ZONE", "ROLE", "SESSION AUTHORIZATION", "TRANSACTION", "LOCAL",
                "SESSION", "application_name", "client_encoding"],
        "show": ["ALL", "search_path", "server_version", "TimeZone", "statement_timeout", "work_mem", "max_connections", "data_directory"],
        "refresh": ["MATERIALIZED VIEW"],
        "comment": ["ON"],
        "discard": ["ALL", "PLANS", "SEQUENCES", "TEMPORARY"],
        "vacuum": ["FULL", "VERBOSE", "ANALYZE", "FREEZE"],
        "reindex": ["TABLE", "INDEX", "SCHEMA", "DATABASE", "SYSTEM"],
        "lock": ["TABLE"],
    ]
}

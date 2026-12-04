import Foundation

/// Completions for T-SQL: what fits where the cursor is, from the database’s catalog as far as it’s loaded and from the
/// script itself.
///
/// - After FROM, JOIN, APPLY, INTO, UPDATE, MERGE, USING, TABLE and REFERENCES: tables, views and synonyms (bare in the
///   default schemas, else after their schema), schemas, databases, and the script’s common table expressions,
///   temporary tables and table variables; table-valued functions after FROM, JOIN and APPLY.
/// - After a dot: an alias’s or a table’s columns (`o.` → the columns of `orders o`), a schema’s objects and functions,
///   a database’s schemas (`shop.`) or its objects (`shop.dbo.`, `shop..`); `sys.` and `INFORMATION_SCHEMA.` offer
///   SQL Server’s catalog views.
/// - After EXEC: procedures, the database’s and SQL Server’s; after its name, the procedure’s parameters.
/// - `@` offers the batch’s variables and a module’s parameters; `@@`, SQL Server’s globals.
/// - Types after a variable in DECLARE, after CAST’s AS, and for a column in a table’s definition; object kinds after
///   CREATE, ALTER and DROP; statements at the start of one.
/// - Elsewhere, the columns of the statement’s tables (bare unless two share the name, then after their alias), common
///   table expressions’ and derived tables’ columns, variables, built-in functions and keywords; ORDER BY adds the
///   select list’s aliases.
///
/// Names that need brackets come with them, except after an open `[`. Nothing is offered inside a comment, a string or a
/// number. Kinds: `.collection` for tables, views and the like, `.database` for schemas and databases, `.field` for
/// columns and variables, `.method` for functions and procedures, `.keyword` for keywords and types.
struct TSQLCompleter {
    /// A table the statement reads or writes, with how it’s referred to.
    private struct Source {
        /// The name the statement refers to it by: its alias, or its own name.
        var alias: String
        /// The catalog’s object, when it’s one.
        var object: RelationalObject?
        /// Its columns when the script says them (a common table expression, a derived table, a temporary table, a table
        /// variable); nil to ask the catalog.
        var columns: [String]?
    }

    private let source: TSQLSource
    private let list: TSQLTokenList
    private let units: [UInt16]
    private let cursor: Int
    private let catalog: RelationalCompletionCatalog
    /// The server’s major version, to leave out functions it doesn’t have; nil when not connected or in the cloud.
    private let majorVersion: Int?
    /// What ends the quoted name the cursor may be in: `"`, or `]`.
    private let closing: Unicode.Scalar

    init(script: String, cursor: Int, catalog: RelationalCompletionCatalog, majorVersion: Int?) {
        source = TSQLSource(script)
        list = TSQLTokenList(source)
        units = source.units
        self.cursor = min(max(cursor, 0), source.units.count)
        self.catalog = catalog
        self.majorVersion = majorVersion
        let position = self.cursor
        closing = source.tokens.last { $0.range.location < position }?.kind == .quoted ? "\"" : "]"
    }

    // MARK: Completing

    func completions() -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        let empty = (ShellCompletions(range: NSRange(location: cursor, length: 0), items: []), [RelationalObjectRef]())
        // The partial word, and what the cursor is inside.
        var range = NSRange(location: cursor, length: 0)
        var partial = ""
        var inBrackets = false
        if let token = source.tokens.last(where: { $0.range.location < cursor }), cursor < token.end || (cursor == token.end && token.isUnterminated)
            || (cursor == token.end && token.kind == .comment && source.text(of: token).unicodeScalars.first == "-") {
            switch token.kind {
            case .comment, .string, .nationalString, .number, .binary, .directive:
                return empty
            case .bracketed, .quoted:
                inBrackets = true
                range = NSRange(location: token.range.location + 1, length: cursor - token.range.location - 1)
                partial = source.text(range)
            case .word, .variable, .globalVariable:
                range = NSRange(location: token.range.location, length: cursor - token.range.location)
                partial = source.text(range)
            default:
                break
            }
        } else if let token = source.tokens.last(where: { $0.end == cursor }) {
            switch token.kind {
            case .word, .variable, .globalVariable:
                range = token.range
                partial = source.text(of: token)
            case .unknown where source.text(of: token) == "@":
                // A variable’s name being started.
                range = token.range
                partial = "@"
            case .number, .binary:
                return empty
            default:
                break
            }
        }
        // The tokens before the partial word, and the statement they’re in.
        guard let lastBefore = (0..<list.count).last(where: { (list.token($0)?.end ?? Int.max) <= range.location }) else {
            return (ShellCompletions(range: range, items: filter(statementStart(), by: partial)), [])
        }
        let batch = list.batches.first { $0.contains(lastBefore) } ?? list.batches.last ?? 0..<0
        let statements = TSQLStatementParser(list: list).statements(in: batch)
        let statement = innermostStatement(in: statements, at: lastBefore)
        let start = statement?.positions.lowerBound ?? batch.lowerBound
        let statementRange = start..<(statement?.positions.upperBound ?? batch.upperBound)
        let sources = self.sources(in: statementRange, statements: statements, batch: batch)

        var missing: [RelationalObjectRef] = []
        func columns(of source: Source) -> [(String, String)] {
            if let names = source.columns { return names.map { ($0, "") } }
            guard let object = source.object else { return [] }
            guard let columns = catalog.columns[object.ref] else {
                if !missing.contains(object.ref) { missing.append(object.ref) }
                return []
            }
            return columns.map { ($0.name, $0.type.name) }
        }

        let items: [ShellCompletion]
        if partial.hasPrefix("@@") {
            items = TSQLVocabulary.globals.map { ShellCompletion(text: $0.name, kind: .field, detail: $0.detail) }
        } else if partial.hasPrefix("@") {
            items = variables(in: batch, before: range.location)
        } else if list.isMark(lastBefore, ".") {
            items = members(of: qualifier(endingAt: lastBefore - 1), sources: sources, context: tableContext(at: lastBefore - 1, start: start),
                            inBrackets: inBrackets, columns: columns)
        } else if let context = tableContext(at: lastBefore, start: start) {
            items = tables(context: context, statements: statements, batch: batch, inBrackets: inBrackets)
        } else if list.isWord(lastBefore, "exec") || list.isWord(lastBefore, "execute") || (list.isMark(lastBefore, "=") && isReturnStatus(lastBefore)) {
            items = procedures()
        } else if let kinds = objectKinds(after: lastBefore) {
            items = kinds
        } else if isTypePosition(after: lastBefore, start: start) {
            items = TSQLVocabulary.types.map { ShellCompletion(text: $0.name, kind: .keyword, detail: $0.detail) }
        } else if let target = insertColumnTarget(before: lastBefore, start: start) {
            items = columns(of: target).map { ShellCompletion(text: quoted($0.0, inBrackets: inBrackets), kind: .field, detail: $0.1.isEmpty ? nil : $0.1) }
        } else if let procedure = procedureArguments(start: start, last: lastBefore) {
            items = procedure + variables(in: batch, before: range.location)
        } else if isStatementStart(lastBefore, start: start) {
            items = statementStart()
        } else {
            var offered: [ShellCompletion] = []
            let sourceColumns = sources.map { ($0, columns(of: $0)) }
            var counts: [String: Int] = [:]
            for (_, columns) in sourceColumns { for column in Set(columns.map { $0.0.lowercased() }) { counts[column, default: 0] += 1 } }
            for (source, columns) in sourceColumns {
                for (name, type) in columns {
                    let text = counts[name.lowercased(), default: 0] > 1 && !inBrackets
                        ? quoted(source.alias, inBrackets: false) + "." + quoted(name, inBrackets: false) : quoted(name, inBrackets: inBrackets)
                    offered.append(ShellCompletion(text: text, kind: .field, detail: type.isEmpty ? source.alias : type))
                }
            }
            if isOrderBy(lastBefore, start: start) { offered += selectAliases(in: statementRange).map { ShellCompletion(text: $0, kind: .field, detail: "alias") } }
            if !inBrackets {
                offered += variables(in: batch, before: range.location)
                offered += functions()
                offered += Self.expressionKeywords.map { ShellCompletion(text: $0, kind: .keyword) }
            }
            items = offered
        }
        return (ShellCompletions(range: range, items: filter(items, by: partial)), missing)
    }

    // MARK: Contexts

    /// The innermost simple statement holding `position`, or the compound one’s condition.
    private func innermostStatement(in statements: [TSQLStatement], at position: Int) -> TSQLStatement? {
        guard let statement = statements.last(where: { $0.positions.lowerBound <= position }) else { return nil }
        if let condition = statement.condition, condition.contains(position) || condition.upperBound == position + 1 {
            return TSQLStatement(kind: .simple, positions: condition, keyword: "")
        }
        let inner = statement.children + statement.otherChildren
        if statement.kind != .simple, let child = innermostStatement(in: inner, at: position), child.positions.contains(position) || position >= child.positions.lowerBound {
            return child
        }
        return statement
    }

    /// What kind of table goes after the token at `position`: a table to read (FROM, JOIN, APPLY, USING), or one to
    /// write or name (INTO, UPDATE, MERGE, TABLE, REFERENCES); nil when a table doesn’t go there.
    private enum TableContext { case read, write }

    private func tableContext(at position: Int, start: Int) -> TableContext? {
        guard position >= start else { return nil }
        if let word = list.word(position) {
            switch word {
            case "from", "join", "apply", "using":
                return list.isWord(position - 1, "delete") ? .write : .read
            case "into", "update", "merge", "references":
                return .write
            case "table":
                return list.isWord(position - 1, "create") ? nil : .write
            default:
                return nil
            }
        }
        // The next table of a FROM list.
        if list.isMark(position, ",") {
            var current = position - 1
            var depth = 0
            while current >= start {
                if list.isMark(current, ")") { depth += 1 } else if list.isMark(current, "(") {
                    if depth == 0 { return nil }
                    depth -= 1
                } else if depth == 0, let word = list.word(current) {
                    if word == "from" { return .read }
                    if ["select", "where", "on", "group", "order", "having", "set", "values", "join"].contains(word) { return nil }
                }
                current -= 1
            }
        }
        return nil
    }

    private func isReturnStatus(_ position: Int) -> Bool {
        list.token(position - 1)?.kind == .variable && (list.isWord(position - 2, "exec") || list.isWord(position - 2, "execute"))
    }

    private func objectKinds(after position: Int) -> [ShellCompletion]? {
        guard ["create", "alter", "drop"].contains(list.word(position) ?? "") else { return nil }
        return TSQLVocabulary.objectKinds.map { ShellCompletion(text: $0, kind: .keyword) }
    }

    /// Whether a type goes after the token at `position`: a variable being declared, CAST’s AS, a column’s name in a
    /// table’s definition, RETURNS.
    private func isTypePosition(after position: Int, start: Int) -> Bool {
        guard let token = list.token(position) else { return false }
        if token.kind == .variable {
            return list.isWord(start, "declare") || list.word(start).map { ["create", "alter"].contains($0) } == true
        }
        if list.isWord(position, "returns") { return true }
        if list.isWord(position, "as") {
            var depth = 0
            var current = position - 1
            while current >= start {
                if list.isMark(current, ")") { depth += 1 } else if list.isMark(current, "(") {
                    if depth == 0 { return ["cast", "try_cast"].contains(list.word(current - 1) ?? "") }
                    depth -= 1
                }
                current -= 1
            }
            return false
        }
        // A column’s name right after `(` or `,` of CREATE TABLE … ( or DECLARE @t TABLE (.
        guard list.isName(position), list.isMark(position - 1, "(") || list.isMark(position - 1, ",") else { return false }
        var depth = 0
        var current = position - 1
        while current >= start {
            if list.isMark(current, ")") { depth += 1 } else if list.isMark(current, "(") {
                if depth == 0 {
                    var before = current - 1
                    while list.isName(before) || list.isMark(before, ".") { before -= 1 }
                    return list.isWord(before, "table") || list.isWord(current - 1, "table")
                }
                depth -= 1
            }
            current -= 1
        }
        return false
    }

    /// The table of `INSERT [INTO] t (` when the cursor is in its column list.
    private func insertColumnTarget(before position: Int, start: Int) -> Source? {
        guard list.isWord(start, "insert") else { return nil }
        var open = position
        var depth = 0
        while open >= start {
            if list.isMark(open, ")") { depth += 1 } else if list.isMark(open, "(") {
                if depth == 0 { break }
                depth -= 1
            }
            open -= 1
        }
        guard open > start, list.isMark(open, "("), list.isMark(position, "(") || list.isMark(position, ",") else { return nil }
        var nameStart = open - 1
        while nameStart > start, list.isMark(nameStart - 1, ".") { nameStart -= 2 }
        guard list.isWord(nameStart - 1, "into") || list.isWord(nameStart - 1, "insert") else { return nil }
        let parts = nameParts(nameStart..<open)
        if let found = resolve(parts) { return Source(alias: found.ref.name, object: found, columns: nil) }
        return nil
    }

    /// The parameters of the procedure an EXEC calls, when the cursor is in its arguments, not yet named.
    private func procedureArguments(start: Int, last: Int) -> [ShellCompletion]? {
        guard list.isWord(start, "exec") || list.isWord(start, "execute"), list.isMark(last, ",") || last > start + 1 else { return nil }
        var name = start + 1
        if list.token(name)?.kind == .variable, list.isMark(name + 1, "=") { name += 2 }
        var end = name
        while list.isName(end) || list.token(end)?.kind == .word {
            end += 1
            guard list.isMark(end, ".") else { break }
            end += 1
        }
        guard end > name, last >= end - 1, list.isMark(last, ",") || last == end - 1 else { return nil }
        guard let signature = SQLServerSignatures.signature(named: list.text(name..<end), catalog: catalog), signature.isProcedure else { return nil }
        return signature.parameters.filter { $0.name.hasPrefix("@") }.map { ShellCompletion(text: $0.name + " = ", kind: .field, detail: $0.text) }
    }

    /// Whether a statement starts after the token at `position`.
    private func isStatementStart(_ position: Int, start: Int) -> Bool {
        if list.isMark(position, ";") { return true }
        guard let word = list.word(position) else { return false }
        if ["begin", "else", "try", "catch"].contains(word) { return true }
        return word == "as" && list.word(start).map { ["create", "alter"].contains($0) } == true && position > start + 2
            && TSQLStatementParser(list: list).moduleKind(at: start) != nil
    }

    private func isOrderBy(_ position: Int, start: Int) -> Bool {
        var current = position
        while current >= start {
            if let word = list.word(current) {
                if word == "by" { return list.isWord(current - 1, "order") }
                if ["select", "from", "where", "group", "having", "on"].contains(word) { return false }
            }
            current -= 1
        }
        return false
    }

    // MARK: Offers

    private func statementStart() -> [ShellCompletion] {
        TSQLVocabulary.statementKeywords.map { ShellCompletion(text: $0, kind: .keyword) }
    }

    /// Keywords that fit inside a statement.
    private static let expressionKeywords: [String] = [
        "AND", "OR", "NOT", "IN", "IS NULL", "IS NOT NULL", "LIKE", "BETWEEN", "EXISTS", "CASE", "WHEN", "THEN", "ELSE", "END", "AS", "DISTINCT", "TOP",
        "FROM", "WHERE", "GROUP BY", "HAVING", "ORDER BY", "ASC", "DESC", "JOIN", "INNER JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN", "CROSS JOIN",
        "CROSS APPLY", "OUTER APPLY", "ON", "UNION", "UNION ALL", "EXCEPT", "INTERSECT", "OFFSET", "FETCH NEXT", "ROWS ONLY", "OVER", "PARTITION BY",
        "WITH", "NULL", "INTO", "VALUES", "SET", "OUTPUT", "OPTION", "COLLATE",
    ]

    private func functions() -> [ShellCompletion] {
        let builtIn = TSQLVocabulary.functions.filter { routine in
            guard let since = routine.since, let majorVersion else { return true }
            return majorVersion >= since
        }.map { routine in
            ShellCompletion(text: routine.name, kind: .method, detail: SQLServerSignatures.signature(of: routine, isProcedure: false).label)
        }
        let own = catalog.routines.filter { $0.kind != .procedure }.map { routine -> ShellCompletion in
            let name = isDefaultSchema(routine.schema) ? quoted(routine.name, inBrackets: false)
                : quoted(routine.schema, inBrackets: false) + "." + quoted(routine.name, inBrackets: false)
            return ShellCompletion(text: name, kind: .method, detail: SQLServerSignatures.signature(of: routine).label)
        }
        return own + builtIn
    }

    private func procedures() -> [ShellCompletion] {
        let own = catalog.routines.filter { $0.kind == .procedure }.map { routine -> ShellCompletion in
            let name = isDefaultSchema(routine.schema) ? quoted(routine.name, inBrackets: false)
                : quoted(routine.schema, inBrackets: false) + "." + quoted(routine.name, inBrackets: false)
            return ShellCompletion(text: name, kind: .method, detail: SQLServerSignatures.signature(of: routine).label)
        }
        let system = TSQLVocabulary.systemProcedures.map {
            ShellCompletion(text: $0.name, kind: .method, detail: SQLServerSignatures.signature(of: $0, isProcedure: true).label)
        }
        return own + system
    }

    /// Tables, views and the like, the script’s own tables, schemas and databases.
    private func tables(context: TableContext, statements: [TSQLStatement], batch: Range<Int>, inBrackets: Bool) -> [ShellCompletion] {
        var items: [ShellCompletion] = []
        for name in commonTableExpressions(in: statements).map(\.name) { items.append(ShellCompletion(text: quoted(name, inBrackets: false), kind: .collection, detail: "common table expression")) }
        for table in temporaryTables().values.map(\.name).sorted() { items.append(ShellCompletion(text: table, kind: .collection, detail: "temporary table")) }
        for variable in tableVariables(in: batch).keys.sorted() { items.append(ShellCompletion(text: variable, kind: .collection, detail: "table variable")) }
        for object in catalog.objects where object.ref.database.isEmpty || catalog.database.isEmpty || object.ref.database.caseInsensitiveCompare(catalog.database) == .orderedSame {
            guard object.kind != .sequence else { continue }
            let name = isDefaultSchema(object.ref.schema) ? quoted(object.ref.name, inBrackets: inBrackets)
                : quoted(object.ref.schema, inBrackets: inBrackets) + "." + quoted(object.ref.name, inBrackets: inBrackets)
            items.append(ShellCompletion(text: name, kind: .collection, detail: object.kind.displayName.lowercased()))
        }
        if context == .read {
            for routine in catalog.routines where routine.kind == .tableFunction {
                let name = isDefaultSchema(routine.schema) ? quoted(routine.name, inBrackets: false)
                    : quoted(routine.schema, inBrackets: false) + "." + quoted(routine.name, inBrackets: false)
                items.append(ShellCompletion(text: name, kind: .method, detail: SQLServerSignatures.signature(of: routine).label))
            }
            items += TSQLVocabulary.functions.filter(\.isTableValued).map {
                ShellCompletion(text: $0.name, kind: .method, detail: SQLServerSignatures.signature(of: $0, isProcedure: false).label)
            }
        }
        items += catalog.schemas.map { ShellCompletion(text: quoted($0, inBrackets: false), kind: .database, detail: "schema") }
        items += catalog.databases.map { ShellCompletion(text: quoted($0, inBrackets: false), kind: .database, detail: "database") }
        return items
    }

    /// What follows `qualifier.`: columns of an alias or a table, objects of a schema, schemas or objects of a database.
    private func members(of qualifier: [String], sources: [Source], context: TableContext?, inBrackets: Bool,
                         columns: (Source) -> [(String, String)]) -> [ShellCompletion] {
        guard let last = qualifier.last else { return [] }
        let lowered = last.lowercased()
        if qualifier.count == 1, context == nil, let source = sources.first(where: { $0.alias.lowercased() == lowered }) {
            return columns(source).map { ShellCompletion(text: quoted($0.0, inBrackets: inBrackets), kind: .field, detail: $0.1.isEmpty ? nil : $0.1) }
        }
        if qualifier.count == 1, lowered == "sys" {
            return TSQLVocabulary.systemViews.map { ShellCompletion(text: $0.name, kind: $0.isFunction ? .method : .collection, detail: $0.isFunction ? "function" : "view") }
        }
        if qualifier.count == 1, lowered == "information_schema" {
            return TSQLVocabulary.informationSchemaViews.map { ShellCompletion(text: $0, kind: .collection, detail: "view") }
        }
        var items: [ShellCompletion] = []
        let database: String?
        let schema: String?
        switch qualifier.count {
        case 1:
            if catalog.schemas.contains(where: { $0.caseInsensitiveCompare(last) == .orderedSame }) {
                database = nil
                schema = last
            } else if catalog.databases.contains(where: { $0.caseInsensitiveCompare(last) == .orderedSame }) {
                // A database’s schemas.
                let objects = Self.writtenFirst(catalog.objects.filter { $0.ref.database.caseInsensitiveCompare(last) == .orderedSame }, as: last) { $0.ref.database }
                let known = Set(objects.map(\.ref.schema))
                let schemas = Self.names(last, catalog.database, among: catalog.databases) ? catalog.schemas : Array(known.union(["dbo"])).sorted()
                return schemas.map { ShellCompletion(text: quoted($0, inBrackets: inBrackets), kind: .database, detail: "schema") }
            } else {
                database = nil
                schema = last
            }
        default:
            database = qualifier[qualifier.count - 2]
            schema = last.isEmpty ? (catalog.defaultSchemas.first ?? "dbo") : last
        }
        let objects = catalog.objects.filter { object in
            guard object.ref.schema.caseInsensitiveCompare(schema ?? "") == .orderedSame else { return false }
            if let database, !database.isEmpty, object.ref.database.caseInsensitiveCompare(database) != .orderedSame,
               !(object.ref.database.isEmpty && database.caseInsensitiveCompare(catalog.database) == .orderedSame) {
                return false
            }
            return true
        }
        for object in Self.writtenFirst(objects, as: schema ?? "", { $0.ref.schema }) {
            items.append(ShellCompletion(text: quoted(object.ref.name, inBrackets: inBrackets), kind: .collection, detail: object.kind.displayName.lowercased()))
        }
        if database == nil {
            let routines = catalog.routines.filter { $0.schema.caseInsensitiveCompare(schema ?? "") == .orderedSame }
            for routine in Self.writtenFirst(routines, as: schema ?? "", { $0.schema }) {
                guard context == nil || routine.kind == .tableFunction || routine.kind == .procedure else { continue }
                items.append(ShellCompletion(text: quoted(routine.name, inBrackets: inBrackets), kind: .method, detail: SQLServerSignatures.signature(of: routine).label))
            }
        }
        return items
    }

    // MARK: Names

    /// Of `candidates`, which match a typed name ignoring case as the usual collations do, those whose name (`name`) is
    /// written as `typed` is, scalar by scalar, when there are any; else all of them. Under a binary collation two names
    /// that differ only in how an accent is written, or in case, are two, and the one written as typed is the one meant.
    private static func writtenFirst<T>(_ candidates: [T], as typed: String, _ name: (T) -> String) -> [T] {
        let written = candidates.filter { ScalarName.same(name($0), typed) }
        return written.isEmpty ? candidates : written
    }

    /// Whether `typed` names `name`, one of `names`: written as it is, scalar by scalar; or, when none of `names` is
    /// written as typed, the same ignoring case, as the usual collations take it.
    private static func names(_ typed: String, _ name: String, among names: [String]) -> Bool {
        if ScalarName.same(typed, name) { return true }
        guard !names.contains(where: { ScalarName.same($0, typed) }) else { return false }
        return typed.caseInsensitiveCompare(name) == .orderedSame
    }

    /// The batch’s variables (declared, or a module’s parameters) declared before `location`.
    private func variables(in batch: Range<Int>, before location: Int) -> [ShellCompletion] {
        var seen: Set<String> = []
        var items: [ShellCompletion] = []
        let statements = TSQLStatementParser(list: list).statements(in: batch)
        let declared = TSQLTokenClassifier.declaredVariables(in: statements, list: list)
        for position in batch {
            guard let token = list.token(position), token.end < location, token.kind == .variable else { continue }
            let name = list.text(position..<(position + 1))
            guard declared.contains(name.lowercased()), seen.insert(name.lowercased()).inserted else { continue }
            var detail = "variable"
            if let type = list.word(position + 1), TSQLVocabulary.typeNames.contains(type) { detail = type }
            items.append(ShellCompletion(text: name, kind: .field, detail: detail))
        }
        return items
    }

    // MARK: The statement’s tables

    /// The tables a statement reads or writes, with their aliases: FROM and JOIN sources, UPDATE’s, INSERT’s, DELETE’s
    /// and MERGE’s targets, derived tables and common table expressions.
    private func sources(in range: Range<Int>, statements: [TSQLStatement], batch: Range<Int>) -> [Source] {
        var result: [Source] = []
        let ctes = commonTableExpressions(in: statements)
        let temporary = temporaryTables()
        let variables = tableVariables(in: batch)
        var position = range.lowerBound
        while position < range.upperBound {
            guard let word = list.word(position), ["from", "join", "apply", "update", "into", "merge", "using", "delete"].contains(word) else {
                position += 1
                continue
            }
            var current = position + 1
            if word == "delete", list.isWord(current, "from") { current += 1 }
            while current < range.upperBound {
                if list.isWord(current, "top"), list.isMark(current + 1, "(") { current = list.closing(current + 1, limit: range.upperBound) + 1 }
                if list.isMark(current, "(") {
                    // A derived table: its select list’s names are its columns.
                    let close = list.closing(current, limit: range.upperBound)
                    var after = close + 1
                    if list.isWord(after, "as") { after += 1 }
                    if list.isWord(current + 1, "select"), list.isName(after) {
                        result.append(Source(alias: list.source.name(list.token(after)!) ?? "", object: nil, columns: selectAliases(in: (current + 1)..<close)))
                    }
                    current = after + 1
                } else if list.token(current)?.kind == .variable {
                    let name = list.text(current..<(current + 1))
                    var after = current + 1
                    if list.isWord(after, "as") { after += 1 }
                    let alias = list.isName(after) && !isClauseWord(after) ? list.source.name(list.token(after)!) ?? name : name
                    result.append(Source(alias: alias, object: nil, columns: variables[name.lowercased()] ?? variables[name] ?? []))
                    current = after
                } else if let name = dottedName(at: current, limit: range.upperBound) {
                    let parts = nameParts(name)
                    var after = name.upperBound
                    if list.isMark(after, "(") { after = list.closing(after, limit: range.upperBound) + 1 }
                    if list.isWord(after, "with"), list.isMark(after + 1, "(") { after = list.closing(after + 1, limit: range.upperBound) + 1 }
                    if list.isWord(after, "as") { after += 1 }
                    var alias = parts.last ?? ""
                    if list.isName(after), !isClauseWord(after), let name = list.source.name(list.token(after)!) {
                        alias = name
                        after += 1
                    }
                    if parts.count == 1, let cte = ctes.first(where: { $0.name.caseInsensitiveCompare(parts[0]) == .orderedSame }) {
                        result.append(Source(alias: alias, object: nil, columns: cte.columns))
                    } else if let last = parts.last, last.hasPrefix("#") {
                        result.append(Source(alias: alias, object: nil, columns: temporary[last.lowercased()]?.columns ?? []))
                    } else if let object = resolve(parts) {
                        result.append(Source(alias: alias, object: object, columns: nil))
                    }
                    current = after
                } else {
                    break
                }
                guard word == "from", list.isMark(current, ",") else { break }
                current += 1
            }
            position = max(position + 1, current)
        }
        return result
    }

    /// Words that end a table reference rather than alias it.
    private func isClauseWord(_ position: Int) -> Bool {
        guard let word = list.word(position) else { return false }
        return TSQLVocabulary.reservedKeywords.contains(word) || ["cross", "outer", "apply", "pivot", "unpivot", "option", "window"].contains(word)
    }

    /// The common table expressions the statements define: their names and columns.
    private func commonTableExpressions(in statements: [TSQLStatement]) -> [(name: String, columns: [String])] {
        var result: [(name: String, columns: [String])] = []
        let parser = TSQLStatementParser(list: list)
        for statement in statements.flatMap(\.simpleStatements) where statement.keyword == "with" {
            var position = statement.positions.lowerBound + 1
            guard parser.startsCommonTableExpression(at: position - 1) else { continue }
            while position < statement.positions.upperBound, list.isName(position), let name = list.source.name(list.token(position)!) {
                position += 1
                var columns: [String] = []
                if list.isMark(position, "(") {
                    let close = list.closing(position, limit: statement.positions.upperBound)
                    columns = ((position + 1)..<close).filter { list.isName($0) }.compactMap { list.source.name(list.token($0)!) }
                    position = close + 1
                }
                guard list.isWord(position, "as"), list.isMark(position + 1, "(") else { break }
                let close = list.closing(position + 1, limit: statement.positions.upperBound)
                if columns.isEmpty { columns = selectAliases(in: (position + 2)..<close) }
                result.append((name, columns))
                position = close + 1
                guard list.isMark(position, ",") else { break }
                position += 1
            }
        }
        return result
    }

    /// The temporary tables the script makes, by name in lower case, with their columns: CREATE TABLE #t (…) and
    /// SELECT … INTO #t.
    private func temporaryTables() -> [String: (name: String, columns: [String])] {
        var tables: [String: (name: String, columns: [String])] = [:]
        for position in 0..<list.count {
            guard let name = list.word(position + 1), name.hasPrefix("#") else { continue }
            let written = list.text((position + 1)..<(position + 2))
            if list.isWord(position, "table"), list.isWord(position - 1, "create"), list.isMark(position + 2, "(") {
                tables[name] = (written, columnDefinitions(from: position + 2))
            } else if list.isWord(position, "into"), let select = selectStart(before: position) {
                tables[name] = (written, selectAliases(in: (select + 1)..<position))
            }
        }
        return tables
    }

    /// The table variables a batch declares, with their columns.
    private func tableVariables(in batch: Range<Int>) -> [String: [String]] {
        var variables: [String: [String]] = [:]
        for position in batch where list.token(position)?.kind == .variable {
            var after = position + 1
            if list.isWord(after, "as") { after += 1 }
            guard list.isWord(after, "table"), list.isMark(after + 1, "("), list.isWord(position - 1, "declare") || list.isMark(position - 1, ",") else { continue }
            variables[list.text(position..<(position + 1)).lowercased()] = columnDefinitions(from: after + 1)
        }
        return variables
    }

    /// The column names of a table definition’s parentheses at `open`: the first name of each item that isn’t a
    /// constraint or an index.
    private func columnDefinitions(from open: Int) -> [String] {
        let close = list.closing(open, limit: list.count)
        var names: [String] = []
        var itemStart = true
        var depth = 0
        for position in (open + 1)..<close {
            if list.isMark(position, "(") { depth += 1 } else if list.isMark(position, ")") { depth -= 1 }
            if depth == 0, list.isMark(position, ",") {
                itemStart = true
                continue
            }
            if itemStart, depth == 0 {
                itemStart = false
                if let word = list.word(position), ["constraint", "primary", "unique", "check", "foreign", "index", "period"].contains(word) { continue }
                if let token = list.token(position), let name = list.source.name(token) { names.append(name) }
            }
        }
        return names
    }

    /// Where the SELECT of a `SELECT … INTO` before `position` starts.
    private func selectStart(before position: Int) -> Int? {
        var current = position - 1
        var depth = 0
        while current >= 0 {
            if list.isMark(current, ")") { depth += 1 } else if list.isMark(current, "(") { depth -= 1 }
            if depth == 0, list.isWord(current, "select") { return current }
            if list.isMark(current, ";") { return nil }
            current -= 1
        }
        return nil
    }

    /// The names a select list gives its columns: aliases, or a column’s own name.
    private func selectAliases(in range: Range<Int>) -> [String] {
        var start = range.lowerBound
        if list.isWord(start, "select") { start += 1 }
        while list.isWord(start, "distinct") || list.isWord(start, "all") { start += 1 }
        if list.isWord(start, "top") { start += list.isMark(start + 1, "(") ? (list.closing(start + 1, limit: range.upperBound) - start + 1) : 2 }
        var names: [String] = []
        var itemStart = start
        var depth = 0
        var position = start
        func item(_ end: Int) {
            guard itemStart < end else { return }
            // `expression AS alias`, `expression alias`, `alias = expression`, or a column.
            if list.isMark(itemStart + 1, "="), let token = list.token(itemStart), let name = list.source.name(token), token.kind != .variable {
                names.append(name)
            } else if end - 1 > itemStart, list.isName(end - 1), let name = list.source.name(list.token(end - 1)!),
                      list.isWord(end - 2, "as") || !list.isMark(end - 2, ".") {
                names.append(name)
            } else if let token = list.token(end - 1), token.kind == .word || token.kind == .bracketed || token.kind == .quoted, let name = list.source.name(token),
                      !TSQLVocabulary.reservedKeywords.contains(name.lowercased()) {
                names.append(name)
            }
        }
        while position < range.upperBound {
            if list.isMark(position, "(") { depth += 1 } else if list.isMark(position, ")") { depth -= 1 }
            if depth == 0 {
                if list.isMark(position, ",") {
                    item(position)
                    itemStart = position + 1
                } else if let word = list.word(position), ["from", "into", "where", "group", "order", "having", "union", "except", "intersect", "option", "for"]
                    .contains(word) {
                    break
                }
            }
            position += 1
        }
        item(position)
        return names
    }

    // MARK: Names

    /// The parts of a dotted name in `range`, unquoted; an empty part for `shop..t`.
    private func nameParts(_ range: Range<Int>) -> [String] {
        var parts: [String] = []
        var expectsName = true
        for position in range {
            if list.isMark(position, ".") {
                if expectsName { parts.append("") }
                expectsName = true
            } else if let token = list.token(position) {
                parts.append(list.source.name(token) ?? list.source.text(of: token))
                expectsName = false
            }
        }
        return parts
    }

    /// The qualifier before a dot, ending at `position`: `o`, `shop.dbo`, or `shop.` (read as `["shop", ""]`).
    private func qualifier(endingAt position: Int) -> [String] {
        var start = position
        while start > 0 {
            if list.isMark(start, ".") {
                guard isNamePart(start - 1) || list.isMark(start - 1, ".") else { break }
            } else {
                guard list.isMark(start - 1, ".") else { break }
            }
            start -= 1
        }
        guard start <= position, isNamePart(start) else { return [] }
        var parts = nameParts(start..<(position + 1))
        if list.isMark(position, ".") { parts.append("") }
        return parts
    }

    /// A dotted name at `start` (`t`, `dbo.t`, `shop.dbo.t`, `shop..t`), as its positions; nil when no name starts there.
    private func dottedName(at start: Int, limit: Int) -> Range<Int>? {
        guard start < limit, isNamePart(start) else { return nil }
        var end = start + 1
        while end < limit, list.isMark(end, ".") {
            end += 1
            if end < limit, isNamePart(end) { end += 1 } else if !list.isMark(end, ".") { break }
        }
        return start..<end
    }

    /// Whether the token at `position` can be part of a dotted name.
    private func isNamePart(_ position: Int) -> Bool {
        guard let token = list.token(position) else { return false }
        if token.kind == .word { return !TSQLVocabulary.reservedKeywords.contains(list.word(position) ?? "") }
        return [.bracketed, .quoted, .scriptVariable].contains(token.kind)
    }

    /// The catalog’s object a dotted name refers to: by schema and name, the default schemas searched for a bare name.
    /// Names match ignoring case, as the usual collations take them; of several, the one written as typed (schema and
    /// name, scalar by scalar) comes first, as a binary collation keeps names apart that differ only in how an accent is
    /// written, or in case.
    private func resolve(_ parts: [String]) -> RelationalObject? {
        guard let name = parts.last, !name.isEmpty else { return nil }
        let matches = catalog.objects.filter { $0.ref.name.caseInsensitiveCompare(name) == .orderedSame }
        func written(_ found: [RelationalObject], schema: String?) -> RelationalObject? {
            let named = Self.writtenFirst(found, as: name) { $0.ref.name }
            return (schema.map { schema in Self.writtenFirst(named, as: schema) { $0.ref.schema } } ?? named).first
        }
        switch parts.count {
        case 1:
            for schema in catalog.defaultSchemas + ["dbo"] {
                if let found = written(matches.filter { $0.ref.schema.caseInsensitiveCompare(schema) == .orderedSame }, schema: nil) { return found }
            }
            return written(matches, schema: nil)
        case 2:
            return written(matches.filter { $0.ref.schema.caseInsensitiveCompare(parts[0]) == .orderedSame }, schema: parts[0])
        default:
            let database = parts[parts.count - 3]
            let schema = parts[parts.count - 2].isEmpty ? (catalog.defaultSchemas.first ?? "dbo") : parts[parts.count - 2]
            return written(matches.filter {
                $0.ref.schema.caseInsensitiveCompare(schema) == .orderedSame
                    && ($0.ref.database.caseInsensitiveCompare(database) == .orderedSame || ($0.ref.database.isEmpty && database.caseInsensitiveCompare(catalog.database) == .orderedSame))
            }, schema: schema)
        }
    }

    private func isDefaultSchema(_ schema: String) -> Bool {
        schema.isEmpty || (catalog.defaultSchemas.isEmpty ? ["dbo"] : catalog.defaultSchemas).contains { $0.caseInsensitiveCompare(schema) == .orderedSame }
    }

    /// A name as it’s inserted: bracketed when it must be; after an open `[` or `"`, without its own, any `]` or `"` in it
    /// doubled so that it can’t end the name.
    private func quoted(_ name: String, inBrackets: Bool) -> String {
        inBrackets ? ScalarText.doubling(closing, in: name) : TSQLText.quoteIdentifier(name)
    }

    /// The candidates that start with the partial word (ignoring brackets and case): those matching its case first, then
    /// the rest, each once; keywords in lower case when the partial word is. Repeats are told apart scalar by scalar, so
    /// two tables or schemas whose names differ only in how an accent is written, which a binary collation keeps apart,
    /// are each offered.
    private func filter(_ candidates: [ShellCompletion], by partial: String) -> [ShellCompletion] {
        var seen: Set<ScalarName> = []
        let lowercaseKeywords = !partial.isEmpty && partial == partial.lowercased() && partial.contains(where: \.isLetter)
        let unique = candidates.compactMap { candidate -> ShellCompletion? in
            var candidate = candidate
            if lowercaseKeywords, candidate.kind == .keyword, candidate.text == candidate.text.uppercased() { candidate.text = candidate.text.lowercased() }
            return seen.insert(ScalarName(candidate.text)).inserted ? candidate : nil
        }
        guard !partial.isEmpty else { return unique }
        func bare(_ text: String) -> String {
            var text = text
            if let dot = text.lastIndex(of: "."), !text.hasSuffix(".") { text = String(text[text.index(after: dot)...]) }
            return text.hasPrefix("[") ? String(text.dropFirst()) : text
        }
        let exact = unique.filter { $0.text.hasPrefix(partial) || bare($0.text).hasPrefix(partial) }
        let lowered = partial.lowercased()
        let loose = unique.filter { candidate in
            !(candidate.text.hasPrefix(partial) || bare(candidate.text).hasPrefix(partial))
                && (candidate.text.lowercased().hasPrefix(lowered) || bare(candidate.text).lowercased().hasPrefix(lowered))
        }
        return exact + loose
    }
}

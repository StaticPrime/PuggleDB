import Foundation

/// Completions for MySQL: what fits where the cursor is, from the catalog as far as it’s loaded and from the script.
///
/// - After FROM, JOIN, INTO, UPDATE, TABLE, DESCRIBE and the like: the tables and views of the database a `USE` before
///   the cursor chose (else the editor’s), bare, and those of other databases after their database; databases; and the
///   statement’s common table expressions.
/// - After a dot: an alias’s or a table’s columns (`o.` → the columns of `orders o`), or a database’s tables, views and
///   functions (`shop.`).
/// - After USE, databases; after CALL, procedures; after SHOW, what SHOW shows; after CREATE, ALTER and DROP, what they
///   act on; types after CAST’s AS, CONVERT’s comma, RETURNS, a declared variable and a column in a table’s definition.
/// - In an INSERT’s column list, the table’s columns.
/// - `@` offers the script’s user variables; `@@`, system variables (Aurora’s own on Aurora), with or without a scope.
/// - At the start of a statement, statements. Elsewhere, the columns of the statement’s tables (after their alias when
///   two share a name), the select list’s aliases after ORDER BY, GROUP BY and HAVING, a stored program’s variables,
///   functions (built-in and the database’s own) and keywords.
///
/// Names that need backticks come with them, except inside an open backtick. Nothing is offered inside a comment, a
/// string or a number. Kinds: `.collection` for tables and views, `.database` for databases, `.field` for columns and
/// variables, `.method` for functions and procedures, `.keyword` for keywords and types.
struct MySQLCompleter {
    /// A table the statement reads or writes, with how it’s referred to.
    private struct Source {
        /// The name the statement refers to it by: its alias, or its own name.
        var alias: String
        /// The catalog’s object, when it’s one.
        var object: RelationalObject?
        /// Its columns when the script says them (a common table expression, a derived table); nil to ask the catalog.
        var columns: [String]?
    }

    private let split: MySQLSplit
    private let list: MySQLTokenList
    private let cursor: Int
    private let catalog: RelationalCompletionCatalog
    private let isAurora: Bool
    /// The session is MariaDB’s: its own words are offered too.
    private var isMariaDB: Bool { split.source.mode.isMariaDB }

    init(script: String, cursor: Int, catalog: RelationalCompletionCatalog, mode: MySQLSyntaxMode, isAurora: Bool) {
        split = MySQLSplit(script, mode: mode)
        list = MySQLTokenList(split)
        self.cursor = min(max(cursor, 0), split.source.units.count)
        self.catalog = catalog
        self.isAurora = isAurora
    }

    // MARK: Completing

    func completions() -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        let empty = (ShellCompletions(range: NSRange(location: cursor, length: 0), items: []), [RelationalObjectRef]())
        let source = split.source
        // The partial word, and what the cursor is inside.
        var range = NSRange(location: cursor, length: 0)
        var partial = ""
        var inBackticks = false
        if let token = source.tokens.last(where: { $0.range.location < cursor }),
           cursor < token.end || (cursor == token.end && (token.isUnterminated || token.kind == .directive
               || (token.kind == .comment && !source.isBlockComment(token)))) {
            switch token.kind {
            case .comment, .string, .nationalString, .number, .hexLiteral, .bitLiteral, .directive, .delimiter:
                return empty
            case .quotedName:
                inBackticks = true
                range = NSRange(location: token.range.location + 1, length: cursor - token.range.location - 1)
                partial = source.text(range)
            case .word, .userVariable, .systemVariable, .introducer, .unknown:
                range = NSRange(location: token.range.location, length: cursor - token.range.location)
                partial = source.text(range)
            default:
                break
            }
        } else if let token = source.tokens.last(where: { $0.end == cursor }) {
            switch token.kind {
            case .word, .userVariable, .systemVariable, .introducer:
                range = token.range
                partial = source.text(of: token)
            case .unknown where ["@", "@@"].contains(source.text(of: token)):
                range = token.range
                partial = source.text(of: token)
            case .number, .hexLiteral, .bitLiteral, .string, .nationalString:
                return empty
            default:
                break
            }
        }
        if partial.hasPrefix("@@") { return (ShellCompletions(range: range, items: filter(systemVariables(partial), by: partial)), []) }
        if partial.hasPrefix("@") { return (ShellCompletions(range: range, items: filter(userVariables(), by: partial)), []) }

        // The code token before the partial word, and the statement it’s in.
        guard let lastBefore = lastPosition(before: range.location) else {
            return (ShellCompletions(range: range, items: filter(statementStarts(), by: partial)), [])
        }
        guard let number = list.statementIndex(of: lastBefore),
              split.statements[number].terminator.map({ split.source.tokens[$0].range.location >= range.location }) ?? true else {
            // After a statement’s semicolon, delimiter or `\G`.
            return (ShellCompletions(range: range, items: filter(statementStarts(), by: partial)), [])
        }
        let statement = list.statements[number]
        let isProgram = split.statements[number].isProgram
        let start = localStart(in: statement, before: lastBefore, isProgram: isProgram)
        if start > lastBefore {
            return (ShellCompletions(range: range, items: filter(statementStarts(), by: partial)), [])
        }
        let end = localEnd(in: statement, from: start)
        let database = currentDatabase(before: statement.lowerBound)
        let sources = self.sources(in: start..<end, database: database)

        var missing: [RelationalObjectRef] = []
        func columns(of source: Source) -> [(name: String, type: String)] {
            if let names = source.columns { return names.map { ($0, "") } }
            guard let object = source.object else { return [] }
            guard let columns = catalog.columns[object.ref] else {
                if !missing.contains(object.ref) { missing.append(object.ref) }
                return []
            }
            return columns.map { ($0.name, $0.type.name) }
        }
        func columnItems(_ source: Source) -> [ShellCompletion] {
            columns(of: source).map { ShellCompletion(text: quoted($0.name, inBackticks: inBackticks), kind: .field, detail: $0.type.isEmpty ? nil : $0.type) }
        }

        let items: [ShellCompletion]
        let previousWord = list.word(lastBefore)
        if list.isMark(lastBefore, ".") {
            let qualifier = self.qualifier(endingAt: lastBefore - 1)
            items = members(of: qualifier, sources: sources, database: database, inBackticks: inBackticks, columns: columnItems)
        } else if isTableContext(lastBefore, start: start) {
            items = tables(database: database, statement: start..<end, inBackticks: inBackticks)
        } else if previousWord == "use", lastBefore == start {
            items = databases(inBackticks: inBackticks)
        } else if previousWord == "call" {
            items = procedures(database: database, inBackticks: inBackticks)
        } else if previousWord == "show", lastBefore == start {
            items = Self.showTargets.map { ShellCompletion(text: $0, kind: .keyword) }
        } else if let kinds = objectKinds(after: lastBefore, start: start) {
            items = kinds.map { ShellCompletion(text: $0, kind: .keyword) }
        } else if isTypePosition(after: lastBefore, start: start) {
            items = (MySQLVocabulary.types + (isMariaDB ? MariaDBVocabulary.types : [])).map { ShellCompletion(text: $0.name, kind: .keyword, detail: $0.detail) }
        } else if let target = insertTarget(before: lastBefore, start: start, sources: sources) {
            items = columnItems(target)
        } else {
            var offered: [ShellCompletion] = []
            let sourceColumns = sources.map { ($0, columns(of: $0)) }
            var counts: [String: Int] = [:]
            for (_, columns) in sourceColumns { for name in Set(columns.map { $0.name.lowercased() }) { counts[name, default: 0] += 1 } }
            for (source, columns) in sourceColumns {
                for column in columns {
                    let shared = counts[column.name.lowercased(), default: 0] > 1 && !inBackticks
                    let text = shared ? quoted(source.alias, inBackticks: false) + "." + quoted(column.name, inBackticks: false) : quoted(column.name, inBackticks: inBackticks)
                    offered.append(ShellCompletion(text: text, kind: .field, detail: column.type.isEmpty ? source.alias : column.type))
                }
            }
            if isAfterOrdering(lastBefore, start: start) {
                offered += selectAliases(in: start..<end).map { ShellCompletion(text: quoted($0, inBackticks: inBackticks), kind: .field, detail: "alias") }
            }
            if isProgram {
                offered += MySQLTokenClassifier.declaredVariables(in: statement, list: list).sorted()
                    .map { ShellCompletion(text: quoted($0, inBackticks: inBackticks), kind: .field, detail: "variable") }
            }
            if !inBackticks {
                offered += functions(database: database)
                offered += (MySQLVocabulary.expressionKeywords + (isMariaDB ? MariaDBVocabulary.expressionKeywords : [])).map { ShellCompletion(text: $0, kind: .keyword) }
            }
            items = offered
        }
        return (ShellCompletions(range: range, items: filter(items, by: partial)), missing)
    }

    // MARK: Where the cursor is

    /// The last code token that ends at or before `location`, by position.
    private func lastPosition(before location: Int) -> Int? {
        var low = 0
        var high = list.count - 1
        var found: Int?
        while low <= high {
            let middle = (low + high) / 2
            if let token = list.token(middle), token.end <= location {
                found = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return found
    }

    /// Where the statement the cursor is in starts: the statement’s start, or, in a stored program’s body, after the
    /// last `;`, BEGIN, THEN, ELSE, DO, LOOP or REPEAT before the cursor.
    private func localStart(in statement: Range<Int>, before position: Int, isProgram: Bool) -> Int {
        guard isProgram else { return statement.lowerBound }
        var current = position
        while current >= statement.lowerBound {
            if list.isMark(current, ";") { return current + 1 }
            if let word = list.word(current), ["begin", "then", "else", "do", "loop", "repeat"].contains(word) { return current + 1 }
            current -= 1
        }
        return statement.lowerBound
    }

    /// Where the statement that starts at `start` ends: the statement’s end, or a `;` in a stored program’s body.
    private func localEnd(in statement: Range<Int>, from start: Int) -> Int {
        var current = start
        while current < statement.upperBound, !list.isMark(current, ";") { current += 1 }
        return current
    }

    /// The database bare names belong to at `position`: the last `USE` before it, else the editor’s.
    private func currentDatabase(before position: Int) -> String {
        var database = catalog.database
        for statement in list.statements where statement.upperBound <= position && !statement.isEmpty {
            guard list.isWord(statement.lowerBound, "use"), let name = list.name(statement.lowerBound + 1) else { continue }
            database = name
        }
        return database
    }

    /// Whether a table’s name goes after the token at `position`: after FROM, JOIN, INTO, UPDATE, TABLE (not CREATE
    /// TABLE’s new name), DESCRIBE, or a comma in a FROM list.
    private func isTableContext(_ position: Int, start: Int) -> Bool {
        if let word = list.word(position) {
            switch word {
            case "from", "join", "straight_join", "into", "update", "references":
                return true
            case "table", "tables":
                if word == "table", list.isWord(start, "create") { return false }
                return word == "table" || list.isWord(position - 1, "lock")
            case "describe", "desc", "explain":
                return position == start
            case "truncate":
                return position == start
            default:
                return false
            }
        }
        // The next table of a FROM list.
        guard list.isMark(position, ",") else { return false }
        var current = position - 1
        var depth = 0
        while current >= start {
            if list.isMark(current, ")") {
                depth += 1
            } else if list.isMark(current, "(") {
                if depth == 0 { return false }
                depth -= 1
            } else if depth == 0, let word = list.word(current) {
                if word == "from" { return true }
                if ["select", "where", "on", "group", "order", "having", "set", "values", "join", "using", "limit"].contains(word) { return false }
            }
            current -= 1
        }
        return false
    }

    /// The object kinds that go after a statement’s CREATE, ALTER or DROP; nil elsewhere.
    private func objectKinds(after position: Int, start: Int) -> [String]? {
        guard position == start else { return nil }
        switch list.word(position) {
        case "create": return MySQLVocabulary.createKinds + (isMariaDB ? MariaDBVocabulary.createKinds : [])
        case "alter": return MySQLVocabulary.alterKinds + (isMariaDB ? MariaDBVocabulary.alterKinds : [])
        case "drop": return MySQLVocabulary.dropKinds + (isMariaDB ? MariaDBVocabulary.dropKinds : [])
        default: return nil
        }
    }

    /// Whether a type goes after the token at `position`: CAST’s AS, CONVERT’s comma, RETURNS, a declared variable’s
    /// name, a routine parameter’s name, or a column’s name in a table’s definition (or ALTER TABLE’s ADD, MODIFY, CHANGE).
    private func isTypePosition(after position: Int, start: Int) -> Bool {
        if list.isWord(position, "returns") { return true }
        if list.isWord(position, "as"), let open = enclosingParenthesis(of: position, start: start), list.isWord(open - 1, "cast") { return true }
        if list.isMark(position, ","), let open = enclosingParenthesis(of: position, start: start), list.isWord(open - 1, "convert") { return true }
        guard list.isName(position) else { return false }
        let before = position - 1
        if list.isWord(before, "declare") { return true }
        if let word = list.word(before), ["add", "column", "modify", "in", "out", "inout"].contains(word) { return true }
        if list.isName(before), list.isWord(before - 1, "change") || list.isWord(before - 1, "column") { return true }
        guard list.isMark(before, "(") || list.isMark(before, ","), let open = enclosingParenthesis(of: position, start: start) else { return false }
        // CREATE TABLE name (…, or a routine’s parameters.
        var name = open - 1
        while name >= start, list.isName(name) {
            name -= 1
            guard list.isMark(name, ".") else { break }
            name -= 1
        }
        if list.isWord(name, "exists"), list.isWord(name - 2, "if") { name -= 3 }
        return ["table", "procedure", "function"].contains(list.word(name) ?? "") && name < open - 1
    }

    /// The `(` that holds `position`, from `start` on.
    private func enclosingParenthesis(of position: Int, start: Int) -> Int? {
        var depth = 0
        var current = position
        while current >= start {
            if list.isMark(current, ")") {
                depth += 1
            } else if list.isMark(current, "(") {
                if depth == 0 { return current }
                depth -= 1
            }
            current -= 1
        }
        return nil
    }

    /// The table of an INSERT’s or REPLACE’s column list the cursor is in (`INSERT INTO t (a, |`).
    private func insertTarget(before position: Int, start: Int, sources: [Source]) -> Source? {
        guard list.isMark(position, "(") || list.isMark(position, ","), let open = enclosingParenthesis(of: position, start: start) else { return nil }
        guard list.isWord(start, "insert") || list.isWord(start, "replace") else { return nil }
        guard let into = (start..<open).last(where: { list.isWord($0, "into") || list.isWord($0, "insert") || list.isWord($0, "replace") }), into < open - 1 else {
            return nil
        }
        let parts = nameParts((into + 1)..<open)
        guard let name = parts.last else { return nil }
        return sources.first { $0.alias.caseInsensitiveCompare(name) == .orderedSame }
            ?? resolve(parts, database: catalog.database).map { Source(alias: name, object: $0, columns: nil) }
    }

    /// Whether the cursor is in an ORDER BY, GROUP BY or HAVING of the statement, where the select list’s aliases go.
    private func isAfterOrdering(_ position: Int, start: Int) -> Bool {
        var depth = 0
        var current = position
        while current >= start {
            if list.isMark(current, ")") {
                depth += 1
            } else if list.isMark(current, "(") {
                depth -= 1
            } else if depth <= 0, let word = list.word(current) {
                if word == "by", list.isWord(current - 1, "order") || list.isWord(current - 1, "group") { return true }
                if word == "having" { return true }
                if ["select", "from", "where", "on", "set", "values", "limit"].contains(word) { return false }
            }
            current -= 1
        }
        return false
    }

    // MARK: Sources

    /// The words a table’s name follows.
    private static let tableWords: Set<String> = ["from", "join", "straight_join", "update", "into", "table"]

    /// Words that may follow a table’s name without being its alias.
    private static let afterTable: Set<String> = [
        "where", "join", "on", "using", "set", "left", "right", "inner", "cross", "natural", "straight_join", "group", "order", "limit", "having",
        "window", "union", "intersect", "except", "for", "lock", "values", "value", "select", "partition", "force", "use", "ignore", "into", "outer",
        "as", "tablesample", "with",
    ]

    /// The tables a statement names, with their aliases: after FROM (each of its list), JOIN, UPDATE, INTO and TABLE,
    /// derived tables by alias, and common table expressions by name with their columns.
    private func sources(in range: Range<Int>, database: String) -> [Source] {
        let expressions = commonTableExpressions(in: range)
        var result: [Source] = []
        var position = range.lowerBound
        while position < range.upperBound {
            guard let word = list.word(position), Self.tableWords.contains(word) else {
                position += 1
                continue
            }
            var current = position + 1
            while current < range.upperBound {
                var alias: String?
                var source: Source?
                var after: Int
                if list.isMark(current, "(") {
                    let close = list.closing(current, limit: range.upperBound)
                    after = close + 1
                    source = Source(alias: "", object: nil, columns: selectAliases(in: (current + 1)..<close))
                } else if let name = dottedName(at: current, limit: range.upperBound) {
                    let parts = nameParts(name)
                    after = name.upperBound
                    guard let last = parts.last else { break }
                    if parts.count == 1, let columns = expressions[last.lowercased()] {
                        source = Source(alias: last, object: nil, columns: columns)
                    } else {
                        source = Source(alias: last, object: resolve(parts, database: database), columns: nil)
                    }
                } else {
                    break
                }
                if list.isWord(after, "as") { after += 1 }
                if list.isName(after), !Self.afterTable.contains(list.word(after) ?? ""), let name = list.name(after) {
                    alias = name
                    after += 1
                }
                // A table the catalog doesn’t know says nothing (and mustn’t hide a database of the same name).
                if var found = source, found.object != nil || found.columns != nil {
                    if let alias { found.alias = alias }
                    if !found.alias.isEmpty { result.append(found) }
                }
                current = after
                guard word == "from", list.isMark(current, ",") else { break }
                current += 1
            }
            position = max(current, position + 1)
        }
        return result
    }

    /// A statement’s common table expressions’ columns, by name in lower case: the ones it lists, else its select list’s.
    private func commonTableExpressions(in range: Range<Int>) -> [String: [String]] {
        var result: [String: [String]] = [:]
        guard list.isWord(range.lowerBound, "with") else { return result }
        var position = range.lowerBound + 1
        if list.isWord(position, "recursive") { position += 1 }
        while position < range.upperBound, list.isName(position), let name = list.name(position) {
            position += 1
            var columns: [String]?
            if list.isMark(position, "(") {
                let close = list.closing(position, limit: range.upperBound)
                columns = ((position + 1)..<close).filter { list.isName($0) }.compactMap { list.name($0) }
                position = close + 1
            }
            guard list.isWord(position, "as"), list.isMark(position + 1, "(") else { break }
            let close = list.closing(position + 1, limit: range.upperBound)
            result[name.lowercased()] = columns ?? selectAliases(in: (position + 2)..<close)
            position = close + 1
            guard list.isMark(position, ",") else { break }
            position += 1
        }
        return result
    }

    /// The names a select list gives its columns: aliases, or a column’s own name.
    private func selectAliases(in range: Range<Int>) -> [String] {
        guard let select = range.first(where: { list.isWord($0, "select") }) else { return [] }
        var start = select + 1
        while let word = list.word(start), ["distinct", "all", "distinctrow", "sql_calc_found_rows", "straight_join", "high_priority"].contains(word) { start += 1 }
        var names: [String] = []
        var itemStart = start
        var depth = 0
        var position = start
        /// An item’s name: its alias (`… AS n`, `… n`), or a column’s own name (`a`, `t.a`); none for an expression.
        func item(_ end: Int) {
            guard itemStart < end else { return }
            let last = end - 1
            guard list.isName(last), let name = list.name(last) else { return }
            let isKeyword = list.token(last)?.kind == .word && MySQLVocabulary.keywords.contains(list.word(last) ?? "")
            if last == itemStart || list.isWord(last - 1, "as") || list.isMark(last - 1, ".") || !isKeyword { names.append(name) }
        }
        while position < range.upperBound {
            if list.isMark(position, "(") {
                depth += 1
            } else if list.isMark(position, ")") {
                depth -= 1
            } else if depth == 0 {
                if list.isMark(position, ",") {
                    item(position)
                    itemStart = position + 1
                } else if let word = list.word(position), ["from", "into", "where", "group", "having", "order", "limit", "union", "window", "for"].contains(word) {
                    break
                }
            }
            position += 1
        }
        item(position)
        return names
    }

    // MARK: What’s offered

    /// What starts a statement.
    private func statementStarts() -> [ShellCompletion] {
        MySQLVocabulary.statementStarts.map { ShellCompletion(text: $0, kind: .keyword) }
    }

    /// What SHOW shows.
    private static let showTargets: [String] = [
        "TABLES", "FULL TABLES", "DATABASES", "COLUMNS FROM", "INDEX FROM", "TABLE STATUS", "CREATE TABLE", "CREATE VIEW", "CREATE PROCEDURE",
        "CREATE FUNCTION", "CREATE TRIGGER", "CREATE EVENT", "CREATE USER", "PROCESSLIST", "FULL PROCESSLIST", "VARIABLES", "GLOBAL VARIABLES",
        "SESSION VARIABLES", "STATUS", "GLOBAL STATUS", "GRANTS", "ENGINE INNODB STATUS", "ENGINES", "WARNINGS", "ERRORS", "TRIGGERS", "EVENTS",
        "PROCEDURE STATUS", "FUNCTION STATUS", "BINARY LOGS", "REPLICA STATUS", "OPEN TABLES", "PLUGINS", "PRIVILEGES", "CHARACTER SET", "COLLATION",
    ]

    /// Tables and views for a table’s place: the database’s bare, others’ after their database, databases, and the
    /// statement’s common table expressions.
    private func tables(database: String, statement: Range<Int>, inBackticks: Bool) -> [ShellCompletion] {
        var items = commonTableExpressions(in: statement).keys.sorted().map { ShellCompletion(text: quoted($0, inBackticks: inBackticks), kind: .collection, detail: "Common table expression") }
        var others: [ShellCompletion] = []
        for object in catalog.objects where object.kind.hasRows {
            let detail = object.kind.displayName
            if isCurrent(object.ref.database, database) {
                items.append(ShellCompletion(text: quoted(object.ref.name, inBackticks: inBackticks), kind: .collection, detail: detail))
            } else if !inBackticks {
                others.append(ShellCompletion(text: quoted(object.ref.database, inBackticks: false) + "." + quoted(object.ref.name, inBackticks: false),
                                              kind: .collection, detail: detail))
            }
        }
        return items + databases(inBackticks: inBackticks) + others
    }

    /// The server’s databases.
    private func databases(inBackticks: Bool) -> [ShellCompletion] {
        var names = catalog.databases
        if names.isEmpty, !catalog.database.isEmpty { names = [catalog.database] }
        return names.map { ShellCompletion(text: quoted($0, inBackticks: inBackticks), kind: .database) }
    }

    /// Procedures for CALL: the database’s bare, others’ after their database.
    private func procedures(database: String, inBackticks: Bool) -> [ShellCompletion] {
        catalog.routines.filter { $0.kind == .procedure }.map { routine in
            let name = isCurrent(routine.database, database) || inBackticks ? quoted(routine.name, inBackticks: inBackticks)
                : quoted(routine.database, inBackticks: false) + "." + quoted(routine.name, inBackticks: false)
            return ShellCompletion(text: name, kind: .method, detail: routine.arguments.isEmpty ? nil : "(" + routine.arguments + ")")
        }
    }

    /// Built-in functions and the database’s own.
    private func functions(database: String) -> [ShellCompletion] {
        let own = catalog.routines.filter { $0.kind != .procedure && isCurrent($0.database, database) }.map { routine in
            ShellCompletion(text: quoted(routine.name, inBackticks: false), kind: .method, detail: routine.name + "(" + routine.arguments + ")")
        }
        return own + (MySQLVocabulary.functions + (isMariaDB ? MariaDBVocabulary.functions : [])).map { ShellCompletion(text: $0.name, kind: .method, detail: $0.detail) }
    }

    /// The members of what’s before a dot: an alias’s or a table’s columns, or a database’s tables, views and functions.
    private func members(of qualifier: [String], sources: [Source], database: String, inBackticks: Bool,
                         columns: (Source) -> [ShellCompletion]) -> [ShellCompletion] {
        guard let last = qualifier.last, !last.isEmpty else { return [] }
        if qualifier.count == 1, let source = sources.first(where: { $0.alias.caseInsensitiveCompare(last) == .orderedSame }) {
            return columns(source)
        }
        if let object = resolve(qualifier, database: database) {
            return columns(Source(alias: object.ref.name, object: object, columns: nil))
        }
        guard qualifier.count == 1 else { return [] }
        // A database’s objects.
        var items = catalog.objects.filter { $0.ref.database.caseInsensitiveCompare(last) == .orderedSame && $0.kind.hasRows }
            .map { ShellCompletion(text: quoted($0.ref.name, inBackticks: inBackticks), kind: .collection, detail: $0.kind.displayName) }
        items += catalog.routines.filter { $0.database.caseInsensitiveCompare(last) == .orderedSame }
            .map { ShellCompletion(text: quoted($0.name, inBackticks: inBackticks), kind: .method, detail: $0.kind == .procedure ? "procedure" : $0.name + "(" + $0.arguments + ")") }
        return items
    }

    /// The script’s user variables, each once.
    private func userVariables() -> [ShellCompletion] {
        var seen: Set<String> = []
        var items: [ShellCompletion] = []
        for token in split.source.tokens where token.kind == .userVariable && token.end != cursor {
            let text = split.source.text(of: token)
            if seen.insert(text.lowercased()).inserted { items.append(ShellCompletion(text: text, kind: .field, detail: "user variable")) }
        }
        return items
    }

    /// System variables, with the scope the partial word names (`@@global.`), and the scopes themselves.
    private func systemVariables(_ partial: String) -> [ShellCompletion] {
        let variables = MySQLVocabulary.systemVariables + (isAurora ? MySQLVocabulary.auroraSystemVariables : [])
        let body = partial.dropFirst(2).lowercased()
        if let dot = body.firstIndex(of: "."), MySQLVocabulary.variableScopes.contains(String(body[..<dot])) {
            let scope = "@@" + body[..<dot] + "."
            return variables.map { ShellCompletion(text: scope + $0.name, kind: .field, detail: $0.detail) }
        }
        let scopes = ["global", "session", "persist"].map { ShellCompletion(text: "@@" + $0 + ".", kind: .keyword) }
        return variables.map { ShellCompletion(text: "@@" + $0.name, kind: .field, detail: $0.detail) } + scopes
    }

    // MARK: Names

    /// Whether a name’s database is the current one (or it has none).
    private func isCurrent(_ name: String, _ database: String) -> Bool {
        name.isEmpty || name.caseInsensitiveCompare(database) == .orderedSame
    }

    /// The catalog’s object a dotted name refers to: `name` in the current database, or `database.name`. One named as
    /// written comes first: MySQL keeps apart names that differ only in how an accent is written, which a comparison
    /// that ignores case takes for one.
    private func resolve(_ parts: [String], database: String) -> RelationalObject? {
        guard let name = parts.last, !name.isEmpty else { return nil }
        let alike = catalog.objects.filter { $0.ref.name.caseInsensitiveCompare(name) == .orderedSame }
        let matches = alike.filter { ScalarName.same($0.ref.name, name) } + alike.filter { !ScalarName.same($0.ref.name, name) }
        if parts.count >= 2 {
            let owner = parts[parts.count - 2]
            return matches.first { $0.ref.database.caseInsensitiveCompare(owner) == .orderedSame }
        }
        return matches.first { isCurrent($0.ref.database, database) } ?? (matches.count == 1 ? matches.first : nil)
    }

    /// The parts of a dotted name in `range`, unquoted.
    private func nameParts(_ range: Range<Int>) -> [String] {
        range.filter { !list.isMark($0, ".") }.compactMap { list.name($0) }
    }

    /// The qualifier before a dot, ending at `position`: `o`, `shop`, `shop.orders`.
    private func qualifier(endingAt position: Int) -> [String] {
        guard list.isName(position) || list.token(position)?.kind == .word else { return [] }
        var start = position
        while start >= 2, list.isMark(start - 1, "."), list.isName(start - 2) || list.token(start - 2)?.kind == .word { start -= 2 }
        return nameParts(start..<(position + 1))
    }

    /// A dotted name at `start` (`t`, `shop.t`), as its positions; nil when no name starts there.
    private func dottedName(at start: Int, limit: Int) -> Range<Int>? {
        guard start < limit, list.isName(start) else { return nil }
        var end = start + 1
        while end + 1 < limit, list.isMark(end, "."), list.isName(end + 1) { end += 2 }
        return start..<end
    }

    /// A name as it’s inserted: in backticks when it must be, except inside an open backtick (with any backtick doubled).
    private func quoted(_ name: String, inBackticks: Bool) -> String {
        inBackticks ? MySQLQuoting.doubling("`", in: name) : MySQLSyntaxText.quoteIdentifier(name)
    }

    /// The candidates that start with the partial word (ignoring backticks and case): those matching its case first, then
    /// the rest, each once; keywords in lower case when the partial word is. Repeats are told apart scalar by scalar, so
    /// two tables whose names differ only in how an accent is written, which MySQL keeps apart, are each offered.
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
            if let dot = text.lastIndex(of: "."), !text.hasSuffix("."), !text.hasPrefix("@@") { text = String(text[text.index(after: dot)...]) }
            return text.hasPrefix("`") ? String(text.dropFirst()) : text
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

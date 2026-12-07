import Foundation

/// Completions in an Amazon Redshift script at the cursor, from the catalog and the statement around it:
/// - statement words at a statement's start, and the words that go on from its first ones (`INSERT ` goes on with
///   `INTO`, `SHOW ` with `TABLES FROM SCHEMA` and the settings);
/// - where a table goes (FROM, JOIN, INTO, UPDATE, TABLE, TRUNCATE, VACUUM, ANALYZE…): the tables and views of the
///   search path's schemas, schemas, other databases for three-part names, and after FROM and JOIN the system views;
/// - after `public.`, that schema's tables and views; after `sales.` (another database), its schemas; after
///   `sales.public.`, that schema's objects; after `pg_catalog.` the system views; after a table or alias, its columns;
/// - types after `::`, in a cast, in a CREATE TABLE's column list and after ADD COLUMN or TYPE; encodings after ENCODE;
///   settings after SET, RESET and SHOW; databases after USE; procedures after CALL;
/// - elsewhere the columns of the statement's tables, functions and the words a clause goes on with.
///
/// Names are quoted where Redshift needs it, and keywords come in lower case for a partial word typed in lower case.
/// Inside a string, a comment, a number or a parameter there's nothing.
struct RedshiftSQLCompleter {
    let script: String
    let cursor: Int
    let catalog: RelationalCompletionCatalog
    /// The session keeps quoted names' case.
    let caseSensitive: Bool

    func completions() -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        let source = RedshiftSQLSource(script)
        let units = source.units
        let cursor = max(0, min(cursor, units.count))
        // The partial word before the cursor: a bare name's characters, `#` for a temporary table, or an opened quote.
        var start = cursor
        while start > 0, RedshiftSQLSource.isNameUnit(units[start - 1]) { start -= 1 }
        if start > 0, units[start - 1] == 34 || units[start - 1] == 35 { start -= 1 }
        let range = NSRange(location: start, length: cursor - start)
        let none = (ShellCompletions(range: NSRange(location: cursor, length: 0), items: []), [RelationalObjectRef]())
        if let token = source.tokens.first(where: { $0.location < cursor && cursor <= $0.end }), isInside(token, cursor: cursor, source: source) {
            return none
        }
        let typed = source.text(range)
        let partial = Self.key(typed)
        let lowerCase = typed.contains(where: \.isLetter) && !typed.contains(where: \.isUppercase)
        let script = RedshiftSQLScript(source: source)
        let statement = script.statements.last { $0.range.location <= start && ($0.semicolon.map { start <= $0 } ?? true) }
        let all = statement.map { script.codeTokens(of: $0) } ?? []
        let before = all.filter { $0.end <= start }
        var items: [ShellCompletion] = []
        var missing: [RelationalObjectRef] = []
        func keywords(_ words: [String], detail: String? = nil) -> [ShellCompletion] {
            words.map { ShellCompletion(text: lowerCase ? $0.lowercased() : $0, kind: .keyword, detail: detail) }
        }

        let last = before.last
        let lastWord = last.flatMap { source.word($0) }
        let verb = before.first.flatMap { source.word($0) }
        if source.isMark(last, "."), before.count >= 2, let qualifier = source.name(before[before.count - 2], caseSensitive: caseSensitive) {
            // `DB.SCHEMA.`, or `SCHEMA.`, `DB.`, or a table or alias.
            if before.count >= 4, source.isMark(before[before.count - 3], "."),
               let database = source.name(before[before.count - 4], caseSensitive: caseSensitive) {
                items = objects(in: database, schema: qualifier)
            } else if qualifier == "pg_catalog" {
                items = systemViews()
            } else if qualifier == "information_schema" {
                items = RedshiftSQLVocabulary.informationSchemaViews.map { ShellCompletion(text: $0, kind: .collection, detail: "system view") }
            } else {
                if catalog.schemas.contains(where: { RedshiftSQLNames.same($0, qualifier) }) {
                    items += objects(in: catalog.database, schema: qualifier)
                    items += routines(in: qualifier)
                }
                if let database = catalog.databases.first(where: { RedshiftSQLNames.same($0, qualifier) }) {
                    items += schemas(in: database)
                }
                if items.isEmpty, let table = tables(in: all, source: source)[qualifier] {
                    items = columns(of: table, missing: &missing)
                }
            }
        } else if source.isMark(last, "::") || lastWord == "type" || isCastType(before, source: source) || isColumnType(before, source: source) {
            items = keywords(RedshiftSQLVocabulary.completionTypes, detail: "type")
        } else if lastWord == "encode" {
            items = keywords(RedshiftSQLVocabulary.encodings + ["AUTO"], detail: "encoding")
        } else if lastWord == "diststyle" {
            items = keywords(["AUTO", "EVEN", "KEY", "ALL"])
        } else if verb == "show", before.count >= 2, let lastWord, ["database", "schema", "table", "view", "procedure"].contains(lastWord) {
            // SHOW … FROM DATABASE, FROM SCHEMA, FROM TABLE; SHOW TABLE, VIEW, PROCEDURE.
            let databases = catalog.databases.map { ShellCompletion(text: RedshiftSQLNames.quoted($0), kind: .database, detail: "database") }
            switch lastWord {
            case "database": items = databases
            case "schema": items = schemas(in: catalog.database) + databases
            default: items = tablesAndSchemas()
            }
        } else if verb == "vacuum" || verb == "analyze" || verb == "analyse", let lastWord,
                  ["vacuum", "full", "only", "reindex", "recluster", "analyze", "analyse", "verbose", "compression"].contains(lastWord) {
            if before.count == 1 {
                items = keywords(verb == "vacuum" ? ["FULL", "SORT ONLY", "DELETE ONLY", "REINDEX", "RECLUSTER"] : ["VERBOSE", "COMPRESSION"])
            }
            items += tablesAndSchemas()
        } else if verb != "show", let lastWord, ["from", "join", "into", "update", "table", "references", "truncate", "lock"].contains(lastWord)
                    || (lastWord == "using" && (verb == "merge" || verb == "delete"))
                    || (lastWord == "on" && (verb == "grant" || verb == "revoke")) {
            if lastWord == "on" {
                items = keywords(["TABLE", "SCHEMA", "DATABASE", "FUNCTION", "PROCEDURE", "ALL TABLES IN SCHEMA", "ALL FUNCTIONS IN SCHEMA",
                                  "ALL PROCEDURES IN SCHEMA", "DATASHARE"])
            }
            items += tablesAndSchemas()
            if lastWord == "from" || lastWord == "join" { items += systemViews() }
        } else if lastWord == "use" {
            items = catalog.databases.map { ShellCompletion(text: RedshiftSQLNames.quoted($0), kind: .database) }
        } else if lastWord == "call" {
            items = catalog.routines.filter { $0.kind == .procedure }.map { routine in
                ShellCompletion(text: RedshiftSQLNames.quoted(routine.name), kind: .method, detail: "(" + routine.arguments + ")")
            }
        } else if (lastWord == "set" && verb == "set") || (lastWord == "local" && verb == "set" && before.count == 2)
                    || (lastWord == "session" && verb == "set" && before.count == 2) || (lastWord == "reset" && before.count == 1) {
            items = RedshiftSQLVocabulary.settings.map { ShellCompletion(text: $0, kind: .keyword, detail: "setting") }
            if lastWord == "reset" { items += keywords(["ALL"]) }
            if lastWord == "set" { items += keywords(["SESSION AUTHORIZATION", "SESSION CHARACTERISTICS AS TRANSACTION"]) }
        } else if before.isEmpty || source.isMark(last, ";") {
            items = keywords(RedshiftSQLVocabulary.statementStarts)
        } else if let rest = Self.statementRest(before, source: source), !rest.isEmpty || verb == "show" {
            items = keywords(rest)
            if verb == "show", before.count == 1 {
                items += RedshiftSQLVocabulary.settings.map { ShellCompletion(text: $0, kind: .keyword, detail: "setting") }
            }
        } else {
            for table in Set(tables(in: all, source: source).values) {
                items += columns(of: table, missing: &missing)
            }
            items += RedshiftSQLFunctions.all.map { ShellCompletion(text: $0.name, kind: .method, detail: $0.signature) }
            items += RedshiftSQLFunctions.otherNames.map { ShellCompletion(text: $0, kind: .method) }
            items += catalog.routines.filter { $0.kind != .procedure }.map { routine in
                ShellCompletion(text: RedshiftSQLNames.quoted(routine.name), kind: .method,
                                detail: routine.name + "(" + routine.arguments + ")" + (routine.result.isEmpty ? "" : " → " + routine.result))
            }
            items += keywords(RedshiftSQLVocabulary.clauseWords)
        }
        var seen: Set<String> = []
        let matching = items.filter { item in
            Self.key(item.text).hasPrefix(partial) && seen.insert(item.text + "\u{0}" + (item.detail ?? "")).inserted
        }
        return (ShellCompletions(range: range, items: matching), missing)
    }

    /// Whether the cursor is inside a token where nothing completes: a string, a comment, a number or a parameter (a
    /// quoted name being typed completes).
    private func isInside(_ token: RedshiftSQLSource.Token, cursor: Int, source: RedshiftSQLSource) -> Bool {
        switch token.kind {
        case .string, .quoted:
            return token.kind == .string && (cursor < token.end || token.isUnterminated)
        case .comment:
            return cursor < token.end || token.isUnterminated || !source.text(of: token).hasPrefix("/*")
        case .number, .parameter:
            return true
        default:
            return false
        }
    }

    /// The words that go on from a statement's first words, as the statements it may be start them (`INSERT ` goes on
    /// with `INTO`); nil when the statement so far isn't only words.
    private static func statementRest(_ before: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> [String]? {
        let typed = before.compactMap { source.word($0)?.uppercased() }
        guard !typed.isEmpty, typed.count == before.count else { return nil }
        return RedshiftSQLVocabulary.statementStarts.compactMap { start in
            let words = start.split(separator: " ").map(String.init)
            guard words.count > typed.count, Array(words.prefix(typed.count)) == typed else { return nil }
            return words.dropFirst(typed.count).joined(separator: " ")
        }
    }

    /// Whether a type goes next in a cast: after `CAST(… AS` or `TRY_CAST(… AS`, or first in `CONVERT(`.
    private func isCastType(_ before: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> Bool {
        guard let last = before.last else { return false }
        var depth = 0
        for index in before.indices.reversed() {
            let token = before[index]
            if source.isMark(token, ")") { depth += 1 }
            if source.isMark(token, "(") {
                if depth == 0 {
                    let callee = index > 0 ? source.word(before[index - 1]) : nil
                    if callee == "convert" { return index == before.count - 1 }
                    return (callee == "cast" || callee == "try_cast") && source.isWord(last, "as")
                }
                depth -= 1
            }
        }
        return false
    }

    /// Whether a column's type goes next: after a column's name at the start of an item of a CREATE TABLE's column list,
    /// or after ADD [COLUMN] name.
    private func isColumnType(_ before: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> Bool {
        guard before.count >= 3, let last = before.last, last.kind == .word || last.kind == .quoted else { return false }
        let previous = before[before.count - 2]
        if source.isWord(previous, "add") || (source.isWord(previous, "column") && source.isWord(before[before.count - 3], "add")) {
            return source.isWord(before.first, "alter")
        }
        guard source.isMark(previous, "(") || source.isMark(previous, ","),
              !["primary", "unique", "foreign", "constraint", "like", "check"].contains(source.word(last) ?? "") else { return false }
        // Directly in the first parenthesis after CREATE [TEMP] TABLE name.
        guard source.isWord(before.first, "create"), let table = before.firstIndex(where: { source.isWord($0, "table") }) else { return false }
        guard let open = before[table...].firstIndex(where: { source.isMark($0, "(") }) else { return false }
        var depth = 0
        for token in before[open...] {
            if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
            if depth == 0 { return false }
        }
        return depth == 1
    }

    /// A name or partial name compared case-insensitively, without its quotes and `#`.
    private static func key(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
    }

    /// The tables and views of the search path's schemas, the current database's schemas, and the other databases.
    private func tablesAndSchemas() -> [ShellCompletion] {
        var items: [ShellCompletion] = []
        for schema in catalog.defaultSchemas {
            items += objects(in: catalog.database, schema: schema)
        }
        items += schemas(in: catalog.database)
        items += catalog.databases.filter { !RedshiftSQLNames.same($0, catalog.database) }.map {
            ShellCompletion(text: RedshiftSQLNames.quoted($0), kind: .database, detail: "database")
        }
        return items
    }

    /// The system views, which every search path reaches.
    private func systemViews() -> [ShellCompletion] {
        RedshiftSQLVocabulary.systemViews.map { ShellCompletion(text: $0, kind: .collection, detail: "system view") }
    }

    /// A schema's tables and views, quoted as needed.
    private func objects(in database: String, schema: String) -> [ShellCompletion] {
        catalog.objects.filter { RedshiftSQLNames.same($0.ref.database, database) && RedshiftSQLNames.same($0.ref.schema, schema) }.map { object in
            ShellCompletion(text: RedshiftSQLNames.quoted(object.ref.name), kind: .collection,
                            detail: object.kind == .table ? nil : object.kind.displayName.lowercased())
        }
    }

    /// A schema's functions, from the catalog.
    private func routines(in schema: String) -> [ShellCompletion] {
        catalog.routines.filter { RedshiftSQLNames.same($0.schema, schema) && $0.kind != .procedure }.map { routine in
            ShellCompletion(text: RedshiftSQLNames.quoted(routine.name), kind: .method, detail: "(" + routine.arguments + ")")
        }
    }

    /// A database's schemas, as far as the catalog has them: the current database's, or those of the objects it holds.
    private func schemas(in database: String) -> [ShellCompletion] {
        let names = RedshiftSQLNames.same(database, catalog.database) ? catalog.schemas
            : catalog.objects.filter { RedshiftSQLNames.same($0.ref.database, database) }.map(\.ref.schema)
        var seen: Set<String> = []
        return names.filter { seen.insert($0).inserted }.map { ShellCompletion(text: RedshiftSQLNames.quoted($0), kind: .database, detail: "schema") }
    }

    /// A table's columns as the catalog has read them; an unread table goes in `missing`.
    private func columns(of table: RelationalObjectRef, missing: inout [RelationalObjectRef]) -> [ShellCompletion] {
        guard let columns = catalog.columns[table] else {
            if !missing.contains(table) { missing.append(table) }
            return []
        }
        return columns.map { ShellCompletion(text: RedshiftSQLNames.quoted($0.name), kind: .field, detail: $0.type.name.isEmpty ? nil : $0.type.name) }
    }

    /// The object a name written in the statement stands for: `name` in the search path's schemas, `schema.name` in the
    /// current database, or `database.schema.name`.
    private func object(_ parts: [String]) -> RelationalObjectRef? {
        let candidates: [(database: String, schema: String, name: String)]
        switch parts.count {
        case 1: candidates = catalog.defaultSchemas.map { (catalog.database, $0, parts[0]) }
        case 2: candidates = [(catalog.database, parts[0], parts[1])]
        case 3: candidates = [(parts[0], parts[1], parts[2])]
        default: return nil
        }
        for candidate in candidates {
            if let found = catalog.objects.first(where: { RedshiftSQLNames.same($0.ref.database, candidate.database)
                && RedshiftSQLNames.same($0.ref.schema, candidate.schema) && RedshiftSQLNames.same($0.ref.name, candidate.name) }) {
                return found.ref
            }
        }
        return nil
    }

    /// The statement's tables and views by the names it calls them (their names and aliases, as Redshift resolves them),
    /// from what follows FROM, JOIN, UPDATE, INTO and USING (a comma-separated FROM list too):
    /// `[[database.]schema.]name [[AS] alias]`.
    private func tables(in tokens: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> [String: RelationalObjectRef] {
        var found: [String: RelationalObjectRef] = [:]
        var index = 0
        var inFrom = false
        while index < tokens.count {
            let token = tokens[index]
            let word = source.word(token)
            let starts = word.map { ["from", "join", "update", "into", "using"].contains($0) } ?? false
            if word == "from" {
                inFrom = true
            } else if let word, ["where", "group", "order", "limit", "having", "qualify", "set", "values", "on", "union", "minus", "except",
                                  "intersect"].contains(word) {
                inFrom = false
            }
            guard starts || (inFrom && source.isMark(token, ",")) else {
                index += 1
                continue
            }
            index += 1
            var parts: [String] = []
            while index < tokens.count, let part = source.name(tokens[index], caseSensitive: caseSensitive) {
                parts.append(part)
                index += 1
                guard index + 1 < tokens.count, source.isMark(tokens[index], "."), parts.count < 3 else { break }
                index += 1
            }
            guard !parts.isEmpty, let ref = object(parts) else { continue }
            found[ref.name] = ref
            if index < tokens.count, source.isWord(tokens[index], "as") { index += 1 }
            if index < tokens.count, let alias = source.name(tokens[index], caseSensitive: caseSensitive),
               !(source.word(tokens[index]).map(RedshiftSQLVocabulary.keywords.contains) ?? false) {
                found[alias] = ref
                index += 1
            }
        }
        return found
    }
}

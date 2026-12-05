import Foundation

/// Completions in a SQLite script at the cursor, from the catalog and the statement around it: statement words at a
/// statement's start; tables and views (and the databases they're in) where a table goes; a database's objects after
/// `main.`; a table's or alias's columns after `orders.`; PRAGMA names after PRAGMA; elsewhere the columns of the
/// statement's tables, functions and the words a clause goes on with. Names are quoted where they need it.
struct SQLiteCompleter {
    let script: String
    let cursor: Int
    let catalog: RelationalCompletionCatalog

    func completions() -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        let source = SQLiteSource(script)
        let units = source.units
        let cursor = max(0, min(cursor, units.count))
        // The partial word before the cursor: a bare name's characters, or an opened quote.
        var start = cursor
        while start > 0, SQLiteSource.isNameUnit(units[start - 1]) { start -= 1 }
        if start > 0, units[start - 1] == 34 { start -= 1 }
        let range = NSRange(location: start, length: cursor - start)
        let partial = SQLiteNames.folded(source.text(range).trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
        // The statement's code tokens before the partial word, and all of the statement's for its tables.
        let script = SQLiteScript(source: source)
        let statement = script.statements.last { $0.range.location <= start && ($0.semicolon.map { start <= $0 } ?? true) }
        let all = statement.map { script.codeTokens(of: $0) } ?? []
        let before = all.filter { $0.end <= start }
        var items: [ShellCompletion] = []
        var missing: [RelationalObjectRef] = []

        let last = before.last
        if source.isMark(last, "."), before.count >= 2, let qualifier = source.name(before[before.count - 2]) {
            if let database = catalog.databases.first(where: { SQLiteNames.same($0, qualifier) }) {
                items = objects(in: database)
            } else if let table = tables(in: all, source: source)[SQLiteNames.folded(qualifier)] {
                items = columns(of: table, missing: &missing)
            }
        } else if let word = last.flatMap({ source.word($0) }), ["from", "join", "into", "update", "table", "references", "on"].contains(word),
                  word != "on" || before.contains(where: { source.isWord($0, "index") }) {
            items = objects(in: catalog.database.isEmpty ? "main" : catalog.database)
            items += catalog.databases.map { ShellCompletion(text: SQLiteNames.quoted($0), kind: .database) }
            if word == "from" || word == "join" {
                items += SQLiteFunctions.all.filter { $0.kind == .tableValued }.map { ShellCompletion(text: $0.name, kind: .method, detail: $0.signature) }
            }
        } else if source.isWord(last, "pragma") {
            items = SQLiteVocabulary.pragmas.map { ShellCompletion(text: $0.name, kind: .helper, detail: $0.detail) }
        } else if before.isEmpty || source.isMark(last, ";") {
            items = SQLiteVocabulary.statementStarts.map { ShellCompletion(text: $0, kind: .keyword) }
        } else {
            for table in Set(tables(in: all, source: source).values) {
                items += columns(of: table, missing: &missing)
            }
            items += SQLiteFunctions.all.filter { $0.kind != .tableValued }.map { ShellCompletion(text: $0.name, kind: .method, detail: $0.signature) }
            items += SQLiteVocabulary.clauseWords.map { ShellCompletion(text: $0, kind: .keyword) }
        }
        var seen: Set<String> = []
        let matching = items.filter { item in
            SQLiteNames.folded(item.text.trimmingCharacters(in: CharacterSet(charactersIn: "\""))).hasPrefix(partial) && seen.insert(item.text + "\u{0}" + (item.detail ?? "")).inserted
        }
        return (ShellCompletions(range: range, items: matching), missing)
    }

    /// A database's tables and views, quoted as needed.
    private func objects(in database: String) -> [ShellCompletion] {
        catalog.objects.filter { SQLiteNames.same($0.ref.database, database) && !$0.traits.contains(.shadow) }.map { object in
            ShellCompletion(text: SQLiteNames.quoted(object.ref.name), kind: .collection, detail: object.kind == .view ? "view" : nil)
        }
    }

    /// A table's columns as the catalog has read them; an unread table goes in `missing`.
    private func columns(of table: RelationalObjectRef, missing: inout [RelationalObjectRef]) -> [ShellCompletion] {
        guard let columns = catalog.columns[table] else {
            if !missing.contains(table) { missing.append(table) }
            return []
        }
        return columns.map { ShellCompletion(text: SQLiteNames.quoted($0.name), kind: .field, detail: $0.type.name.isEmpty ? nil : $0.type.name) }
    }

    /// The statement's tables and views by the names it calls them (their names and aliases, folded), from what follows
    /// FROM, JOIN, UPDATE and INTO (a comma-separated FROM list too): `[database.]name [[AS] alias]`.
    private func tables(in tokens: [SQLiteSource.Token], source: SQLiteSource) -> [String: RelationalObjectRef] {
        var found: [String: RelationalObjectRef] = [:]
        var index = 0
        var inFrom = false
        while index < tokens.count {
            let token = tokens[index]
            let word = source.word(token)
            let starts = word.map { ["from", "join", "update", "into"].contains($0) } ?? false
            if word == "from" { inFrom = true } else if let word, ["where", "group", "order", "limit", "having", "window", "set", "values", "returning"].contains(word) {
                inFrom = false
            }
            guard starts || (inFrom && source.isMark(token, ",")) else {
                index += 1
                continue
            }
            index += 1
            guard index < tokens.count, let first = source.name(tokens[index]), tokens[index].kind != .string else { continue }
            var database = catalog.database.isEmpty ? "main" : catalog.database
            var name = first
            if index + 2 < tokens.count, source.isMark(tokens[index + 1], "."), let second = source.name(tokens[index + 2]) {
                database = first
                name = second
                index += 2
            }
            index += 1
            guard let object = catalog.objects.first(where: { SQLiteNames.same($0.ref.database, database) && SQLiteNames.same($0.ref.name, name) }) else { continue }
            found[SQLiteNames.folded(name)] = object.ref
            if index < tokens.count, source.isWord(tokens[index], "as") { index += 1 }
            if index < tokens.count, let alias = source.name(tokens[index]), tokens[index].kind != .string,
               !(source.word(tokens[index]).map { SQLiteVocabulary.keywords.contains($0) } ?? false) {
                found[SQLiteNames.folded(alias)] = object.ref
                index += 1
            }
        }
        return found
    }
}

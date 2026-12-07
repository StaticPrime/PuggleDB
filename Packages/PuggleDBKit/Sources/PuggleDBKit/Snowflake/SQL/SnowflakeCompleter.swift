import Foundation

/// Completions in a Snowflake script at the cursor, from the catalog and the statement around it: statement words at a
/// statement's start, and the words that go on from its first ones (`INSERT ` goes on with `INTO`); tables and views of
/// the current schema, schemas and databases where a table goes; a database's schemas after `SHOP.`; a schema's objects
/// after `PUBLIC.` or `SHOP.PUBLIC.`; a table's or alias's columns after `orders.`; databases after USE DATABASE and
/// schemas after USE SCHEMA; procedures after CALL; elsewhere the columns of the statement's tables, functions and the
/// words a clause goes on with. Names are quoted where Snowflake needs it.
struct SnowflakeCompleter {
    let script: String
    let cursor: Int
    let catalog: RelationalCompletionCatalog

    func completions() -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        let source = SnowflakeSource(script)
        let units = source.units
        let cursor = max(0, min(cursor, units.count))
        // The partial word before the cursor: a bare name's characters, or an opened quote.
        var start = cursor
        while start > 0, SnowflakeSource.isNameUnit(units[start - 1]) { start -= 1 }
        if start > 0, units[start - 1] == 34 { start -= 1 }
        let range = NSRange(location: start, length: cursor - start)
        let partial = Self.key(source.text(range))
        let script = SnowflakeScript(source: source)
        let statement = script.statements.last { $0.range.location <= start && ($0.semicolon.map { start <= $0 } ?? true) }
        let all = statement.map { script.codeTokens(of: $0) } ?? []
        let before = all.filter { $0.end <= start }
        var items: [ShellCompletion] = []
        var missing: [RelationalObjectRef] = []

        let last = before.last
        let lastWord = last.flatMap { source.word($0) }
        let wordBefore = before.count >= 2 ? source.word(before[before.count - 2]) : nil
        if source.isMark(last, "."), before.count >= 2, let qualifier = source.name(before[before.count - 2]) {
            // `DB.SCHEMA.` or `SCHEMA.`, `DB.`, or a table or alias.
            if before.count >= 4, source.isMark(before[before.count - 3], "."), let database = source.name(before[before.count - 4]) {
                items = objects(in: database, schema: qualifier)
            } else {
                if catalog.schemas.contains(where: { SnowflakeNames.same($0, qualifier) }) {
                    items += objects(in: catalog.database, schema: qualifier)
                }
                if let database = catalog.databases.first(where: { SnowflakeNames.same($0, qualifier) }) {
                    items += schemas(in: database)
                }
                if items.isEmpty, let table = tables(in: all, source: source)[qualifier] {
                    items = columns(of: table, missing: &missing)
                }
            }
        } else if lastWord == "database", wordBefore == "use" || wordBefore == "database" {
            items = catalog.databases.map { ShellCompletion(text: SnowflakeNames.quoted($0), kind: .database) }
        } else if lastWord == "schema", wordBefore == "use" {
            items = schemas(in: catalog.database)
        } else if let lastWord, ["from", "join", "into", "update", "table", "references", "truncate"].contains(lastWord) {
            for schema in catalog.defaultSchemas {
                items += objects(in: catalog.database, schema: schema)
            }
            items += schemas(in: catalog.database)
            items += catalog.databases.map { ShellCompletion(text: SnowflakeNames.quoted($0), kind: .database) }
            if lastWord == "from" || lastWord == "join" {
                items += SnowflakeFunctions.all.filter(\.isTableFunction).map { ShellCompletion(text: $0.name, kind: .method, detail: $0.signature) }
            }
        } else if lastWord == "use" {
            items = ["DATABASE", "SCHEMA", "WAREHOUSE", "ROLE", "SECONDARY ROLES"].map { ShellCompletion(text: $0, kind: .keyword) }
            items += catalog.databases.map { ShellCompletion(text: SnowflakeNames.quoted($0), kind: .database) }
        } else if lastWord == "call" {
            items = catalog.routines.filter { $0.kind == .procedure }.map { routine in
                ShellCompletion(text: SnowflakeNames.quoted(routine.name), kind: .method, detail: routine.arguments.isEmpty ? nil : "(" + routine.arguments + ")")
            }
        } else if before.isEmpty || source.isMark(last, ";") {
            items = SnowflakeVocabulary.statementStarts.map { ShellCompletion(text: $0, kind: .keyword) }
        } else if let rest = Self.statementRest(before, source: source), !rest.isEmpty {
            items = rest.map { ShellCompletion(text: $0, kind: .keyword) }
        } else {
            for table in Set(tables(in: all, source: source).values) {
                items += columns(of: table, missing: &missing)
            }
            items += SnowflakeFunctions.all.filter { !$0.isTableFunction }.map { ShellCompletion(text: $0.name, kind: .method, detail: $0.signature) }
            items += catalog.routines.filter { $0.kind == .function || $0.kind == .aggregate }.map { routine in
                ShellCompletion(text: SnowflakeNames.quoted(routine.name), kind: .method, detail: routine.result.isEmpty ? nil : routine.result)
            }
            items += SnowflakeVocabulary.clauseWords.map { ShellCompletion(text: $0, kind: .keyword) }
        }
        var seen: Set<String> = []
        let matching = items.filter { item in
            Self.key(item.text).hasPrefix(partial) && seen.insert(item.text + "\u{0}" + (item.detail ?? "")).inserted
        }
        return (ShellCompletions(range: range, items: matching), missing)
    }

    /// The words that go on from a statement's first words, as the statements it may be start them (`INSERT ` goes on
    /// with `INTO`, `OVERWRITE INTO` or `ALL`); nil when the statement so far isn't only words.
    private static func statementRest(_ before: [SnowflakeSource.Token], source: SnowflakeSource) -> [String]? {
        let typed = before.compactMap { source.word($0)?.uppercased() }
        guard !typed.isEmpty, typed.count == before.count else { return nil }
        return SnowflakeVocabulary.statementStarts.compactMap { start in
            let words = start.split(separator: " ").map(String.init)
            guard words.count > typed.count, Array(words.prefix(typed.count)) == typed else { return nil }
            return words.dropFirst(typed.count).joined(separator: " ")
        }
    }

    /// A name or partial name compared case by case insensitively, without its quotes.
    private static func key(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).uppercased()
    }

    /// A schema's tables and views, quoted as needed.
    private func objects(in database: String, schema: String) -> [ShellCompletion] {
        catalog.objects.filter { SnowflakeNames.same($0.ref.database, database) && SnowflakeNames.same($0.ref.schema, schema) }.map { object in
            ShellCompletion(text: SnowflakeNames.quoted(object.ref.name), kind: .collection, detail: object.kind == .table ? nil : object.kind.displayName.lowercased())
        }
    }

    /// A database's schemas, as far as the catalog has them: the current database's, or those of the objects it holds.
    private func schemas(in database: String) -> [ShellCompletion] {
        let names = SnowflakeNames.same(database, catalog.database) ? catalog.schemas
            : catalog.objects.filter { SnowflakeNames.same($0.ref.database, database) }.map(\.ref.schema)
        var seen: Set<String> = []
        return names.filter { seen.insert($0).inserted }.map { ShellCompletion(text: SnowflakeNames.quoted($0), kind: .database, detail: "schema") }
    }

    /// A table's columns as the catalog has read them; an unread table goes in `missing`.
    private func columns(of table: RelationalObjectRef, missing: inout [RelationalObjectRef]) -> [ShellCompletion] {
        guard let columns = catalog.columns[table] else {
            if !missing.contains(table) { missing.append(table) }
            return []
        }
        return columns.map { ShellCompletion(text: SnowflakeNames.quoted($0.name), kind: .field, detail: $0.type.name.isEmpty ? nil : $0.type.name) }
    }

    /// The object a name written in the statement stands for: `name` in the default schemas, `schema.name` in the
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
            if let found = catalog.objects.first(where: { SnowflakeNames.same($0.ref.database, candidate.database)
                && SnowflakeNames.same($0.ref.schema, candidate.schema) && SnowflakeNames.same($0.ref.name, candidate.name) }) {
                return found.ref
            }
        }
        return nil
    }

    /// The statement's tables and views by the names it calls them (their names and aliases, as Snowflake resolves
    /// them), from what follows FROM, JOIN, UPDATE and INTO (a comma-separated FROM list too):
    /// `[[database.]schema.]name [[AS] alias]`.
    private func tables(in tokens: [SnowflakeSource.Token], source: SnowflakeSource) -> [String: RelationalObjectRef] {
        var found: [String: RelationalObjectRef] = [:]
        var index = 0
        var inFrom = false
        while index < tokens.count {
            let token = tokens[index]
            let word = source.word(token)
            let starts = word.map { ["from", "join", "update", "into"].contains($0) } ?? false
            if word == "from" {
                inFrom = true
            } else if let word, ["where", "group", "order", "limit", "having", "qualify", "window", "set", "values"].contains(word) {
                inFrom = false
            }
            guard starts || (inFrom && source.isMark(token, ",")) else {
                index += 1
                continue
            }
            index += 1
            var parts: [String] = []
            while index < tokens.count, let part = source.name(tokens[index]) {
                parts.append(part)
                index += 1
                guard index + 1 < tokens.count, source.isMark(tokens[index], "."), parts.count < 3 else { break }
                index += 1
            }
            guard !parts.isEmpty, let ref = object(parts) else { continue }
            found[ref.name] = ref
            if index < tokens.count, source.isWord(tokens[index], "as") { index += 1 }
            if index < tokens.count, let alias = source.name(tokens[index]),
               !(source.word(tokens[index]).map(SnowflakeVocabulary.keywords.contains) ?? false) {
                found[alias] = ref
                index += 1
            }
        }
        return found
    }
}

import Foundation

/// A schema's objects as `sqlite_schema` lists them, read once and looked up by name: what the catalog reader, the
/// explorer and scripting start from.
struct SQLiteSchemaObjects: Sendable {
    /// One row of `sqlite_schema`.
    struct Entry: Hashable, Sendable {
        /// "table", "view", "index" or "trigger".
        var type: String
        var name: String
        /// The table an index or trigger belongs to (a table's or view's own name).
        var table: String
        /// The statement that made it, as written; nil for the indexes a table's constraints make.
        var sql: String?

        var isVirtual: Bool { type == "table" && SQLiteSchemaObjects.isVirtualTable(sql) }
        /// SQLite's own tables (`sqlite_sequence`, `sqlite_stat1`…).
        var isSystem: Bool { name.lowercased().hasPrefix("sqlite_") }
    }

    let schema: String
    let entries: [Entry]

    /// The modules whose shadow tables PuggleDB knows, and their shadow tables' suffixes.
    static let shadowSuffixes: [String: [String]] = [
        "fts5": ["config", "content", "data", "docsize", "idx"],
        "fts4": ["content", "segments", "segdir", "docsize", "stat"],
        "fts3": ["content", "segments", "segdir", "docsize", "stat"],
        "rtree": ["node", "parent", "rowid"],
        "rtree_i32": ["node", "parent", "rowid"],
        "geopoly": ["node", "parent", "rowid"],
    ]

    /// Reads a schema's `sqlite_schema` (`temp`'s too), in the order the objects were made.
    static func read(_ schema: String, session: any RelationalSession) async throws -> SQLiteSchemaObjects {
        let sql = "SELECT type, name, tbl_name, sql FROM " + SQLiteNames.quoted(schema) + ".sqlite_schema ORDER BY rowid"
        let result = try await session.query(sql, in: schema)
        let entries = result.rows.compactMap { row -> Entry? in
            guard row.count >= 4, let type = row[0], let name = row[1] else { return nil }
            return Entry(type: type, name: name, table: row[2] ?? name, sql: row[3])
        }
        return SQLiteSchemaObjects(schema: schema, entries: entries)
    }

    func entry(_ name: String, types: Set<String> = ["table", "view"]) -> Entry? {
        entries.first { types.contains($0.type) && SQLiteNames.same($0.name, name) }
    }

    var tables: [Entry] { entries.filter { $0.type == "table" } }
    var views: [Entry] { entries.filter { $0.type == "view" } }

    func indexes(on table: String) -> [Entry] { entries.filter { $0.type == "index" && SQLiteNames.same($0.table, table) } }
    func triggers(on table: String) -> [Entry] { entries.filter { $0.type == "trigger" && SQLiteNames.same($0.table, table) } }

    /// The virtual table a table keeps the data of, when it's one of its shadow tables.
    func shadowOwner(of name: String) -> String? {
        for entry in entries where entry.isVirtual {
            guard let module = Self.virtualTable(entry.sql)?.module.lowercased(), let suffixes = Self.shadowSuffixes[module] else { continue }
            let prefix = entry.name + "_"
            guard name.count > prefix.count, SQLiteNames.same(String(name.prefix(prefix.count)), prefix) else { continue }
            if suffixes.contains(String(name.dropFirst(prefix.count)).lowercased()) { return entry.name }
        }
        return nil
    }

    /// The shadow tables of a virtual table.
    func shadowTables(of virtualTable: String) -> [Entry] {
        tables.filter { !$0.isVirtual && shadowOwner(of: $0.name).map { SQLiteNames.same($0, virtualTable) } == true }
    }

    // MARK: Reading statements

    /// Whether a table's statement makes a virtual table.
    static func isVirtualTable(_ sql: String?) -> Bool {
        guard let sql else { return false }
        let source = SQLiteSource(sql)
        let words = source.codeTokens.prefix(3)
        return words.count == 3 && source.isWord(words[words.startIndex], "create") && source.isWord(words[words.startIndex + 1], "virtual")
    }

    /// A virtual table's module and its arguments as written: `fts5` and `title, body, tokenize='porter'`.
    static func virtualTable(_ sql: String?) -> (module: String, arguments: String)? {
        guard let sql, isVirtualTable(sql) else { return nil }
        let source = SQLiteSource(sql)
        let tokens = source.codeTokens
        guard let using = tokens.firstIndex(where: { source.isWord($0, "using") }), using + 1 < tokens.count,
              let module = source.name(tokens[using + 1]) else { return nil }
        guard using + 2 < tokens.count, source.isMark(tokens[using + 2], "(") else { return (module, "") }
        let start = tokens[using + 2].end
        let close = tokens.lastIndex { source.isMark($0, ")") }.map { tokens[$0].location } ?? source.units.count
        return (module, source.text(NSRange(location: start, length: max(0, close - start))).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// WITHOUT ROWID and STRICT, from what follows a CREATE TABLE's column list (read even when the rest can't be).
    static func tableOptions(_ sql: String?) -> (withoutRowID: Bool, isStrict: Bool) {
        guard let sql else { return (false, false) }
        if let definition = SQLiteTableDefinition(sql: sql) { return (definition.withoutRowID, definition.isStrict) }
        let source = SQLiteSource(sql)
        let tokens = source.codeTokens
        guard let close = tokens.lastIndex(where: { source.isMark($0, ")") }) else { return (false, false) }
        let rest = tokens[(close + 1)...]
        return (rest.contains { source.isWord($0, "rowid") }, rest.contains { source.isWord($0, "strict") })
    }

    /// The SELECT of a view's statement: what follows its AS.
    static func viewSelect(_ sql: String) -> String {
        let source = SQLiteSource(sql)
        var depth = 0
        for token in source.codeTokens {
            if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
            if depth == 0, source.isWord(token, "as") {
                return source.text(NSRange(location: token.end, length: source.units.count - token.end)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return sql
    }

    /// A trigger's timing and events from its statement: "AFTER" and ["UPDATE OF price"].
    static func triggerTiming(_ sql: String) -> (timing: String, events: [String]) {
        let source = SQLiteSource(sql)
        let tokens = source.codeTokens
        var timing = "BEFORE"
        var events: [String] = []
        for (index, token) in tokens.enumerated() {
            if source.isWord(token, "on") { break }
            if source.isWord(token, "before") { timing = "BEFORE" }
            if source.isWord(token, "after") { timing = "AFTER" }
            if source.isWord(token, "instead") { timing = "INSTEAD OF" }
            if source.isWord(token, "insert") || source.isWord(token, "delete") { events.append(source.text(of: token).uppercased()) }
            if source.isWord(token, "update") {
                var event = "UPDATE"
                if index + 1 < tokens.count, source.isWord(tokens[index + 1], "of") {
                    var names: [String] = []
                    var next = index + 2
                    while next < tokens.count, let name = source.name(tokens[next]), !source.isWord(tokens[next], "on") {
                        names.append(name)
                        next += 1
                        if next < tokens.count, source.isMark(tokens[next], ",") { next += 1 } else { break }
                    }
                    if !names.isEmpty { event += " OF " + names.map(SQLiteNames.quoted).joined(separator: ", ") }
                }
                events.append(event)
            }
        }
        return (timing, events)
    }
}

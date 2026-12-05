import Foundation

/// The SQL a SQLite table tab sends: a page with LIMIT … OFFSET, the count, and the whole SELECT.
///
/// A table whose rows are found by their rowid has it read first (`rowid, *`), since `*` leaves it out; read by another
/// of its names it's given that name (`oid AS oid`), as SQLite calls each of them rowid. Pages are ordered so they don't
/// overlap: by the filter bar's ORDER BY, then by the row identity columns it doesn't name (the rowid, or the primary
/// key); a view without either comes in SQLite's order. A clause's own keywords typed with it (`WHERE qty > 1`,
/// `ORDER BY name`) and semicolons after it are left out, and a clause ending in a `--` comment ends its line, so the
/// comment can't swallow what follows. Objects are named with their database: `main.orders`.
enum SQLiteTableQuerySQL {
    /// One page's SELECT, ordered so pages don't overlap.
    static func page(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        var sql = "SELECT " + selectList(query, identity: identity) + " FROM " + SQLiteNames.qualified(query.object.database, query.object.name)
        var endsInComment = false
        let condition = clauseText(query.whereClause, dropping: ["where"])
        if !condition.isEmpty {
            sql += " WHERE " + condition
            endsInComment = endsInLineComment(condition)
        }
        let sort = clauseText(query.orderBy, dropping: ["order", "by"])
        let sorted = Set(SQLiteConditionReader.sort(sort).filter { !$0.isExpression }.map { SQLiteNames.folded($0.column) })
        let tieBreakers = identity.filter { !sorted.contains(SQLiteNames.folded($0)) }.map(SQLiteNames.quoted)
        if !sort.isEmpty || !tieBreakers.isEmpty {
            sql += (endsInComment ? "\n" : " ") + "ORDER BY " + sort
            if sort.isEmpty {
                sql += tieBreakers.joined(separator: ", ")
                endsInComment = false
            } else if tieBreakers.isEmpty {
                endsInComment = endsInLineComment(sort)
            } else {
                sql += (endsInLineComment(sort) ? "\n" : "") + ", " + tieBreakers.joined(separator: ", ")
                endsInComment = false
            }
        }
        return sql + (endsInComment ? "\n" : " ") + "LIMIT \(max(limit, 1)) OFFSET \(max(offset, 0))"
    }

    /// `SELECT count(*) FROM … WHERE …`.
    static func count(_ query: RelationalTableQuery) -> String {
        var sql = "SELECT count(*) FROM " + SQLiteNames.qualified(query.object.database, query.object.name)
        let condition = clauseText(query.whereClause, dropping: ["where"])
        if !condition.isEmpty { sql += " WHERE " + condition + (endsInLineComment(condition) ? "\n" : "") }
        return sql
    }

    /// The whole SELECT, with the filter bar's WHERE and ORDER BY and no paging.
    static func select(_ query: RelationalTableQuery) -> String {
        var sql = "SELECT " + selectList(query, identity: []) + " FROM " + SQLiteNames.qualified(query.object.database, query.object.name)
        var endsInComment = false
        let condition = clauseText(query.whereClause, dropping: ["where"])
        if !condition.isEmpty {
            sql += " WHERE " + condition
            endsInComment = endsInLineComment(condition)
        }
        let sort = clauseText(query.orderBy, dropping: ["order", "by"])
        if !sort.isEmpty {
            sql += (endsInComment ? "\n" : " ") + "ORDER BY " + sort
            endsInComment = endsInLineComment(sort)
        }
        return sql + (endsInComment ? "\n" : "")
    }

    /// `*` (after the rowid when rows are found by it), or the columns asked for with the identity columns they leave out.
    static func selectList(_ query: RelationalTableQuery, identity: [String]) -> String {
        let columns = query.columns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let named = Set(columns.map { SQLiteNames.folded(columnName($0)) })
        let rowIDs = identity.filter { isRowIDName($0) && !named.contains(SQLiteNames.folded($0)) }.map(rowIDColumn)
        guard !columns.isEmpty else { return (rowIDs + ["*"]).joined(separator: ", ") }
        let keys = identity.filter { !isRowIDName($0) && !named.contains(SQLiteNames.folded($0)) }.map(SQLiteNames.quoted)
        return (rowIDs + columns + keys).joined(separator: ", ")
    }

    /// Whether a name is one of the rowid's: `rowid`, `_rowid_` or `oid`.
    static func isRowIDName(_ name: String) -> Bool {
        ["rowid", "_rowid_", "oid"].contains(SQLiteNames.folded(name))
    }

    /// The rowid read by its name: `rowid`, or `oid AS oid` (SQLite calls each of its names' column rowid).
    static func rowIDColumn(_ name: String) -> String {
        name == "rowid" ? name : SQLiteNames.quoted(name) + " AS " + SQLiteNames.quoted(name)
    }

    /// The name a column of `columns` stands for: a quoted one without its quotes, a bare one as written; an expression as
    /// written.
    static func columnName(_ written: String) -> String {
        let reader = SQLiteConditionReader(written)
        if reader.tokens.count == 1, let name = reader.name(at: 0) { return name }
        return written
    }

    /// The text without the space around it, without the clause's own keywords when they were typed too (`WHERE`,
    /// `ORDER BY`) and without semicolons after it; "" when nothing but comments is left.
    static func clauseText(_ text: String, dropping words: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = SQLiteSource(trimmed)
        if let last = source.tokens.last, source.isMark(last, ";") {
            return clauseText(source.text(NSRange(location: 0, length: last.location)), dropping: words)
        }
        let code = source.codeTokens
        guard !code.isEmpty else { return "" }
        guard code.count >= words.count, zip(code, words).allSatisfy({ source.isWord($0, $1) }),
              source.tokens.first.map({ $0.range == code[0].range }) == true else { return trimmed }
        guard code.count > words.count else { return "" }
        let rest = code[words.count].location
        return source.text(NSRange(location: rest, length: source.units.count - rest)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the text ends in a `--` comment, which runs to the end of its line.
    static func endsInLineComment(_ text: String) -> Bool {
        let source = SQLiteSource(text)
        guard let last = source.tokens.last, last.kind == .comment else { return false }
        return source.text(of: last).hasPrefix("--")
    }
}

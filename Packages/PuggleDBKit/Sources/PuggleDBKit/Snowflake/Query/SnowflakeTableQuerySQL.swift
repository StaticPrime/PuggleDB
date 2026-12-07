import Foundation

/// The SQL a Snowflake table tab sends: a page with LIMIT … OFFSET, the count, and the whole SELECT, each naming the
/// object fully (`SHOP.PUBLIC.ORDERS`).
///
/// Pages are ordered so they don't overlap: by the filter bar's ORDER BY, then by the primary key's columns it doesn't
/// name; a table without a key and without a sort comes in Snowflake's order. Columns asked for are read with the key's
/// columns they leave out, so edited rows can be found again. A clause's own keywords typed with it (`WHERE qty > 1`,
/// `ORDER BY name`) and semicolons after it are left out, and a clause ending in a `--` or `//` comment ends its line,
/// so the comment can't swallow what follows.
enum SnowflakeTableQuerySQL {
    /// One page's SELECT, ordered so pages don't overlap.
    static func page(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        var sql = "SELECT " + selectList(query, identity: identity) + " FROM " + SnowflakeNames.qualified(query.object)
        var endsInComment = false
        let condition = clauseText(query.whereClause, dropping: ["where"])
        if !condition.isEmpty {
            sql += " WHERE " + condition
            endsInComment = endsInLineComment(condition)
        }
        let sort = clauseText(query.orderBy, dropping: ["order", "by"])
        let sorted = Set(SnowflakeConditionReader.sort(sort).filter { !$0.isExpression }.map(\.column))
        let tieBreakers = identity.filter { !sorted.contains($0) }.map(SnowflakeNames.quoted)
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

    /// `SELECT COUNT(*) FROM … WHERE …`.
    static func count(_ query: RelationalTableQuery) -> String {
        var sql = "SELECT COUNT(*) FROM " + SnowflakeNames.qualified(query.object)
        let condition = clauseText(query.whereClause, dropping: ["where"])
        if !condition.isEmpty { sql += " WHERE " + condition + (endsInLineComment(condition) ? "\n" : "") }
        return sql
    }

    /// The whole SELECT, with the filter bar's WHERE and ORDER BY and no paging.
    static func select(_ query: RelationalTableQuery) -> String {
        var sql = "SELECT " + selectList(query, identity: []) + " FROM " + SnowflakeNames.qualified(query.object)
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

    /// `*`, or the columns asked for with the identity columns they leave out.
    static func selectList(_ query: RelationalTableQuery, identity: [String]) -> String {
        let columns = query.columns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !columns.isEmpty else { return "*" }
        let named = Set(columns.map(SnowflakeNames.resolved))
        let keys = identity.filter { !named.contains($0) }.map(SnowflakeNames.quoted)
        return (columns + keys).joined(separator: ", ")
    }

    /// The text without the space around it, without the clause's own keywords when they were typed too (`WHERE`,
    /// `ORDER BY`) and without semicolons after it; "" when nothing but comments is left.
    static func clauseText(_ text: String, dropping words: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = SnowflakeSource(trimmed)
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

    /// Whether the text ends in a `--` or `//` comment, which runs to the end of its line.
    static func endsInLineComment(_ text: String) -> Bool {
        let source = SnowflakeSource(text)
        guard let last = source.tokens.last, last.kind == .comment else { return false }
        return !source.text(of: last).hasPrefix("/*")
    }
}

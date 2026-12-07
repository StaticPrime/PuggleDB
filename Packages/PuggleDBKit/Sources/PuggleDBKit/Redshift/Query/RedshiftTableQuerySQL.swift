import Foundation

/// The SQL a Redshift table tab sends: a page with LIMIT … OFFSET, the count, and the whole SELECT, each naming the
/// object by its schema (`public.orders`), or by its database too when it's in another one.
///
/// A result holds its WLM slot and memory on the cluster until it's read to the end or cancelled, so a page asks for no
/// more rows than it shows. Pages are ordered so they don't overlap: by the filter bar's ORDER BY, then by the key's
/// columns it doesn't name; a table without a key and without a sort comes in Redshift's order, which another page may
/// not keep. Columns asked for are read with the key's columns they leave out, so edited rows can be found again. A
/// clause's own keywords typed with it (`WHERE qty > 1`, `ORDER BY name`) and semicolons after it are left out, and a
/// clause ending in a `--` comment ends its line, so the comment can't swallow what follows.
struct RedshiftTableQuerySQL {
    let dialect: RedshiftDialect

    /// One page's SELECT, ordered so pages don't overlap.
    func page(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        var sql = "SELECT " + selectList(query, identity: identity) + " FROM " + dialect.qualifiedName(query.object)
        var endsInComment = false
        let condition = clauseText(query.whereClause, dropping: ["where"])
        if !condition.isEmpty {
            sql += " WHERE " + condition
            endsInComment = endsInLineComment(condition)
        }
        let sort = clauseText(query.orderBy, dropping: ["order", "by"])
        let sorted = RedshiftConditionReader(dialect: dialect).sort(sort).filter { !$0.isExpression }.map(\.column)
        let tieBreakers = identity.filter { key in !sorted.contains { isSameName($0, key) } }.map(dialect.quoteIdentifier)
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
    func count(_ query: RelationalTableQuery) -> String {
        var sql = "SELECT COUNT(*) FROM " + dialect.qualifiedName(query.object)
        let condition = clauseText(query.whereClause, dropping: ["where"])
        if !condition.isEmpty { sql += " WHERE " + condition + (endsInLineComment(condition) ? "\n" : "") }
        return sql
    }

    /// The whole SELECT, with the filter bar's WHERE and ORDER BY and no paging.
    func select(_ query: RelationalTableQuery) -> String {
        var sql = "SELECT " + selectList(query, identity: []) + " FROM " + dialect.qualifiedName(query.object)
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
    func selectList(_ query: RelationalTableQuery, identity: [String]) -> String {
        let columns = query.columns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !columns.isEmpty else { return "*" }
        let named = columns.compactMap { column -> String? in
            let text = RedshiftConditionText(column, dialect: dialect)
            return text.tokens.count == 1 ? text.name(at: 0) : nil
        }
        let keys = identity.filter { key in !named.contains { isSameName($0, key) } }.map(dialect.quoteIdentifier)
        return (columns + keys).joined(separator: ", ")
    }

    /// The text without the space around it, without the clause's own keywords when they were typed too (`WHERE`,
    /// `ORDER BY`) and without semicolons after it; "" when nothing but comments is left.
    func clauseText(_ text: String, dropping words: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = RedshiftConditionText(trimmed, dialect: dialect)
        if let last = source.all.last, last.kind == .punctuation || last.kind == .operator, source.text(of: last) == ";" {
            return clauseText(source.text.substring(to: last.range.location), dropping: words)
        }
        let code = source.tokens
        guard !code.isEmpty else { return "" }
        guard code.count >= words.count, words.indices.allSatisfy({ source.isWord($0, words[$0]) }),
              source.all.first.map({ $0.range == code[0].range }) == true else { return trimmed }
        guard code.count > words.count else { return "" }
        let rest = code[words.count].range.location
        return source.text.substring(from: rest).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether two column names are one to the session.
    func isSameName(_ left: String, _ right: String) -> Bool {
        RedshiftConditionText.isSameName(left, right, caseSensitive: dialect.isCaseSensitiveIdentifier)
    }

    /// Whether the text ends in a `--` comment, which runs to the end of its line.
    func endsInLineComment(_ text: String) -> Bool {
        RedshiftConditionText(text, dialect: dialect).endsInLineComment
    }
}

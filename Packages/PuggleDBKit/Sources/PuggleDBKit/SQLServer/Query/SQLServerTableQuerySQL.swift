import Foundation

/// The T-SQL a table tab sends: a page with OFFSET … FETCH, the count, and the whole SELECT.
///
/// Pages are ordered so they don’t overlap: by the filter bar’s ORDER BY, then by the row identity columns it doesn’t
/// name; with neither, by `(SELECT NULL)`, since OFFSET needs an ORDER BY. A clause’s own keywords typed with it
/// (`WHERE status = 1`, `ORDER BY id`) are taken off, and a clause ending in a `--` comment ends its line, so the comment
/// can’t swallow what follows. Objects are named with their schema and no database: the SQL runs in the object’s
/// database.
enum SQLServerTableQuerySQL {
    /// One page’s SELECT, ordered so pages don’t overlap.
    static func page(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        var sql = "SELECT " + selectList(query, identity: identity) + " FROM " + SQLServerQueryText.qualified(query.object)
        var endsInComment = false
        let condition = conditionText(query.whereClause)
        if !condition.isEmpty {
            sql += " WHERE " + condition
            endsInComment = endsInLineComment(condition)
        }
        sql += (endsInComment ? "\n" : " ") + "ORDER BY " + pageOrder(query, identity: identity, endsInComment: &endsInComment)
        sql += (endsInComment ? "\n" : " ") + "OFFSET \(max(offset, 0)) ROWS FETCH NEXT \(max(limit, 1)) ROWS ONLY"
        return sql
    }

    /// The SELECT that counts the query’s rows.
    static func count(_ query: RelationalTableQuery) -> String {
        var sql = "SELECT COUNT_BIG(*) AS [count] FROM " + SQLServerQueryText.qualified(query.object)
        let condition = conditionText(query.whereClause)
        if !condition.isEmpty {
            sql += " WHERE " + condition
            if endsInLineComment(condition) { sql += "\n" }
        }
        return sql
    }

    /// The whole SELECT, with the filter bar’s WHERE and ORDER BY and no paging.
    static func select(_ query: RelationalTableQuery) -> String {
        var sql = "SELECT " + selectList(query, identity: []) + " FROM " + SQLServerQueryText.qualified(query.object)
        var endsInComment = false
        let condition = conditionText(query.whereClause)
        if !condition.isEmpty {
            sql += " WHERE " + condition
            endsInComment = endsInLineComment(condition)
        }
        let sort = sortText(query.orderBy)
        if !sort.isEmpty {
            sql += (endsInComment ? "\n" : " ") + "ORDER BY " + sort
            endsInComment = endsInLineComment(sort)
        }
        return sql + (endsInComment ? "\n" : "")
    }

    /// The ORDER BY list of a page: the filter bar’s, then the identity columns it doesn’t sort by, told apart scalar by
    /// scalar (a key column whose name differs only in how an accent is written from a sorted one's, which a binary
    /// collation keeps apart, still breaks ties); `(SELECT NULL)` with neither. Sets `endsInComment` when the list ends
    /// in a `--` comment.
    private static func pageOrder(_ query: RelationalTableQuery, identity: [String], endsInComment: inout Bool) -> String {
        let sort = sortText(query.orderBy)
        let sorted = Set(SQLServerConditionReader.sort(from: sort).filter { !$0.isExpression }.map { ScalarName($0.column) })
        let tieBreakers = identity.filter { !sorted.contains(ScalarName($0)) }.map(SQLServerQueryText.bracketed)
        guard !sort.isEmpty else {
            endsInComment = false
            return tieBreakers.isEmpty ? "(SELECT NULL)" : tieBreakers.joined(separator: ", ")
        }
        guard !tieBreakers.isEmpty else {
            endsInComment = endsInLineComment(sort)
            return sort
        }
        endsInComment = false
        return sort + (endsInLineComment(sort) ? "\n" : "") + ", " + tieBreakers.joined(separator: ", ")
    }

    /// `*`, or the columns asked for and the identity columns they leave out, told apart scalar by scalar: a key column
    /// whose name differs only in how an accent is written from one asked for is still read, so its rows can be found.
    private static func selectList(_ query: RelationalTableQuery, identity: [String]) -> String {
        let columns = query.columns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !columns.isEmpty else { return "*" }
        let named = Set(columns.map { ScalarName(columnName($0)) })
        let missing = identity.filter { !named.contains(ScalarName($0)) }.map(SQLServerQueryText.bracketed)
        return (columns + missing).joined(separator: ", ")
    }

    /// The name a column of `columns` stands for: a bracketed or double-quoted one without its quotes, a bare one as
    /// written; an expression as written.
    static func columnName(_ written: String) -> String {
        let list = SQLServerBuilderTokens.List(written)
        if list.count == 1, let token = list.token(0), let name = list.source.name(token) { return name }
        return written
    }

    /// The filter as `clauseText(_:dropping:)` gives it, or nothing when it’s nothing but comments: no filter, since
    /// WHERE with nothing after it is an error.
    private static func conditionText(_ whereClause: String) -> String {
        let condition = clauseText(whereClause, dropping: ["where"])
        return SQLServerBuilderTokens.List(condition).count > 0 ? condition : ""
    }

    /// The text without the space around it, and without the clause’s own keywords when they were typed too.
    static func clauseText(_ text: String, dropping keywords: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = SQLServerBuilderTokens.List(trimmed)
        guard list.count > keywords.count, keywords.indices.allSatisfy({ list.isWord($0, keywords[$0]) }),
              let next = list.token(keywords.count) else { return trimmed }
        return list.source.text(NSRange(location: next.range.location, length: list.source.text.length - next.range.location))
    }

    /// The sort as `clauseText(_:dropping:)` gives it, or nothing when it’s nothing but comments: no sort, since ORDER BY
    /// with nothing after it is an error.
    private static func sortText(_ orderBy: String) -> String {
        let sort = clauseText(orderBy, dropping: ["order", "by"])
        return SQLServerBuilderTokens.List(sort).count > 0 ? sort : ""
    }

    /// Whether the text’s last token is a `--` comment, which runs to the end of its line.
    static func endsInLineComment(_ text: String) -> Bool {
        let source = SQLServerBuilderTokens(text)
        guard let last = source.tokens.last, last.kind == .comment else { return false }
        return source.text(of: last).unicodeScalars.first == "-"
    }
}

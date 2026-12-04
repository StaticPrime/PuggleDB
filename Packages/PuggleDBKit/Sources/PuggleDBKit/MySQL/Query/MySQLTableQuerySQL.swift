import Foundation

/// The SQL a table tab sends: a page with LIMIT … OFFSET, the count, and the whole SELECT.
///
/// Pages are ordered so they don’t overlap: by the filter bar’s ORDER BY, then by the row identity columns it doesn’t
/// name. With neither there’s no ORDER BY, and the rows come in the server’s order (an InnoDB table without a key reads
/// in the order of its hidden row ID, which stays put between pages unless rows change). A clause’s own keywords typed
/// with it (`WHERE status = 1`, `ORDER BY id`) are taken off, and a clause ending in a `#` or `-- ` comment ends its line,
/// so the comment can’t swallow what follows. Objects are named with their database, in backticks.
enum MySQLTableQuerySQL {
    /// One page’s SELECT, ordered so pages don’t overlap.
    static func page(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String], mode: MySQLBuilderTokens.Mode) -> String {
        var sql = "SELECT " + selectList(query, identity: identity, mode: mode) + " FROM " + MySQLQueryText.qualified(query.object)
        var endsInComment = false
        let condition = conditionText(query.whereClause, mode: mode)
        if !condition.isEmpty {
            sql += " WHERE " + condition
            endsInComment = endsInLineComment(condition, mode: mode)
        }
        if let order = pageOrder(query, identity: identity, mode: mode, endsInComment: &endsInComment) {
            sql += (endsInComment ? "\n" : " ") + "ORDER BY " + order
        }
        sql += (endsInComment ? "\n" : " ") + "LIMIT \(max(limit, 1)) OFFSET \(max(offset, 0))"
        return sql
    }

    /// The SELECT that counts the query’s rows.
    static func count(_ query: RelationalTableQuery, mode: MySQLBuilderTokens.Mode) -> String {
        var sql = "SELECT COUNT(*) AS `count` FROM " + MySQLQueryText.qualified(query.object)
        let condition = conditionText(query.whereClause, mode: mode)
        if !condition.isEmpty {
            sql += " WHERE " + condition
            if endsInLineComment(condition, mode: mode) { sql += "\n" }
        }
        return sql
    }

    /// The whole SELECT, with the filter bar’s WHERE and ORDER BY and no paging.
    static func select(_ query: RelationalTableQuery, mode: MySQLBuilderTokens.Mode) -> String {
        var sql = "SELECT " + selectList(query, identity: [], mode: mode) + " FROM " + MySQLQueryText.qualified(query.object)
        var endsInComment = false
        let condition = conditionText(query.whereClause, mode: mode)
        if !condition.isEmpty {
            sql += " WHERE " + condition
            endsInComment = endsInLineComment(condition, mode: mode)
        }
        let sort = sortText(query.orderBy, mode: mode)
        if !sort.isEmpty {
            sql += (endsInComment ? "\n" : " ") + "ORDER BY " + sort
            endsInComment = endsInLineComment(sort, mode: mode)
        }
        return sql + (endsInComment ? "\n" : "")
    }

    /// The ORDER BY list of a page: the filter bar’s, then the identity columns it doesn’t sort by, told apart without
    /// regard to case but scalar by scalar (a key column whose name differs only in how an accent is written from a
    /// sorted one's, which MySQL keeps apart, still breaks ties); nil with neither. Sets `endsInComment` when the list
    /// ends in a line comment.
    private static func pageOrder(_ query: RelationalTableQuery, identity: [String], mode: MySQLBuilderTokens.Mode, endsInComment: inout Bool) -> String? {
        let sort = sortText(query.orderBy, mode: mode)
        let sorted = Set(MySQLConditionReader.sort(from: sort, mode: mode).filter { !$0.isExpression }.map { ScalarName($0.column.lowercased()) })
        let tieBreakers = identity.filter { !sorted.contains(ScalarName($0.lowercased())) }.map(MySQLQueryText.quotedIfNeeded)
        guard !sort.isEmpty else {
            if tieBreakers.isEmpty { return nil }
            endsInComment = false
            return tieBreakers.joined(separator: ", ")
        }
        guard !tieBreakers.isEmpty else {
            endsInComment = endsInLineComment(sort, mode: mode)
            return sort
        }
        endsInComment = false
        return sort + (endsInLineComment(sort, mode: mode) ? "\n" : "") + ", " + tieBreakers.joined(separator: ", ")
    }

    /// `*`, or the columns asked for and the identity columns they leave out.
    private static func selectList(_ query: RelationalTableQuery, identity: [String], mode: MySQLBuilderTokens.Mode) -> String {
        let columns = query.columns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !columns.isEmpty else { return "*" }
        // MySQL compares column names without regard to case, and scalar by scalar otherwise: a key column whose name
        // differs only in how an accent is written from one asked for is still read, so its rows can be found.
        let named = Set(columns.map { ScalarName(columnName($0, mode: mode).lowercased()) })
        let missing = identity.filter { !named.contains(ScalarName($0.lowercased())) }.map(MySQLQueryText.quotedIfNeeded)
        return (columns + missing).joined(separator: ", ")
    }

    /// The name a column of `columns` stands for: a backticked one without its backticks, a bare one as written; an
    /// expression as written.
    static func columnName(_ written: String, mode: MySQLBuilderTokens.Mode) -> String {
        let list = MySQLBuilderTokens.List(written, mode: mode)
        if list.count == 1, let token = list.token(0), let name = list.source.name(token) { return name }
        return written
    }

    /// The filter as `clauseText(_:dropping:mode:)` gives it, or nothing when it’s nothing but comments: no filter,
    /// since WHERE with nothing after it is an error. A `/*! … */` comment is one MySQL runs, so it counts.
    private static func conditionText(_ whereClause: String, mode: MySQLBuilderTokens.Mode) -> String {
        let condition = clauseText(whereClause, dropping: ["where"], mode: mode)
        let source = MySQLBuilderTokens(condition, mode: mode)
        return source.tokens.contains { $0.kind != .comment || source.text(of: $0).hasPrefix("/*!") } ? condition : ""
    }

    /// The text without the space around it, and without the clause’s own keywords when they were typed too.
    static func clauseText(_ text: String, dropping keywords: [String], mode: MySQLBuilderTokens.Mode) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = MySQLBuilderTokens.List(trimmed, mode: mode)
        guard list.count > keywords.count, keywords.indices.allSatisfy({ list.isWord($0, keywords[$0]) }),
              let next = list.token(keywords.count) else { return trimmed }
        return list.source.text(NSRange(location: next.range.location, length: list.source.text.length - next.range.location))
    }

    /// The sort as `clauseText(_:dropping:mode:)` gives it, or nothing when it’s nothing but comments: no sort, since
    /// ORDER BY with nothing after it is an error. A `/*! … */` comment is one MySQL runs, so it counts.
    private static func sortText(_ orderBy: String, mode: MySQLBuilderTokens.Mode) -> String {
        let sort = clauseText(orderBy, dropping: ["order", "by"], mode: mode)
        let source = MySQLBuilderTokens(sort, mode: mode)
        return source.tokens.contains { $0.kind != .comment || source.text(of: $0).hasPrefix("/*!") } ? sort : ""
    }

    /// Whether the text’s last token is a `#` or `-- ` comment, which runs to the end of its line.
    static func endsInLineComment(_ text: String, mode: MySQLBuilderTokens.Mode) -> Bool {
        let source = MySQLBuilderTokens(text, mode: mode)
        guard let last = source.tokens.last, last.kind == .comment else { return false }
        return !source.text(of: last).hasPrefix("/*")
    }
}

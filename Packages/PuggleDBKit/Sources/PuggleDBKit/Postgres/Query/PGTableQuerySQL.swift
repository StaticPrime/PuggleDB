import Foundation

/// The SQL a table tab sends: its page, its count, its whole SELECT, and what's wrong with the filter bar's text.
enum PGTableQuerySQL {
    static func page(_ query: PGTableQuery, offset: Int, limit: Int, identity: [String], tieBreakers: [String]) -> String {
        "SELECT " + selectList(query, identity: identity) + " FROM " + query.relation.qualifiedName
            + clauses(query, order: true, tieBreakers: tieBreakers) + " LIMIT \(max(limit, 0)) OFFSET \(max(offset, 0))"
    }

    static func count(_ query: PGTableQuery) -> String {
        "SELECT count(*) FROM " + query.relation.qualifiedName + clauses(query, order: false)
    }

    static func select(_ query: PGTableQuery) -> String {
        "SELECT " + selectList(query, identity: []) + " FROM " + query.relation.qualifiedName + clauses(query, order: true)
    }

    /// `*`, or the columns asked for and the identity columns they leave out, told apart scalar by scalar, as PostgreSQL
    /// tells names apart: a key column whose name differs only in how an accent is written from one asked for is still
    /// read, so its rows can be found.
    private static func selectList(_ query: PGTableQuery, identity: [String]) -> String {
        let columns = query.columns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !columns.isEmpty else { return "*" }
        let named = Set(columns.map { ScalarName(columnName($0)) })
        let missing = identity.filter { !named.contains(ScalarName($0)) }.map(PostgresSQL.quoteIdentifier)
        return (columns + missing).joined(separator: ", ")
    }

    /// The name a column of `columns` stands for: a quoted one without its quotes, a bare one folded to lower case.
    static func columnName(_ written: String) -> String {
        let source = PGSource(written)
        let tokens = source.tokens.filter { $0.kind != .comment }
        if tokens.count == 1, let name = source.name(tokens[0]) { return name }
        return written
    }

    /// ` WHERE …` and ` ORDER BY …` as far as there's text for them. A sort is followed by the `tieBreakers` columns it
    /// doesn't name, so rows that tie on it come in one order whatever the LIMIT and OFFSET, and pages neither repeat
    /// nor skip them; without a sort there's no ORDER BY, and the server's order stands. A clause that ends in a `--`
    /// comment ends its line, so the comment can't swallow what follows.
    private static func clauses(_ query: PGTableQuery, order: Bool, tieBreakers identity: [String] = []) -> String {
        var sql = ""
        var endsInComment = false
        func append(_ keyword: String, _ text: String) {
            // Text of nothing but comments is no clause, since the keyword with nothing after it is an error.
            let source = PGSource(text)
            guard PGTokenList(source).count > 0 else { return }
            sql += (endsInComment ? "\n" : " ") + keyword + " " + text
            endsInComment = source.tokens.last.map(source.isLineComment) ?? false
        }
        let condition = text(query.whereClause, dropping: ["where"])
        if !condition.isEmpty { append("WHERE", condition) }
        if order {
            let sort = sortText(query.orderBy)
            if !sort.isEmpty {
                append("ORDER BY", sort)
                let unnamed = columns(identity, notNamedBy: sort)
                if !unnamed.isEmpty {
                    sql += (endsInComment ? "\n" : "") + ", " + unnamed.joined(separator: ", ")
                    endsInComment = false
                }
            }
        }
        return sql + (endsInComment ? "\n" : "")
    }

    /// The columns of `identity` that `sort` doesn't sort by, quoted as needed. The sort's plain column names are read
    /// as `columnName(_:)` reads them, a quoted one without its quotes and a bare one folded to lower case, and told
    /// apart scalar by scalar; a reserved word is the server's own (`user` is the user's name), and an expression names
    /// no column, so the key still follows it.
    private static func columns(_ identity: [String], notNamedBy sort: String) -> [String] {
        guard !identity.isEmpty else { return [] }
        let sorted = Set(PGConditionParser.sort(from: sort).filter { !$0.isExpression }.map { ScalarName($0.column) })
        return identity.filter { !sorted.contains(ScalarName($0)) }.map(PostgresSQL.quoteIdentifier)
    }

    /// The text without the space around it, and without the clause's own keywords when they were typed too
    /// (`WHERE status = 'a'`, `ORDER BY name`).
    static func text(_ text: String, dropping keywords: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = PGTokenList(PGSource(trimmed))
        guard list.count > keywords.count, keywords.indices.allSatisfy({ list.isWord($0, keywords[$0]) }),
              let next = list.token(keywords.count) else { return trimmed }
        return list.source.text(NSRange(location: next.range.location, length: list.source.units.count - next.range.location))
    }

    /// The sort as `text(_:dropping:)` gives it, or nothing when it's nothing but comments: no sort, since ORDER BY with
    /// nothing after it is an error.
    private static func sortText(_ orderBy: String) -> String {
        let sort = text(orderBy, dropping: ["order", "by"])
        return PGTokenList(PGSource(sort)).count > 0 ? sort : ""
    }

    // MARK: Problems

    static func problems(_ query: PGTableQuery) -> (whereProblem: (String, NSRange)?, orderByProblem: (String, NSRange)?) {
        (problem(in: query.whereClause), problem(in: query.orderBy))
    }

    /// The first thing in a clause's text that keeps it from being sent: an unclosed quote or comment, a parenthesis or
    /// bracket that's unbalanced, a semicolon.
    static func problem(in text: String) -> (String, NSRange)? {
        let source = PGSource(text)
        var problems: [(String, NSRange)] = []
        var open: [PGToken] = []
        for token in source.tokens {
            if token.isUnterminated {
                let units = source.units[token.range.location..<token.end]
                // Up to the quote, whatever the mark after it.
                let opening = units.prefix { $0 != 0x27 && $0 != 0x22 }.count + 1
                switch token.kind {
                case .string:
                    problems.append(("This string isn't closed: it needs a ' at its end.", NSRange(location: token.range.location, length: opening)))
                case .quotedIdentifier:
                    problems.append(("This quoted name isn't closed: it needs a \" at its end.", NSRange(location: token.range.location, length: opening)))
                case .dollarString:
                    let tag = NSRange(location: token.range.location, length: units.dropFirst().prefix { $0 != 0x24 }.count + 2)
                    problems.append(("This dollar-quoted string isn't closed: it needs \(source.text(tag)) at its end.", tag))
                case .comment:
                    problems.append(("This comment isn't closed: it needs */ at its end.", NSRange(location: token.range.location, length: 2)))
                default:
                    break
                }
                continue
            }
            switch (token.kind, source.text(of: token)) {
            case (.punctuation, "("), (.punctuation, "["):
                open.append(token)
            case (.punctuation, ")"), (.punctuation, "]"):
                let opening = source.text(of: token) == ")" ? "(" : "["
                if let last = open.last, source.text(of: last) == opening {
                    open.removeLast()
                } else {
                    let what = opening == "(" ? "parenthesis" : "bracket"
                    problems.append(("This \(what) closes nothing.", token.range))
                }
            case (.punctuation, ";"):
                problems.append(("A semicolon would end the statement here.", token.range))
            default:
                break
            }
        }
        for token in open {
            let what = source.text(of: token) == "(" ? "parenthesis" : "bracket"
            problems.append(("This \(what) isn't closed.", token.range))
        }
        return problems.min { $0.1.location < $1.1.location }
    }
}

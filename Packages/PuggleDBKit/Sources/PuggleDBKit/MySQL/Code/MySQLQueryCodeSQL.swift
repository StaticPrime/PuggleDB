import Foundation

/// A statement’s MySQL as the libraries take it: its `?` placeholders (found outside strings, quoted names and comments),
/// counted and rewritten for libraries that mark parameters another way, and whether it returns rows.
enum MySQLQueryCodeSQL {
    /// How many `?` placeholders the statement has.
    static func placeholderCount(_ sql: String) -> Int {
        let source = MySQLBuilderTokens(sql)
        return source.tokens.filter { $0.kind == .punctuation && source.text(of: $0) == "?" }.count
    }

    /// The SQL with each `?` placeholder replaced by `marker(position)`, and with `escapingPercent` every other `%`
    /// doubled (in strings and comments too), as a library that formats the statement with `%` reads it back.
    static func rewritten(_ sql: String, marker: (Int) -> String, escapingPercent: Bool) -> String {
        let source = MySQLBuilderTokens(sql)
        var result = ""
        var position = 0
        var index = 0
        func plain(_ range: NSRange) -> String {
            let text = source.text(range)
            return escapingPercent ? MySQLQuoting.doubling("%", in: text) : text
        }
        for token in source.tokens where token.kind == .punctuation && source.text(of: token) == "?" {
            result += plain(NSRange(location: position, length: token.range.location - position))
            result += marker(index)
            index += 1
            position = token.end
        }
        result += plain(NSRange(location: position, length: source.text.length - position))
        return result
    }

    /// Whether running the statement returns rows: it starts with SELECT, SHOW, DESCRIBE, EXPLAIN, TABLE, VALUES or HELP,
    /// is a WITH that leads to a SELECT, or runs a procedure (which may).
    static func returnsRows(_ sql: String) -> Bool {
        switch MySQLExplain.kind(of: sql) {
        case "SELECT", "SHOW", "DESCRIBE", "DESC", "EXPLAIN", "TABLE", "VALUES", "HELP", "CALL", "CHECK", "ANALYZE", "OPTIMIZE", "REPAIR", "CHECKSUM": true
        default: false
        }
    }

    /// Whether a statement returns rows on MariaDB: as on MySQL, or an INSERT, REPLACE or DELETE with RETURNING.
    static func returnsRowsOnMariaDB(_ sql: String) -> Bool {
        if returnsRows(sql) { return true }
        guard ["INSERT", "REPLACE", "DELETE"].contains(MySQLExplain.kind(of: sql)) else { return false }
        var mode = MySQLSyntaxMode()
        mode.isMariaDB = true
        let list = MySQLTokenList(MySQLSplit(sql, mode: mode, clientCommands: false))
        return (0..<list.count).contains { list.isWord($0, "returning") }
    }
}

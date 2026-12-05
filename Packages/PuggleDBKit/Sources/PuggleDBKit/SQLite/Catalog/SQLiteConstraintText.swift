import Foundation

/// What a constraint's text says, read from the text a CREATE TABLE has for it: the columns it names, a CHECK's or
/// generated column's expression, a default's value, a collation, and a foreign key's parts.
enum SQLiteConstraintText {
    /// A foreign key's parts, as its REFERENCES clause writes them.
    struct ForeignKey: Hashable, Sendable {
        var columns: [String]
        var table: String
        var referencedColumns: [String]
        var onDelete: String?
        var onUpdate: String?
        var match: String?
        var isDeferrable: Bool
        var isInitiallyDeferred: Bool
    }

    /// The text inside the first pair of parentheses at the top level, as written: a CHECK's condition, a generated
    /// column's expression, a parenthesized default.
    static func parenthesized(_ text: String) -> String? {
        let source = SQLiteSource(text)
        guard let open = source.tokens.firstIndex(where: { source.isMark($0, "(") }) else { return nil }
        var depth = 0
        for index in open..<source.tokens.count {
            let token = source.tokens[index]
            if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") {
                depth -= 1
                if depth == 0 {
                    let start = source.tokens[open].end
                    return source.text(NSRange(location: start, length: token.location - start)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return nil
    }

    /// The names in the first parenthesized list, each without what follows it (`COLLATE x`, `ASC`): a key's columns.
    static func columnList(_ text: String) -> [String] {
        let source = SQLiteSource(text)
        let tokens = source.codeTokens
        guard let open = tokens.firstIndex(where: { source.isMark($0, "(") }) else { return [] }
        return names(in: tokens, from: open, source: source).names
    }

    /// The names of a parenthesized list that starts at `open`, and the index past its closing parenthesis.
    private static func names(in tokens: [SQLiteSource.Token], from open: Int, source: SQLiteSource) -> (names: [String], end: Int) {
        var names: [String] = []
        var depth = 0
        var expectsName = true
        var index = open
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            if source.isMark(token, "(") {
                depth += 1
                continue
            }
            if source.isMark(token, ")") {
                depth -= 1
                if depth == 0 { break }
                continue
            }
            guard depth == 1 else { continue }
            if source.isMark(token, ",") {
                expectsName = true
            } else if expectsName, let name = source.name(token) {
                names.append(name)
                expectsName = false
            }
        }
        return (names, index)
    }

    /// A foreign key's parts, from a table constraint (`FOREIGN KEY (a) REFERENCES p (id) …`) or a column's REFERENCES
    /// clause (`REFERENCES p (id) …`, whose column is `column`).
    static func foreignKey(_ text: String, column: String? = nil) -> ForeignKey? {
        let source = SQLiteSource(text)
        let tokens = source.codeTokens
        var index = 0
        var columns: [String] = column.map { [$0] } ?? []
        if source.isWord(tokens.first, "foreign") {
            guard let open = tokens.firstIndex(where: { source.isMark($0, "(") }) else { return nil }
            let list = names(in: tokens, from: open, source: source)
            columns = list.names
            index = list.end
        }
        guard index < tokens.count, source.isWord(tokens[index], "references"), index + 1 < tokens.count,
              let table = source.name(tokens[index + 1]) else { return nil }
        index += 2
        var referenced: [String] = []
        if index < tokens.count, source.isMark(tokens[index], "(") {
            let list = names(in: tokens, from: index, source: source)
            referenced = list.names
            index = list.end
        }
        var key = ForeignKey(columns: columns, table: table, referencedColumns: referenced, isDeferrable: false, isInitiallyDeferred: false)
        func word(_ offset: Int = 0) -> String? { index + offset < tokens.count ? source.word(tokens[index + offset]) : nil }
        while index < tokens.count {
            if word() == "on", let event = word(1) {
                var action = word(2)?.uppercased() ?? ""
                var length = 3
                if action == "SET" || action == "NO" {
                    action += " " + (word(3)?.uppercased() ?? "")
                    length = 4
                }
                if event == "delete" { key.onDelete = action } else if event == "update" { key.onUpdate = action }
                index += length
            } else if word() == "match" {
                key.match = index + 1 < tokens.count ? source.name(tokens[index + 1]) : nil
                index += 2
            } else if word() == "not", word(1) == "deferrable" {
                index += 2
                if word() == "initially" { index += 2 }
            } else if word() == "deferrable" {
                key.isDeferrable = true
                index += 1
                if word() == "initially" {
                    key.isInitiallyDeferred = word(1) == "deferred"
                    index += 2
                }
            } else {
                index += 1
            }
        }
        return key
    }

    /// A default's value as written after DEFAULT: `'x'`, `-1`, `(1 + 2)`, `CURRENT_TIMESTAMP`.
    static func defaultValue(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("default") else { return trimmed }
        return trimmed.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A COLLATE constraint's collation.
    static func collation(_ text: String) -> String? {
        let source = SQLiteSource(text)
        let tokens = source.codeTokens
        guard tokens.count >= 2, source.isWord(tokens[0], "collate") else { return nil }
        return source.name(tokens[1])
    }

    /// Whether a column's PRIMARY KEY says AUTOINCREMENT.
    static func isAutoIncrement(_ text: String) -> Bool {
        let source = SQLiteSource(text)
        return source.codeTokens.contains { source.isWord($0, "autoincrement") }
    }

    /// Whether a column's PRIMARY KEY says DESC (an INTEGER PRIMARY KEY DESC column isn't the rowid).
    static func isDescending(_ text: String) -> Bool {
        let source = SQLiteSource(text)
        return source.codeTokens.contains { source.isWord($0, "desc") }
    }

    /// Whether a generated column's values are stored (STORED rather than VIRTUAL, the default).
    static func isStored(_ text: String) -> Bool {
        let source = SQLiteSource(text)
        return source.isWord(source.codeTokens.last, "stored")
    }

    /// Whether a text (an expression, a statement) names `name` outside its strings: as a word or a quoted name, in any
    /// case.
    static func mentions(_ text: String, _ name: String) -> Bool {
        let source = SQLiteSource(text)
        return source.tokens.contains { token in
            (token.kind == .word || token.kind == .quoted) && source.name(token).map { SQLiteNames.same($0, name) } == true
        }
    }
}

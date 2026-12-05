import Foundation

/// What a CREATE INDEX statement says, read from its text: each key as written, and a partial index's WHERE. SQLite's
/// PRAGMAs name an index's columns but not its expressions or its WHERE.
enum SQLiteIndexStatement {
    /// A CREATE INDEX's parts.
    struct Parts: Hashable, Sendable {
        var isUnique: Bool
        var name: String
        var table: String
        /// Each key as written, with its COLLATE and ASC or DESC.
        var keys: [String]
        /// The WHERE's condition, without the word.
        var predicate: String?
    }

    /// The statement's parts, or nil when it isn't a CREATE INDEX with a key list.
    static func parts(_ sql: String) -> Parts? {
        let source = SQLiteSource(sql)
        let tokens = source.codeTokens
        guard source.isWord(tokens.first, "create") else { return nil }
        var index = 1
        let isUnique = index < tokens.count && source.isWord(tokens[index], "unique")
        if isUnique { index += 1 }
        guard index < tokens.count, source.isWord(tokens[index], "index") else { return nil }
        index += 1
        if index + 2 < tokens.count, source.isWord(tokens[index], "if"), source.isWord(tokens[index + 1], "not"), source.isWord(tokens[index + 2], "exists") {
            index += 3
        }
        guard index < tokens.count, var name = source.name(tokens[index]) else { return nil }
        index += 1
        if index + 1 < tokens.count, source.isMark(tokens[index], "."), let second = source.name(tokens[index + 1]) {
            name = second
            index += 2
        }
        guard index + 2 < tokens.count, source.isWord(tokens[index], "on"), let table = source.name(tokens[index + 1]),
              source.isMark(tokens[index + 2], "(") else { return nil }
        index += 3
        var keys: [String] = []
        var depth = 1
        var start = index
        func key(upTo end: Int) {
            guard end > start else { return }
            let range = NSRange(location: tokens[start].location, length: tokens[end - 1].end - tokens[start].location)
            keys.append(source.text(range))
        }
        while index < tokens.count {
            let token = tokens[index]
            if source.isMark(token, "(") {
                depth += 1
            } else if source.isMark(token, ")") {
                depth -= 1
                if depth == 0 {
                    key(upTo: index)
                    break
                }
            } else if depth == 1, source.isMark(token, ",") {
                key(upTo: index)
                start = index + 1
            }
            index += 1
        }
        guard depth == 0 else { return nil }
        index += 1
        var predicate: String?
        if index < tokens.count, source.isWord(tokens[index], "where") {
            let from = tokens[index].end
            let to = tokens[tokens.count - 1].end
            predicate = source.text(NSRange(location: from, length: to - from)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return Parts(isUnique: isUnique, name: name, table: table, keys: keys, predicate: predicate)
    }

    /// Each key of the statement without its COLLATE and ASC or DESC: an expression as written, or a column's name as
    /// written.
    static func keyTexts(_ sql: String) -> [String] {
        (parts(sql)?.keys ?? []).map(bareKey)
    }

    /// A partial index's WHERE condition.
    static func predicate(_ sql: String) -> String? {
        parts(sql)?.predicate
    }

    /// A key without a trailing ASC or DESC and COLLATE name.
    static func bareKey(_ key: String) -> String {
        let source = SQLiteSource(key)
        var tokens = source.codeTokens
        if let last = tokens.last, source.isWord(last, "asc") || source.isWord(last, "desc") { tokens.removeLast() }
        if tokens.count >= 3, source.isWord(tokens[tokens.count - 2], "collate") { tokens.removeLast(2) }
        guard let first = tokens.first, let last = tokens.last else { return key }
        return source.text(NSRange(location: first.location, length: last.end - first.location))
    }
}

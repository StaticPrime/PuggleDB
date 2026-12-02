import Foundation

/// The SQL text the catalog writes for itself: backtick-quoted names, string literals, LIKE patterns, and the
/// expressions `information_schema` returns with their quotes escaped. The syntax layer has MySQL’s full quoting rules;
/// these are the few the catalog’s own queries, definitions and scripts need, so the catalog never waits on it.
enum MySQLCatalogText {
    // MARK: Names

    /// `` `name` ``, with any backtick doubled, so every name is safe in a statement.
    static func quote(_ name: String) -> String {
        "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
    }

    /// `` `database`.`name` ``, or `` `name` `` alone when the database is empty.
    static func qualified(_ database: String, _ name: String) -> String {
        database.isEmpty ? quote(name) : quote(database) + "." + quote(name)
    }

    /// An object’s `` `database`.`name` `` (MySQL has no schemas inside a database).
    static func qualified(_ ref: RelationalObjectRef) -> String {
        qualified(ref.database, ref.name)
    }

    /// An account as MySQL writes one in statements: `'jane'@'%'`.
    static func account(user: String, host: String) -> String {
        literal(user) + "@" + literal(host)
    }

    // MARK: Literals

    /// A string literal for the catalog’s own queries: `'shop'`, with quotes doubled. Text with a backslash or a control
    /// character is written as hexadecimal with an introducer (`_utf8mb4 X'…'`), which reads the same whatever
    /// `sql_mode` says about backslashes.
    static func literal(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0 == "\\" || $0.value < 0x20 || $0.value == 0x7F }) else {
            return "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
        }
        return "_utf8mb4 X'" + Data(text.utf8).map { String(format: "%02X", $0) }.joined() + "'"
    }

    /// A string literal for a script or a statement the person reads: quotes doubled and, unless the server’s
    /// `sql_mode` has `NO_BACKSLASH_ESCAPES`, backslashes doubled and control characters escaped.
    static func scriptLiteral(_ text: String, noBackslashEscapes: Bool = false) -> String {
        guard !noBackslashEscapes else { return "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
        var escaped = "'"
        for scalar in text.unicodeScalars {
            switch scalar {
            case "'": escaped += "''"
            case "\\": escaped += "\\\\"
            case "\0": escaped += "\\0"
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\u{1A}": escaped += "\\Z"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped + "'"
    }

    /// Whether a server’s `sql_mode` makes backslashes ordinary characters in string literals.
    static func noBackslashEscapes(_ server: MySQLServerInfo?) -> Bool {
        server?.sqlMode.uppercased().split(separator: ",").contains("NO_BACKSLASH_ESCAPES") ?? false
    }

    // MARK: Patterns

    /// Text made literal in a LIKE pattern that uses `ESCAPE '!'`: `!`, `%` and `_` each get a `!`.
    static func likeEscaped(_ text: String) -> String {
        var escaped = ""
        for character in text {
            if character == "!" || character == "%" || character == "_" { escaped.append("!") }
            escaped.append(character)
        }
        return escaped
    }

    /// The lower-case LIKE pattern (for `ESCAPE '!'`) for a search field’s text: names that contain it anywhere. `*` and
    /// `%` stand for any run of characters; everything else matches itself.
    static func searchPattern(_ text: String) -> String {
        var pattern = "%"
        for character in text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch character {
            case "*", "%": pattern.append("%")
            case "!", "_": pattern.append("!"); pattern.append(character)
            default: pattern.append(character)
            }
        }
        if !pattern.hasSuffix("%") { pattern.append("%") }
        return pattern
    }

    // MARK: Expressions

    /// An expression as `information_schema` stores it (generated columns, expression defaults, checks, functional
    /// index parts), with the extra level of escaping taken off: `concat(_utf8mb4\'a\')` becomes
    /// `concat(_utf8mb4'a')`. What’s left is the expression as `SHOW CREATE TABLE` writes it.
    static func unescapedExpression(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        var result = ""
        var iterator = text.makeIterator()
        while let character = iterator.next() {
            guard character == "\\" else {
                result.append(character)
                continue
            }
            guard let next = iterator.next() else {
                result.append(character)
                break
            }
            if next == "'" || next == "\\" {
                result.append(next)
            } else {
                result.append(character)
                result.append(next)
            }
        }
        return result
    }

    /// Whether the whole text is one parenthesized group: `(a + b)` is, `(a) + (b)` isn’t. Quotes and backticks are
    /// skipped.
    static func isParenthesized(_ text: String) -> Bool {
        let characters = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard characters.first == "(", characters.last == ")" else { return false }
        var depth = 0
        var quote: Character?
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if let open = quote {
                if character == "\\" && open != "`" {
                    index += 2
                    continue
                }
                if character == open {
                    if index + 1 < characters.count && characters[index + 1] == open {
                        index += 2
                        continue
                    }
                    quote = nil
                }
                index += 1
                continue
            }
            switch character {
            case "'", "\"", "`": quote = character
            case "(": depth += 1
            case ")":
                depth -= 1
                if depth == 0 && index < characters.count - 1 { return false }
            default: break
            }
            index += 1
        }
        return depth == 0
    }

    /// The expression in parentheses, unless it’s one parenthesized group already.
    static func parenthesized(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isParenthesized(trimmed) ? trimmed : "(" + trimmed + ")"
    }

    // MARK: Words

    /// A count for a detail: “1 row”, “12,345 rows”; nil for an unknown count.
    static func rows(_ count: Int64?) -> String? {
        guard let count, count >= 0 else { return nil }
        return count.formatted(.number.grouping(.automatic)) + (count == 1 ? " row" : " rows")
    }

    /// A size in bytes for a property: “16 KB”.
    static func bytes(_ count: Int64?) -> String? {
        guard let count, count >= 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

/// One row of a catalog query, read by column name. Flags are read whatever text they arrive as ("YES", "Y", "1",
/// "true"), and numbers from their canonical text.
struct MySQLCatalogRow: Sendable {
    let values: [String: String?]

    init(columns: [RelationalColumn], row: RelationalRow) {
        var values: [String: String?] = [:]
        for (index, column) in columns.enumerated() where index < row.count && values[column.name.lowercased()] == nil {
            values[column.name.lowercased()] = row[index]
        }
        self.values = values
    }

    init(_ values: [String: String?]) {
        var lowered: [String: String?] = [:]
        for (key, value) in values { lowered[key.lowercased()] = value }
        self.values = lowered
    }

    /// A column the query always fills, or a reply error naming it.
    func text(_ name: String) throws -> String {
        guard let value = values[name.lowercased()], let value else { throw DatabaseError.invalidReply(InvalidReplyError(field: name)) }
        return value
    }

    /// A column that may be NULL; empty text reads as nil too when `emptyIsNil`.
    func optional(_ name: String, emptyIsNil: Bool = false) -> String? {
        guard let value = values[name.lowercased()], let value else { return nil }
        return emptyIsNil && value.isEmpty ? nil : value
    }

    /// A flag: true for "YES", "Y", "1", "true"; false for anything else and NULL.
    func bool(_ name: String) -> Bool {
        guard let value = optional(name)?.lowercased() else { return false }
        if let number = Int(value) { return number != 0 }
        return value == "yes" || value == "y" || value == "true" || value == "t"
    }

    func int(_ name: String) -> Int? {
        optional(name).flatMap(Self.integer)
    }

    func int64(_ name: String) -> Int64? {
        optional(name).flatMap { Int64($0) ?? Self.integer($0).map(Int64.init) }
    }

    func uint64(_ name: String) -> UInt64? {
        optional(name).flatMap { UInt64($0) ?? Self.integer($0).flatMap { $0 >= 0 ? UInt64($0) : nil } }
    }

    /// An integer’s text, also when it comes as a decimal with only zeros after the point ("12.000").
    private static func integer(_ text: String) -> Int? {
        if let value = Int(text) { return value }
        guard let point = text.firstIndex(of: "."), text[text.index(after: point)...].allSatisfy({ $0 == "0" }) else { return nil }
        return Int(text[..<point])
    }
}

extension RelationalResult {
    /// The rows, each readable by column name (in any case).
    var mySQLCatalogRows: [MySQLCatalogRow] {
        rows.map { MySQLCatalogRow(columns: columns, row: $0) }
    }
}

// MARK: Errors

/// A catalog problem in a sentence: an object PuggleDB can’t script, a folder the server wouldn’t list, a definition the
/// account may not see.
public struct MySQLCatalogError: LocalizedError, Hashable, Sendable {
    /// The sentence.
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

enum MySQLCatalogErrors {
    /// The error for a table or view that isn’t there (any more), shaped like MySQL’s own (1146, SQLSTATE 42S02), in a
    /// sentence that says what may have happened.
    static func missing(_ ref: RelationalObjectRef) -> RelationalStatementError {
        let name = ref.database.isEmpty ? ref.name : ref.database + "." + ref.name
        return missing("The table or view “\(name)”", number: 1146, code: "42S02")
    }

    /// The error for anything else that isn’t there (any more): a routine (1305), a trigger (1360), an event (1539).
    static func missing(_ what: String, number: Int, code: String = "HY000") -> RelationalStatementError {
        RelationalStatementError(RelationalMessage(severity: .error, code: code, number: number,
                                                   message: what + " doesn’t exist (it may have been dropped or renamed)."))
    }

    /// An error from listing something, said with what PuggleDB was listing: “PuggleDB couldn’t list the users: …”.
    static func listing(_ what: String, _ error: any Error) -> MySQLCatalogError {
        let reason = (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
        return MySQLCatalogError("PuggleDB couldn’t list \(what): \(reason)")
    }

    /// The error number of a server error, when it is one.
    static func number(_ error: any Error) -> Int? {
        (error as? any RelationalServerError)?.serverMessage.number
    }
}

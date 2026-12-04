import Foundation

/// The SQL text the catalog writes for itself: backtick-quoted names, string literals, LIKE patterns, and the
/// expressions `information_schema` returns with their quotes escaped. Names and literals are quoted by `MySQLQuoting`.
enum MySQLCatalogText {
    // MARK: Names

    /// `` `name` ``, with any backtick doubled, so every name is safe in a statement.
    static func quote(_ name: String) -> String {
        MySQLQuoting.name(name)
    }

    /// `` `database`.`name` ``, or `` `name` `` alone when the database is empty.
    static func qualified(_ database: String, _ name: String) -> String {
        MySQLQuoting.name(name, in: database)
    }

    /// An object’s `` `database`.`name` `` (MySQL has no schemas inside a database).
    static func qualified(_ ref: RelationalObjectRef) -> String {
        qualified(ref.database, ref.name)
    }

    /// An account as MySQL writes one in statements: `` `jane`@`%` ``, which reads the same whatever `sql_mode` says.
    static func account(user: String, host: String) -> String {
        quote(user) + "@" + quote(host)
    }

    /// Objects without repeats, in the order first given, told apart by their names’ bytes: canonically equivalent names,
    /// the same text to Swift, are two objects’ to MySQL.
    static func unique<Item>(_ items: [Item]) -> [Item] {
        var seen: Set<[UInt8]> = []
        return items.filter { seen.insert(Array(String(describing: $0).utf8)).inserted }
    }

    // MARK: Literals

    /// A string literal for the catalog’s own queries: `'shop'`, with quotes doubled. Text with a backslash or a control
    /// character is written as hexadecimal with an introducer (`_utf8mb4 X'…'`), which reads the same whatever
    /// `sql_mode` says about backslashes.
    static func literal(_ text: String) -> String {
        MySQLQuoting.portableString(text)
    }

    /// A string literal for a script or a statement the person reads: quotes doubled and, unless the server’s
    /// `sql_mode` has `NO_BACKSLASH_ESCAPES`, backslashes doubled and control characters escaped.
    static func scriptLiteral(_ text: String, noBackslashEscapes: Bool = false) -> String {
        MySQLQuoting.string(text, backslashEscapes: !noBackslashEscapes, onOneLine: true)
    }

    /// Whether a server’s `sql_mode` makes backslashes ordinary characters in string literals.
    static func noBackslashEscapes(_ server: MySQLServerInfo?) -> Bool {
        server?.sqlMode.uppercased().split(separator: ",").contains("NO_BACKSLASH_ESCAPES") ?? false
    }

    // MARK: Patterns

    /// Text made literal in a LIKE pattern that uses `ESCAPE '!'`: `!`, `%` and `_` each get a `!`.
    static func likeEscaped(_ text: String) -> String {
        MySQLQuoting.escapedForLike(text)
    }

    /// The lower-case LIKE pattern (for `ESCAPE '!'`) for a search field’s text: names that contain it anywhere. `*` and
    /// `%` stand for any run of characters; everything else matches itself.
    static func searchPattern(_ text: String) -> String {
        let pieces = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().unicodeScalars.split(omittingEmptySubsequences: false) { $0 == "*" || $0 == "%" }
        let pattern = "%" + pieces.map { likeEscaped(String($0)) }.joined(separator: "%")
        return pattern.unicodeScalars.last == "%" ? pattern : pattern + "%"
    }

    // MARK: Expressions

    /// An expression as `information_schema` stores it (generated columns, expression defaults, checks, functional
    /// index parts), with the extra level of escaping taken off: `concat(_utf8mb4\'a\')` becomes
    /// `concat(_utf8mb4'a')`. What’s left is the expression as `SHOW CREATE TABLE` writes it.
    static func unescapedExpression(_ text: String) -> String {
        guard MySQLQuoting.contains("\\", in: text) else { return text }
        var result = String.UnicodeScalarView()
        var iterator = text.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            guard scalar == "\\", let next = iterator.next() else {
                result.append(scalar)
                continue
            }
            if next != "'", next != "\\" { result.append(scalar) }
            result.append(next)
        }
        return String(result)
    }

    /// Whether the whole text is one parenthesized group: `(a + b)` is, `(a) + (b)` isn’t. Quotes and backticks are
    /// skipped.
    static func isParenthesized(_ text: String) -> Bool {
        let scalars = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars)
        guard scalars.first == "(", scalars.last == ")" else { return false }
        var depth = 0
        var quote: Unicode.Scalar?
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if let open = quote {
                if scalar == "\\" && open != "`" {
                    index += 2
                    continue
                }
                if scalar == open {
                    if index + 1 < scalars.count && scalars[index + 1] == open {
                        index += 2
                        continue
                    }
                    quote = nil
                }
                index += 1
                continue
            }
            switch scalar {
            case "'", "\"", "`": quote = scalar
            case "(": depth += 1
            case ")":
                depth -= 1
                if depth == 0 && index < scalars.count - 1 { return false }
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

    // MARK: Lost characters

    /// What stands where MySQL lost a character it writes its definitions’ texts without (utf8mb3 has nothing past U+FFFF, so
    /// an emoji is lost): U+FFFD, which PuggleDB’s statements refuse to write back (`MySQLDDLStatements.lostTextProblem`).
    static let lostCharacter: Unicode.Scalar = "\u{FFFD}"

    /// Whether a text holds `lostCharacter`.
    static func hasLostCharacters(_ text: String?) -> Bool {
        text?.unicodeScalars.contains(lostCharacter) ?? false
    }

    /// An expression (an expression default, a generated column’s, a check’s condition, an index part) from its
    /// `information_schema` text and `SHOW CREATE TABLE`’s, which both lose an emoji in it: the first garbles it, the second
    /// writes question marks, four for each. When the second has question marks the first doesn’t, characters were lost: the
    /// second, each “????” (each “?” when it has no such run) made `lostCharacter`. Otherwise the first, as it is.
    static func expression(_ catalog: String, shown: String?) -> String {
        func questionMarks(_ text: String) -> Int { text.unicodeScalars.reduce(0) { $0 + ($1 == "?" ? 1 : 0) } }
        guard let shown, questionMarks(shown) > questionMarks(catalog) else { return catalog }
        let marked = shown.replacingOccurrences(of: "????", with: String(lostCharacter))
        return hasLostCharacters(marked) ? marked : shown.replacingOccurrences(of: "?", with: String(lostCharacter))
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

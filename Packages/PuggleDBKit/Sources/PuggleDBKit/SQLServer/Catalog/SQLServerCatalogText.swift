import Foundation

/// The T-SQL text the catalog writes for itself: bracketed names, `N'…'` literals and LIKE patterns. The syntax layer
/// has T-SQL’s full quoting rules; these are the few the catalog’s own queries and definitions need.
enum SQLServerCatalogText {
    // MARK: Names and literals

    /// `[name]`, with any `]` doubled, so every name is safe in a statement.
    static func quote(_ name: String) -> String {
        "[" + name.replacingOccurrences(of: "]", with: "]]") + "]"
    }

    /// `[schema].[name]`, or `[name]` alone when the schema is empty.
    static func qualified(_ schema: String, _ name: String) -> String {
        schema.isEmpty ? quote(name) : quote(schema) + "." + quote(name)
    }

    /// An object’s `[schema].[name]`.
    static func qualified(_ ref: RelationalObjectRef) -> String {
        qualified(ref.schema, ref.name)
    }

    /// `N'text'`, with any `'` doubled.
    static func literal(_ text: String) -> String {
        "N'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// A literal, or `NULL` for nil.
    static func literal(_ text: String?) -> String {
        text.map(literal) ?? "NULL"
    }

    // MARK: Patterns

    /// Text made literal in a LIKE pattern that uses `ESCAPE N'\'`: `\`, `%`, `_` and `[` each get a backslash.
    static func likeEscaped(_ text: String) -> String {
        var escaped = ""
        for character in text {
            if character == "\\" || character == "%" || character == "_" || character == "[" { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    /// The LIKE pattern for a search field’s text: matches names that contain it anywhere, ignoring case as the
    /// database’s collation does. `*` and `%` stand for any run of characters (`dm_os*counters`); everything else
    /// matches itself.
    static func searchPattern(_ text: String) -> String {
        var pattern = "%"
        for character in text.trimmingCharacters(in: .whitespacesAndNewlines) {
            switch character {
            case "*", "%": pattern.append("%")
            case "\\", "_", "[": pattern.append("\\"); pattern.append(character)
            default: pattern.append(character)
            }
        }
        if !pattern.hasSuffix("%") { pattern.append("%") }
        return pattern
    }

    // MARK: Parameters

    /// A `nvarchar(128)` parameter (a name: `sysname`’s type).
    static func name(_ parameter: String, _ value: String) -> RelationalParameter {
        RelationalParameter(name: parameter, value: value, type: RelationalColumnType(name: "nvarchar(128)", category: .text))
    }

    /// A `nvarchar(4000)` parameter.
    static func text(_ parameter: String, _ value: String?) -> RelationalParameter {
        RelationalParameter(name: parameter, value: value, type: RelationalColumnType(name: "nvarchar(4000)", category: .text))
    }

    /// An `int` parameter.
    static func int(_ parameter: String, _ value: Int) -> RelationalParameter {
        RelationalParameter(name: parameter, value: String(value), type: RelationalColumnType(name: "int", category: .integer))
    }

    /// The `@name` parameter that names an object as `[schema].[name]`, for `OBJECT_ID(@name)`.
    static func objectName(_ ref: RelationalObjectRef) -> RelationalParameter {
        text("@name", qualified(ref))
    }
}

/// One row of a catalog query, read by column name. Booleans are read from `bit` columns whatever text they arrive
/// as ("1", "true"), and numbers from their canonical text.
struct SQLServerCatalogRow: Sendable {
    let values: [String: String?]

    init(columns: [RelationalColumn], row: RelationalRow) {
        var values: [String: String?] = [:]
        for (index, column) in columns.enumerated() where index < row.count && values[column.name] == nil {
            values[column.name] = row[index]
        }
        self.values = values
    }

    init(_ values: [String: String?]) {
        self.values = values
    }

    /// A column the query always fills, or a reply error naming it.
    func text(_ name: String) throws -> String {
        guard let value = values[name], let value else { throw DatabaseError.invalidReply(InvalidReplyError(field: name)) }
        return value
    }

    /// A column that may be NULL; empty text reads as nil too when `emptyIsNil`.
    func optional(_ name: String, emptyIsNil: Bool = false) -> String? {
        guard let value = values[name], let value else { return nil }
        return emptyIsNil && value.isEmpty ? nil : value
    }

    /// A `bit` (or a number used as one): true for 1, "true", "t" or "yes"; false for anything else and NULL.
    func bool(_ name: String) -> Bool {
        guard let value = optional(name)?.lowercased() else { return false }
        if let number = Int(value) { return number != 0 }
        return value == "true" || value == "t" || value == "yes"
    }

    /// A `bit` that may be NULL.
    func optionalBool(_ name: String) -> Bool? {
        optional(name) == nil ? nil : bool(name)
    }

    func int(_ name: String) -> Int? {
        optional(name).flatMap(Self.integer)
    }

    func int64(_ name: String) -> Int64? {
        optional(name).flatMap { Int64($0) ?? Self.integer($0).map(Int64.init) }
    }

    /// An integer’s text, also when it comes as a decimal with only zeros after the point ("12.000").
    private static func integer(_ text: String) -> Int? {
        if let value = Int(text) { return value }
        guard let point = text.firstIndex(of: "."), text[text.index(after: point)...].allSatisfy({ $0 == "0" }) else { return nil }
        return Int(text[..<point])
    }
}

extension RelationalResult {
    /// The rows, each readable by column name.
    var catalogRows: [SQLServerCatalogRow] {
        rows.map { SQLServerCatalogRow(columns: columns, row: $0) }
    }
}

// MARK: Errors

/// A catalog problem in a sentence: an encrypted module, an object PuggleDB can’t write out, a folder the server
/// wouldn’t list.
public struct SQLServerCatalogError: LocalizedError, Hashable, Sendable {
    /// The sentence.
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

enum SQLServerCatalogErrors {
    /// The error for an object that isn’t there (any more), shaped like the server’s own “Invalid object name” (208),
    /// in a sentence that says what may have happened.
    static func missing(_ what: String) -> RelationalStatementError {
        RelationalStatementError(RelationalMessage(severity: .error, code: "208", number: 208, state: 1, level: 16,
                                                   message: what + " doesn’t exist (it may have been dropped or renamed)."))
    }

    /// An error from listing something, said with what PuggleDB was listing: “PuggleDB couldn’t list the proxies: …”.
    static func listing(_ what: String, _ error: any Error) -> SQLServerCatalogError {
        let reason = (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
        return SQLServerCatalogError("PuggleDB couldn’t list \(what): \(reason)")
    }
}

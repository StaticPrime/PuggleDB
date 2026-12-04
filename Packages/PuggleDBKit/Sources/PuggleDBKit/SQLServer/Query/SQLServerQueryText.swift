import Foundation

/// T-SQL text the query writers share: names in brackets, string literals, numbers T-SQL reads as numbers, and the base
/// name of a column’s type.
enum SQLServerQueryText {
    // MARK: Names

    /// A name in brackets, with `]` doubled: `[Order Lines]`.
    static func bracketed(_ name: String) -> String {
        "[" + ScalarText.doubling("]", in: name) + "]"
    }

    /// A name as it is when T-SQL reads it bare (ASCII letters, digits and underscores, starting with a letter or an
    /// underscore, and not a reserved word), otherwise in brackets.
    static func quotedIfNeeded(_ name: String) -> String {
        isRegularName(name) ? name : bracketed(name)
    }

    /// Whether T-SQL reads the name bare as itself: ASCII letters, digits and underscores, starting with a letter or an
    /// underscore, at most 128 characters, and not a reserved word.
    static func isRegularName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, name.unicodeScalars.count <= 128,
              first == "_" || (first.isASCII && first.properties.isAlphabetic) else { return false }
        guard name.unicodeScalars.allSatisfy({ $0 == "_" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) }) else { return false }
        return !reservedWords.contains(name.lowercased())
    }

    /// An object’s two-part name, always in brackets: `[dbo].[Orders]` (`[Orders]` without a schema). Statements run in
    /// the object’s own database, so the database isn’t named (Azure SQL Database refuses names in other databases).
    static func qualified(_ object: RelationalObjectRef) -> String {
        object.schema.isEmpty ? bracketed(object.name) : bracketed(object.schema) + "." + bracketed(object.name)
    }

    // MARK: Literals

    /// A Unicode string literal: `N'it''s'`, joined on where T-SQL would lose characters (`TSQLText.stringLiteral`).
    static func unicodeLiteral(_ text: String) -> String {
        TSQLText.stringLiteral(text)
    }

    /// A string literal of the database’s code page: `'abc'`, joined on where T-SQL would lose characters
    /// (`TSQLText.stringLiteral`). Only for text that’s ASCII, which every code page holds.
    static func asciiLiteral(_ text: String) -> String {
        TSQLText.stringLiteral(text, national: false)
    }

    /// Whether every character is ASCII and printable or white space, so a non-Unicode literal keeps it whole.
    static func isASCII(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.isASCII }
    }

    /// Whether T-SQL reads the text as a number literal: `42`, `-3.5`, `.5`, `1.`, `1e10`, `-2.5E-3`.
    static func isNumber(_ text: String) -> Bool {
        var units = Array(text.utf8)[...]
        if let first = units.first, first == UInt8(ascii: "-") || first == UInt8(ascii: "+") { units = units.dropFirst() }
        let digits = units.prefix { (48...57).contains($0) }
        units = units.dropFirst(digits.count)
        var fraction = 0
        if units.first == UInt8(ascii: ".") {
            units = units.dropFirst()
            fraction = units.prefix { (48...57).contains($0) }.count
            units = units.dropFirst(fraction)
        }
        guard digits.count + fraction > 0 else { return false }
        if let first = units.first, first == UInt8(ascii: "e") || first == UInt8(ascii: "E") {
            units = units.dropFirst()
            if let sign = units.first, sign == UInt8(ascii: "-") || sign == UInt8(ascii: "+") { units = units.dropFirst() }
            let exponent = units.prefix { (48...57).contains($0) }.count
            guard exponent > 0 else { return false }
            units = units.dropFirst(exponent)
        }
        return units.isEmpty
    }

    /// Whether the text is a binary literal T-SQL reads as bytes: `0x`, then pairs of hex digits (`0x` alone is no
    /// bytes).
    static func isBinaryLiteral(_ text: String) -> Bool {
        let units = Array(text.utf8)
        guard units.count >= 2, units[0] == UInt8(ascii: "0"), units[1] == UInt8(ascii: "x") || units[1] == UInt8(ascii: "X") else { return false }
        let digits = units.dropFirst(2)
        return digits.count % 2 == 0 && digits.allSatisfy { isHexDigit($0) }
    }

    /// Whether a byte is an ASCII hex digit.
    static func isHexDigit(_ unit: UInt8) -> Bool {
        (48...57).contains(unit) || (65...70).contains(unit) || (97...102).contains(unit)
    }

    /// `1` or `0` for a `bit` value’s text ("1", "0", "true", "false" in any case); nil for other text.
    static func bitLiteral(_ text: String) -> String? {
        switch text.lowercased() {
        case "1", "true": "1"
        case "0", "false": "0"
        default: nil
        }
    }

    // MARK: Types

    /// A type’s base name in lower case, without its length, precision or schema: `nvarchar` for "nvarchar(40)",
    /// `datetime2` for "datetime2(7)", `geography` for "sys.geography".
    static func baseTypeName(_ type: RelationalColumnType) -> String {
        baseTypeName(type.name)
    }

    /// A type name’s base, in lower case: `decimal` for "decimal(10, 2)", `varchar` for "VARCHAR(MAX)".
    static func baseTypeName(_ name: String) -> String {
        var base = name
        if let open = base.firstIndex(of: "(") { base = String(base[..<open]) }
        base = base.trimmingCharacters(in: .whitespaces).lowercased()
        base = base.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        if base.hasPrefix("sys.") { base = String(base.dropFirst(4)) }
        return base
    }

    /// Whether a type holds bytes: `binary`, `varbinary`, `image`, `timestamp` or `rowversion`.
    static func isBinary(_ type: RelationalColumnType) -> Bool {
        type.category == .binary || ["binary", "varbinary", "image", "timestamp", "rowversion"].contains(baseTypeName(type))
    }

    /// Whether a type is a row version (`timestamp`, `rowversion`), which the server writes itself.
    static func isRowVersion(_ type: RelationalColumnType) -> Bool {
        ["timestamp", "rowversion"].contains(baseTypeName(type))
    }

    /// Whether a type is `datetime` or `smalldatetime`, whose text forms depend on SET DATEFORMAT unless written with a
    /// `T`, and whose values must be compared as their own type.
    static func isLegacyDateTime(_ type: RelationalColumnType) -> Bool {
        ["datetime", "smalldatetime"].contains(baseTypeName(type))
    }

    /// Whether a type is a non-Unicode character type that `=` and LIKE compare as it is: `char`, `varchar`.
    static func isNonUnicodeText(_ type: RelationalColumnType) -> Bool {
        ["char", "varchar"].contains(baseTypeName(type))
    }

    /// Whether `=` can compare a type’s values: not `text`, `ntext`, `image`, `xml`, `json`, `geometry`, `geography`,
    /// `vector` or `sql_variant` (whose values compare by their own base type, not by their text).
    static func isComparable(_ type: RelationalColumnType) -> Bool {
        switch type.category {
        case .xml, .json, .spatial, .vector: return false
        default: break
        }
        return !["text", "ntext", "image", "xml", "json", "geometry", "geography", "vector", "sql_variant"].contains(baseTypeName(type))
    }

    // MARK: Reserved words

    /// T-SQL’s reserved keywords, in lower case: a name that’s one of them needs brackets.
    static let reservedWords: Set<String> = [
        "add", "all", "alter", "and", "any", "as", "asc", "authorization", "backup", "begin", "between", "break", "browse", "bulk", "by",
        "cascade", "case", "check", "checkpoint", "close", "clustered", "coalesce", "collate", "column", "commit", "compute", "constraint",
        "contains", "containstable", "continue", "convert", "create", "cross", "current", "current_date", "current_time", "current_timestamp",
        "current_user", "cursor", "database", "dbcc", "deallocate", "declare", "default", "delete", "deny", "desc", "disk", "distinct",
        "distributed", "double", "drop", "dump", "else", "end", "errlvl", "escape", "except", "exec", "execute", "exists", "exit", "external",
        "fetch", "file", "fillfactor", "for", "foreign", "freetext", "freetexttable", "from", "full", "function", "goto", "grant", "group",
        "having", "holdlock", "identity", "identity_insert", "identitycol", "if", "in", "index", "inner", "insert", "intersect", "into", "is",
        "join", "key", "kill", "left", "like", "lineno", "load", "merge", "national", "nocheck", "nonclustered", "not", "null", "nullif", "of",
        "off", "offsets", "on", "open", "opendatasource", "openquery", "openrowset", "openxml", "option", "or", "order", "outer", "over",
        "percent", "pivot", "plan", "precision", "primary", "print", "proc", "procedure", "public", "raiserror", "read", "readtext",
        "reconfigure", "references", "replication", "restore", "restrict", "return", "revert", "revoke", "right", "rollback", "rowcount",
        "rowguidcol", "rule", "save", "schema", "securityaudit", "select", "semantickeyphrasetable", "semanticsimilaritydetailstable",
        "semanticsimilaritytable", "session_user", "set", "setuser", "shutdown", "some", "statistics", "system_user", "table", "tablesample",
        "textsize", "then", "to", "top", "tran", "transaction", "trigger", "truncate", "try_convert", "tsequal", "union", "unique", "unpivot",
        "update", "updatetext", "use", "user", "values", "varying", "view", "waitfor", "when", "where", "while", "with", "within", "writetext",
    ]
}

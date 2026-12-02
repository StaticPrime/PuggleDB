import Foundation

/// MySQL text the query writers share: names in backticks, string literals that read the same whatever the session’s
/// `sql_mode`, the literals MySQL reads as numbers, bytes and bits, and the base name of a column’s type.
enum MySQLQueryText {
    // MARK: Names

    /// A name in backticks, with backticks doubled: `` `Order Lines` ``.
    static func backticked(_ name: String) -> String {
        "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
    }

    /// A name as it is when MySQL reads it bare (ASCII letters, digits, `_` and `$`, not starting with a digit, and not a
    /// reserved word), otherwise in backticks.
    static func quotedIfNeeded(_ name: String) -> String {
        isRegularName(name) ? name : backticked(name)
    }

    /// Whether MySQL reads the name bare as itself: ASCII letters, digits, `_` and `$`, starting with a letter or `_`, at
    /// most 64 characters, and not a reserved word.
    static func isRegularName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, name.unicodeScalars.count <= 64,
              first == "_" || (first.isASCII && first.properties.isAlphabetic) else { return false }
        guard name.unicodeScalars.allSatisfy({ $0 == "_" || $0 == "$" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) })
        else { return false }
        return !reservedWords.contains(name.lowercased())
    }

    /// An object’s name with its database, always in backticks: `` `shop`.`orders` `` (`` `orders` `` without a database).
    static func qualified(_ object: RelationalObjectRef) -> String {
        object.database.isEmpty ? backticked(object.name) : backticked(object.database) + "." + backticked(object.name)
    }

    // MARK: String literals

    /// A string literal that reads as `text` whatever the session’s `sql_mode`: `'it''s'`, with a quote doubled. Text
    /// holding a backslash (which `NO_BACKSLASH_ESCAPES` decides the meaning of) or a NUL character is written as its
    /// UTF-8 bytes instead: `_utf8mb4 X'…'`, which both modes read alike.
    static func literal(_ text: String) -> String {
        if text.unicodeScalars.contains(where: { $0 == "\\" || $0 == "\0" }) { return hexStringLiteral(text) }
        return "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// A string literal for text meant to be read (the filter bar’s WHERE): quotes doubled, and backslashes doubled too
    /// unless the session has `NO_BACKSLASH_ESCAPES`. Text holding a NUL character is written as its bytes.
    static func readableLiteral(_ text: String, backslashEscapes: Bool) -> String {
        if text.unicodeScalars.contains("\0") { return hexStringLiteral(text) }
        var body = text.replacingOccurrences(of: "'", with: "''")
        if backslashEscapes { body = body.replacingOccurrences(of: "\\", with: "\\\\") }
        return "'" + body + "'"
    }

    /// Text as a hex literal of its UTF-8 bytes in the utf8mb4 character set: `_utf8mb4 X'616263'` (`''` for nothing).
    static func hexStringLiteral(_ text: String) -> String {
        guard !text.isEmpty else { return "''" }
        return "_utf8mb4 X'" + hex(Data(text.utf8)) + "'"
    }

    /// Bytes as uppercase hex digits.
    static func hex(_ data: Data) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        result.reserveCapacity(data.count * 2)
        for byte in data {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    // MARK: Numbers

    /// Whether MySQL reads the text as a number literal: `42`, `-3.5`, `.5`, `1.`, `1e10`, `-2.5E-3`.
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

    /// Whether the text is a whole number, with a sign or not: `42`, `-7`, `18446744073709551615`.
    static func isInteger(_ text: String) -> Bool {
        var units = Array(text.utf8)[...]
        if let first = units.first, first == UInt8(ascii: "-") || first == UInt8(ascii: "+") { units = units.dropFirst() }
        return !units.isEmpty && units.allSatisfy { (48...57).contains($0) }
    }

    /// `1` or `0` for a boolean’s text (“1”, “0”, “true”, “false”, “t”, “f” in any case); nil for other text.
    static func booleanLiteral(_ text: String) -> String? {
        switch text.lowercased() {
        case "1", "true", "t": "1"
        case "0", "false", "f": "0"
        default: nil
        }
    }

    // MARK: Bytes and bits

    /// The hex digits of binary text written `0x…` (MySQL’s and SQL Server’s way) or `\x…` (PostgreSQL’s), when every
    /// one is a hex digit: "" for no bytes. Nil for any other text.
    static func hexDigits(ofBinary text: String) -> String? {
        let units = Array(text.utf8)
        guard units.count >= 2, units[0] == UInt8(ascii: "0") || units[0] == UInt8(ascii: "\\"),
              units[1] == UInt8(ascii: "x") || units[1] == UInt8(ascii: "X") else { return nil }
        let digits = units.dropFirst(2)
        guard digits.allSatisfy(isHexDigit) else { return nil }
        return String(decoding: digits, as: UTF8.self)
    }

    /// A binary literal for binary text: `0x0A0B` for `0x0A0B` or `\x0a0b`, `X''` for no bytes, an odd number of digits
    /// padded on the left as MySQL pads them; nil for text that isn’t written as bytes.
    static func binaryLiteral(_ text: String) -> String? {
        guard var digits = hexDigits(ofBinary: text) else { return nil }
        guard !digits.isEmpty else { return "X''" }
        if digits.count % 2 == 1 { digits = "0" + digits }
        return "0x" + digits.uppercased()
    }

    /// Whether a byte is an ASCII hex digit.
    static func isHexDigit(_ unit: UInt8) -> Bool {
        (48...57).contains(unit) || (65...70).contains(unit) || (97...102).contains(unit)
    }

    /// The binary digits of a BIT value’s text: `0101`, or `b'0101'` and `0b0101` without their marks; nil for text
    /// that isn’t binary digits.
    static func bitDigits(_ text: String) -> String? {
        var body = Substring(text)
        if (body.hasPrefix("b'") || body.hasPrefix("B'")) && body.hasSuffix("'") && body.count >= 3 {
            body = body.dropFirst(2).dropLast()
        } else if body.hasPrefix("0b") || body.hasPrefix("0B") {
            body = body.dropFirst(2)
        }
        guard !body.isEmpty, body.allSatisfy({ $0 == "0" || $0 == "1" }) else { return nil }
        return String(body)
    }

    // MARK: Types

    /// A type’s base name in lower case, without its length, precision or attributes: `varchar` for "varchar(255)",
    /// `int` for "int unsigned", `decimal` for "DECIMAL(10,2) UNSIGNED ZEROFILL".
    static func baseTypeName(_ type: RelationalColumnType) -> String {
        baseTypeName(type.name)
    }

    /// A type name’s base, in lower case: `datetime` for "datetime(6)", `bigint` for "bigint unsigned".
    static func baseTypeName(_ name: String) -> String {
        var base = name.trimmingCharacters(in: .whitespaces).lowercased()
        if let open = base.firstIndex(of: "(") { base = String(base[..<open]) }
        if let space = base.firstIndex(of: " ") { base = String(base[..<space]) }
        return base
    }

    /// Whether a type is UNSIGNED.
    static func isUnsigned(_ type: RelationalColumnType) -> Bool {
        type.name.lowercased().contains("unsigned")
    }

    /// The precision and scale a DECIMAL type names: (10, 2) for "decimal(10,2)", (10, 0) for "decimal(10)", MySQL’s
    /// default (10, 0) for a bare "decimal"; nil for other types.
    static func decimalPrecision(_ type: RelationalColumnType) -> (precision: Int, scale: Int)? {
        let base = baseTypeName(type)
        guard ["decimal", "numeric", "dec", "fixed"].contains(base) else { return nil }
        let name = type.name
        guard let open = name.firstIndex(of: "("), let close = name[open...].firstIndex(of: ")") else { return (10, 0) }
        let parts = name[name.index(after: open)..<close].split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard let first = parts.first, let precision = first else { return (10, 0) }
        let scale = parts.count > 1 ? (parts[1] ?? 0) : 0
        return (min(max(precision, 1), 65), min(max(scale, 0), 30))
    }

    /// The number of bits a BIT type holds: 8 for "bit(8)", 1 for "bit".
    static func bitWidth(_ type: RelationalColumnType) -> Int {
        let name = type.name
        guard let open = name.firstIndex(of: "("), let close = name[open...].firstIndex(of: ")"),
              let width = Int(name[name.index(after: open)..<close].trimmingCharacters(in: .whitespaces)) else { return 1 }
        return min(max(width, 1), 64)
    }

    /// The SQL kind of value a column’s values are, for writing them: how each is converted and compared.
    enum ValueKind: Hashable {
        case signedInteger
        case unsignedInteger
        case decimal(precision: Int, scale: Int)
        case float
        case double
        case boolean
        case bit(width: Int)
        case binary
        case json
        case spatial
        case vector
        case date
        case time
        case dateTime
        case text
        case other
    }

    /// What kind of value a column type’s values are, from its category and, where that says less, its name.
    static func valueKind(_ type: RelationalColumnType) -> ValueKind {
        let base = baseTypeName(type)
        switch base {
        case "bit": return .bit(width: bitWidth(type))
        case "json": return .json
        case "float": return .float
        case "double", "real": return .double
        case "year": return .signedInteger
        case "binary", "varbinary", "tinyblob", "blob", "mediumblob", "longblob": return .binary
        case "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon", "geometrycollection", "geomcollection":
            return .spatial
        case "vector": return .vector
        case "date": return .date
        case "time": return .time
        case "datetime", "timestamp": return .dateTime
        case "enum", "set", "char", "varchar", "tinytext", "text", "mediumtext", "longtext": return .text
        default: break
        }
        if let decimal = decimalPrecision(type) { return .decimal(precision: decimal.precision, scale: decimal.scale) }
        switch type.category {
        case .boolean: return .boolean
        case .integer: return isUnsigned(type) ? .unsignedInteger : .signedInteger
        case .decimal, .money: return .decimal(precision: 65, scale: 30)
        case .floatingPoint: return .double
        case .bitString: return .bit(width: bitWidth(type))
        case .binary: return .binary
        case .json: return .json
        case .spatial, .geometric: return .spatial
        case .vector: return .vector
        case .date: return .date
        case .time, .interval: return .time
        case .timestamp, .timestampWithTimeZone: return .dateTime
        case .text, .enumeration, .uuid: return .text
        default: return .other
        }
    }

    // MARK: Spatial values

    /// The SRID and the WKT of spatial text written `SRID=4326;POINT(1 2)`; plain WKT is SRID 0, as MySQL reads it.
    static func spatialText(_ text: String) -> (srid: Int, wkt: String) {
        guard text.uppercased().hasPrefix("SRID="), let semicolon = text.firstIndex(of: ";"),
              let srid = Int(text[text.index(text.startIndex, offsetBy: 5)..<semicolon].trimmingCharacters(in: .whitespaces)) else {
            return (0, text.trimmingCharacters(in: .whitespaces))
        }
        return (srid, String(text[text.index(after: semicolon)...]).trimmingCharacters(in: .whitespaces))
    }

    // MARK: Reserved words

    /// MySQL 8.0’s and 8.4’s reserved words, in lower case: a name that’s one of them needs backticks.
    static let reservedWords: Set<String> = [
        "accessible", "add", "all", "alter", "analyze", "and", "as", "asc", "asensitive", "before", "between", "bigint", "binary", "blob", "both",
        "by", "call", "cascade", "case", "change", "char", "character", "check", "collate", "column", "condition", "constraint", "continue",
        "convert", "create", "cross", "cube", "cume_dist", "current_date", "current_time", "current_timestamp", "current_user", "cursor",
        "database", "databases", "day_hour", "day_microsecond", "day_minute", "day_second", "dec", "decimal", "declare", "default", "delayed",
        "delete", "dense_rank", "desc", "describe", "deterministic", "distinct", "distinctrow", "div", "double", "drop", "dual", "each", "else",
        "elseif", "empty", "enclosed", "escaped", "except", "exists", "exit", "explain", "false", "fetch", "first_value", "float", "float4",
        "float8", "for", "force", "foreign", "from", "fulltext", "function", "generated", "get", "grant", "group", "grouping", "groups",
        "having", "high_priority", "hour_microsecond", "hour_minute", "hour_second", "if", "ignore", "in", "index", "infile", "inner", "inout",
        "insensitive", "insert", "int", "int1", "int2", "int3", "int4", "int8", "integer", "intersect", "interval", "into", "io_after_gtids",
        "io_before_gtids", "is", "iterate", "join", "json_table", "key", "keys", "kill", "lag", "last_value", "lateral", "lead", "leading",
        "leave", "left", "like", "limit", "linear", "lines", "load", "localtime", "localtimestamp", "lock", "long", "longblob", "longtext",
        "loop", "low_priority", "manual", "master_bind", "master_ssl_verify_server_cert", "match", "maxvalue", "mediumblob", "mediumint",
        "mediumtext", "middleint", "minute_microsecond", "minute_second", "mod", "modifies", "natural", "not", "no_write_to_binlog",
        "nth_value", "ntile", "null", "numeric", "of", "on", "optimize", "optimizer_costs", "option", "optionally", "or", "order", "out",
        "outer", "outfile", "over", "parallel", "partition", "percent_rank", "precision", "primary", "procedure", "purge", "qualify", "range",
        "rank", "read", "reads", "read_write", "real", "recursive", "references", "regexp", "release", "rename", "repeat", "replace",
        "require", "resignal", "restrict", "return", "revoke", "right", "rlike", "row", "rows", "row_number", "schema", "schemas",
        "second_microsecond", "select", "sensitive", "separator", "set", "show", "signal", "smallint", "spatial", "specific", "sql",
        "sqlexception", "sqlstate", "sqlwarning", "sql_big_result", "sql_calc_found_rows", "sql_small_result", "ssl", "starting", "stored",
        "straight_join", "system", "table", "terminated", "then", "tinyblob", "tinyint", "tinytext", "to", "trailing", "trigger", "true",
        "undo", "union", "unique", "unlock", "unsigned", "update", "usage", "use", "using", "utc_date", "utc_time", "utc_timestamp",
        "values", "varbinary", "varchar", "varcharacter", "varying", "virtual", "when", "where", "while", "window", "with", "write", "xor",
        "year_month", "zerofill",
    ]
}

import Foundation

/// MySQL text the query writers share: names in backticks, string literals that read the same whatever the session’s
/// `sql_mode`, the literals MySQL reads as numbers, bytes and bits, and the base name of a column’s type.
enum MySQLQueryText {
    // MARK: Names

    /// A name in backticks, with backticks doubled: `` `Order Lines` ``.
    static func backticked(_ name: String) -> String {
        MySQLQuoting.name(name)
    }

    /// A name as it is when MySQL reads it bare (ASCII letters, digits, `_` and `$`, not starting with a digit, and not a
    /// reserved word), otherwise in backticks.
    static func quotedIfNeeded(_ name: String) -> String {
        isRegularName(name) ? name : backticked(name)
    }

    /// Whether MySQL reads the name bare as itself, as the console’s quoting decides it (`MySQLSyntaxText`): ASCII
    /// letters, digits, `_` and `$`, starting with a letter or `_`, not a reserved word of 8.0 or 8.4, and not a
    /// character set’s introducer like `_utf8mb4`; and at most 64 characters.
    static func isRegularName(_ name: String) -> Bool {
        name.unicodeScalars.count <= 64 && MySQLSyntaxText.isPlainIdentifier(name)
    }

    /// An object’s name with its database, always in backticks: `` `shop`.`orders` `` (`` `orders` `` without a database).
    static func qualified(_ object: RelationalObjectRef) -> String {
        MySQLQuoting.name(object.name, in: object.database)
    }

    // MARK: String literals

    /// A string literal that reads as `text` whatever the session’s `sql_mode`: `'it''s'`, with a quote doubled. Text
    /// holding a backslash (which `NO_BACKSLASH_ESCAPES` decides the meaning of) or a NUL character is written as its
    /// UTF-8 bytes instead: `_utf8mb4 X'…'`, which both modes read alike.
    static func literal(_ text: String) -> String {
        if text.unicodeScalars.contains(where: { $0 == "\\" || $0 == "\0" }) { return hexStringLiteral(text) }
        return MySQLQuoting.string(text, backslashEscapes: false)
    }

    /// A string literal for text meant to be read (the filter bar’s WHERE): quotes doubled, and backslashes doubled too
    /// unless the session has `NO_BACKSLASH_ESCAPES`. Text holding a NUL character is written as its bytes.
    static func readableLiteral(_ text: String, backslashEscapes: Bool) -> String {
        if text.unicodeScalars.contains("\0") { return hexStringLiteral(text) }
        return MySQLQuoting.string(text, backslashEscapes: backslashEscapes)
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

    /// A column’s type among `types` by name, the name compared as MySQL compares column names: capitals and small
    /// letters alike, otherwise scalar by scalar (`MySQLQuoting.isSameName`), the name as written first.
    static func type(of column: String, in types: RelationalColumnTypes) -> RelationalColumnType? {
        types[column] ?? types.columns.first { MySQLQuoting.isSameName($0.name, column) }?.type
    }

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
        /// FLOAT.
        case float
        /// FLOAT(M,D), whose values are their D decimals.
        case fixedFloat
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
        case "float": return type.name.contains(",") ? .fixedFloat : .float
        case "double", "real": return .double
        case "year": return .signedInteger
        case "tinyint" where type.name.lowercased().hasPrefix("tinyint(1)"):
            // MySQL’s BOOL: true and false read as 1 and 0, other numbers as they are.
            return .boolean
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

    // MARK: Literal forms

    /// How a literal is written, which says what MySQL reads it as beside a column: a string (`'…'`, `"…"`, `N'…'`, or
    /// with a UTF-8 character set’s introducer, `_utf8mb4'…'` or `_utf8mb4 X'…'`), a number, bytes (`0x…`, `X'…'`), bits
    /// (`b'…'`, `0b…`), or the form the writer gives a FLOAT’s, a JSON column’s, a vector’s or a geometry’s value
    /// (`CAST(1.1 AS FLOAT)`, `CAST('…' AS JSON)`, `STRING_TO_VECTOR('…')`, `ST_GeomFromText('…', 4326)`).
    enum LiteralForm: Hashable {
        case string, number, bytes, bits, float, json, vector, geometry
    }

    /// The form the writer writes `text` in as a value compared with a column of `kind` (a string where the type isn’t
    /// known), as `MySQLConditionWriter` writes values.
    static func writtenForm(of text: String, kind: ValueKind?) -> LiteralForm {
        switch kind {
        case .signedInteger?, .unsignedInteger?, .decimal?, .fixedFloat?, .double?:
            return isNumber(text) ? .number : .string
        case .float?:
            guard isNumber(text) else { return .string }
            return MySQLNumberText.floatOperand(text) == text ? .number : .float
        case .boolean?:
            return booleanLiteral(text) != nil || isNumber(text) ? .number : .string
        case .binary?:
            return binaryLiteral(text) != nil ? .bytes : .string
        case .bit?:
            if bitDigits(text) != nil { return .bits }
            return isInteger(text) ? .number : .string
        case .json?:
            return .json
        case .vector?:
            return .vector
        case .spatial?:
            return binaryLiteral(text) != nil ? .bytes : .geometry
        case .date?, .time?, .dateTime?, .text?, .other?, nil:
            return .string
        }
    }

    /// Whether a literal typed in `form`, whose value reads as `text`, is the builder’s value on a column of `kind`: the
    /// writer writes that value back in the same form, so it says the same. Typed in another form it says something
    /// else, so it stays the SQL it was typed as: `data = '0x0A'` compares four characters where the writer’s `0x0A` is
    /// one byte, `flags = '0101'` is the number 101 where `b'0101'` is 5, `name = 5` compares numbers. Two forms count as
    /// the writer’s: on a FLOAT column a number the writer casts as FLOAT (no FLOAT equals 1.1, so the builder compares
    /// the FLOAT that shows it), and on a BIT column a number of 0s and 1s that’s the same number read as bits (0, 1).
    /// Where the type isn’t known, any literal is the value, as the writer then writes each as a string.
    static func readsAsValue(_ form: LiteralForm, _ text: String, kind: ValueKind?) -> Bool {
        guard let kind else { return true }
        let written = writtenForm(of: text, kind: kind)
        if form == written { return true }
        switch (form, written) {
        case (.number, .float):
            return true
        case (.number, .bits):
            guard let number = Int(text), let bits = Int(text, radix: 2) else { return false }
            return number == bits
        default:
            return false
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

    /// MySQL 8.0’s and 8.4’s reserved words, in lower case, as the console’s syntax knows them: a name that’s one of them
    /// needs backticks.
    static var reservedWords: Set<String> { MySQLVocabulary.reservedKeywords }
}

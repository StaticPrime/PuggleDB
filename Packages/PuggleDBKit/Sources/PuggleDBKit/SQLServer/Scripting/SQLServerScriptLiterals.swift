import Foundation

/// Literals for values in scripts: rows scripted as INSERTs, parameter values for EXECUTE, defaults of CLR parameters,
/// and template parameters for the person to fill in. Values arrive as canonical text; numbers that read as numbers
/// are written bare, binary as `0x…`, `datetime` in the ISO form no language setting misreads, and everything else as
/// an `N'…'` string the column converts.
enum SQLServerScriptLiterals {
    private static let integerTypes: Set<String> = ["tinyint", "smallint", "int", "bigint"]
    private static let exactTypes: Set<String> = ["decimal", "numeric", "money", "smallmoney"]
    private static let floatTypes: Set<String> = ["float", "real"]
    private static let binaryTypes: Set<String> = ["binary", "varbinary", "image", "timestamp", "rowversion"]

    /// A value for a column or parameter of `baseType` (the system type’s name, "nvarchar", "datetime2"…): `NULL`, a
    /// bare number, `0x…`, or a string literal.
    static func value(_ text: String?, baseType: String) -> String {
        guard let text else { return "NULL" }
        let type = baseType.lowercased()
        if integerTypes.contains(type), isInteger(text) { return text }
        if exactTypes.contains(type), isDecimal(text) { return text }
        if floatTypes.contains(type), isFloat(text) { return text }
        if type == "bit" {
            switch text.lowercased() {
            case "1", "true": return "1"
            case "0", "false": return "0"
            default: return SQLServerScriptText.literal(text)
            }
        }
        if binaryTypes.contains(type) {
            return binary(text) ?? SQLServerScriptText.literal(text)
        }
        if type == "datetime" || type == "smalldatetime" {
            return SQLServerScriptText.literal(isoDateTime(text))
        }
        return SQLServerScriptText.literal(text)
    }

    /// A `sql_variant` value: its literal by its base type, cast to that type (with its size) so the variant keeps it,
    /// then to `sql_variant`. A multi-row VALUES list gives each column one type, the highest of its rows’ as UNION ALL
    /// does, so without the second cast a decimal in one row would turn another row’s text into a number.
    static func variant(_ text: String?, baseType: String?, precision: Int?, scale: Int?, maxLength: Int?) -> String {
        guard let text else { return "NULL" }
        guard let baseType = baseType?.lowercased(), !baseType.isEmpty else { return "CAST(\(value(text, baseType: "nvarchar")) AS sql_variant)" }
        let literal = value(text, baseType: baseType)
        let type = SQLServerScriptText.systemTypeName(baseType, maxLength: maxLength ?? 0, precision: precision ?? 0, scale: scale ?? 0)
        return "CAST(CAST(\(literal) AS \(type)) AS sql_variant)"
    }

    /// A default value a CLR parameter declares (`sys.parameters.default_value`): bare for numbers, NULL, else a string.
    static func parameterDefault(_ text: String?, baseType: String) -> String {
        value(text, baseType: baseType)
    }

    /// Binary text as `0x…`, upper case; nil for text that isn’t hexadecimal.
    static func binary(_ text: String) -> String? {
        var digits = Substring(text)
        if digits.hasPrefix("0x") || digits.hasPrefix("0X") { digits = digits.dropFirst(2) }
        guard digits.utf8.allSatisfy(SQLServerQueryText.isHexDigit) else { return nil }
        return "0x" + digits.uppercased()
    }

    /// "2024-05-01 13:45:30.123" as "2024-05-01T13:45:30.123": with the T, SQL Server reads `datetime` and
    /// `smalldatetime` the same whatever the session’s language and DATEFORMAT.
    static func isoDateTime(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count > 11, scalars[4] == "-", scalars[7] == "-", scalars[10] == " " else { return text }
        var result = String.UnicodeScalarView(scalars)
        let index = result.index(result.startIndex, offsetBy: 10)
        result.replaceSubrange(index...index, with: ["T"])
        return String(result)
    }

    // MARK: Templates

    /// A template parameter, `<name, type, default>`, which Specify Values fills in. Commas end its fields, so a type
    /// that has one (`decimal(10, 2)`) is written by its name alone, and a comma, a `>` or a line break of a name is a
    /// space (a line break could start a `GO` line).
    static func templateParameter(_ name: String, type: String, defaultValue: String = "") -> String {
        func field(_ text: String) -> String {
            ScalarText.rewriting(text) { $0 == "," || $0 == ">" || Character($0).isNewline ? " " : nil }
        }
        let cleanType = type.contains(",") ? String(type.prefix { $0 != "(" }) : type
        return "<\(field(name)), \(field(cleanType)),\(defaultValue.isEmpty ? "" : " " + defaultValue)>"
    }

    // MARK: Reading numbers

    static func isInteger(_ text: String) -> Bool {
        var digits = Substring(text)
        if digits.first == "-" || digits.first == "+" { digits = digits.dropFirst() }
        return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    static func isDecimal(_ text: String) -> Bool {
        var digits = Substring(text)
        if digits.first == "-" || digits.first == "+" { digits = digits.dropFirst() }
        let parts = digits.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, !(parts.first?.isEmpty ?? true) || parts.count == 2 else { return false }
        return parts.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isNumber } } && parts.contains { !$0.isEmpty }
    }

    static func isFloat(_ text: String) -> Bool {
        let parts = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "e" || $0 == "E" }).map(String.init)
        guard parts.count == 1 || parts.count == 2, isDecimal(parts[0]) else { return false }
        return parts.count == 1 || isInteger(parts[1])
    }
}

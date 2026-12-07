import Foundation

/// String and typed literals for Amazon Redshift. **Every literal PuggleDB writes for Redshift comes from here**: row
/// changes shown with their values, INSERT batches, DDL defaults, filters and scripts.
///
/// Redshift reads a backslash inside an ordinary `'…'` string as an escape (`SELECT '\\'` returns one backslash, and
/// `QUOTE_LITERAL` doubles backslashes), so a literal doubles each backslash as well as each single quote. A literal
/// that doubled only its quotes would let a value with a backslash before a quote end the string early, and whatever
/// followed would run as SQL. Characters are read one Unicode scalar at a time, so a quote or a backslash that a
/// combining mark joins is doubled too.
public enum RedshiftLiterals {
    /// A string literal, each single quote and each backslash doubled: `'it''s'`, `'C:\\temp'`.
    public static func string(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append("'")
        for scalar in text.unicodeScalars {
            if scalar == "'" || scalar == "\\" { scalars.append(scalar) }
            scalars.append(scalar)
        }
        scalars.append("'")
        return String(scalars)
    }

    /// A value written for SQL with its column's type, as row changes, INSERTs and filters write it: NULL; a number
    /// bare in a column of numbers; TRUE or FALSE in a BOOLEAN one; a SUPER value parsed from its JSON text
    /// (`JSON_PARSE('…')`, since a plain string would be kept as a SUPER string); VARBYTE from its hex text
    /// (`FROM_HEX('…')`); GEOMETRY and GEOGRAPHY from hex EWKB or from text (`ST_GeomFromEWKB`, `ST_GeomFromEWKT`,
    /// `ST_GeogFromWKB`, `ST_GeogFromText`); HLLSKETCH cast from its text; anything else a string literal, which Redshift
    /// turns into the column's type where it's used.
    public static func typed(_ text: String?, type: RelationalColumnType) -> String {
        typed(text, typeName: type.name, category: type.category)
    }

    /// The same, from the type's name as SQL writes it ("integer", "character varying(40)", "super") and, when it's
    /// known, its category.
    public static func typed(_ text: String?, typeName: String, category: RelationalValueCategory = .other) -> String {
        guard let text else { return "NULL" }
        let literal = string(text)
        switch baseTypeName(typeName) {
        case "smallint", "int2", "integer", "int", "int4", "bigint", "int8", "numeric", "decimal":
            return isPlainNumber(text) ? text : literal
        case "real", "float4", "double precision", "float8", "float":
            if isPlainNumber(text) { return text }
            return isSpecialFloat(text) ? literal + "::double precision" : literal
        case "boolean", "bool":
            return booleanKeyword(text) ?? literal
        case "super":
            return "JSON_PARSE(" + literal + ")"
        case "varbyte", "varbinary", "binary varying":
            return "FROM_HEX(" + literal + ")"
        case "geometry":
            return (isHex(text) ? "ST_GeomFromEWKB(" : "ST_GeomFromEWKT(") + literal + ")"
        case "geography":
            return (isHex(text) ? "ST_GeogFromWKB(" : "ST_GeogFromText(") + literal + ")"
        case "hllsketch":
            return literal + "::hllsketch"
        default:
            switch category {
            case .integer, .decimal, .floatingPoint:
                return isPlainNumber(text) ? text : literal
            case .boolean:
                return booleanKeyword(text) ?? literal
            default:
                return literal
            }
        }
    }

    /// A LIKE pattern's literal that matches `text` as it is, with `%` before it, after it or both: `%`, `_` and the
    /// backslash (LIKE's escape character) are escaped first, then the pattern is written as a string literal. Contains
    /// "50%" is `'%50\\%%'`.
    public static func likePattern(_ text: String, anyBefore: Bool, anyAfter: Bool) -> String {
        var pattern = String.UnicodeScalarView()
        if anyBefore { pattern.append("%") }
        for scalar in text.unicodeScalars {
            if scalar == "%" || scalar == "_" || scalar == "\\" { pattern.append("\\") }
            pattern.append(scalar)
        }
        if anyAfter { pattern.append("%") }
        return string(String(pattern))
    }

    /// Whether text is a number Redshift reads bare: `42`, `-1.5`, `1e-7`, `.5`; not `+1`, `1,000`, `NaN` or `Infinity`.
    public static func isPlainNumber(_ text: String) -> Bool {
        var digits = 0
        var sawPoint = false
        var sawExponent = false
        var exponentDigits = 0
        var previous: Unicode.Scalar?
        for (index, scalar) in text.unicodeScalars.enumerated() {
            switch scalar {
            case "0"..."9":
                if sawExponent { exponentDigits += 1 } else { digits += 1 }
            case "-":
                guard index == 0 || ((previous == "e" || previous == "E") && sawExponent) else { return false }
            case "+":
                guard (previous == "e" || previous == "E") && sawExponent else { return false }
            case ".":
                guard !sawPoint, !sawExponent else { return false }
                sawPoint = true
            case "e", "E":
                guard !sawExponent, digits > 0 else { return false }
                sawExponent = true
            default:
                return false
            }
            previous = scalar
        }
        return digits > 0 && (!sawExponent || exponentDigits > 0)
    }

    /// The type's name without its length, precision or time-zone words, in lower case: "character varying(40)" is
    /// "character varying", "numeric(18,2)" is "numeric", "\"super\"" is "super".
    static func baseTypeName(_ name: String) -> String {
        var base = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let open = base.firstIndex(of: "(") { base = String(base[..<open]).trimmingCharacters(in: .whitespaces) }
        if base.hasPrefix("\""), base.hasSuffix("\""), base.count >= 2 { base = String(base.dropFirst().dropLast()) }
        if let dot = base.lastIndex(of: "."), base.hasPrefix("pg_catalog.") { base = String(base[base.index(after: dot)...]) }
        return base
    }

    /// TRUE or FALSE for text Redshift's BOOLEAN reads as one (`t`, `true`, `yes`, `1`, …); nil otherwise.
    static func booleanKeyword(_ text: String) -> String? {
        switch text.trimmingCharacters(in: .whitespaces).lowercased() {
        case "t", "true", "y", "yes", "on", "1": "TRUE"
        case "f", "false", "n", "no", "off", "0": "FALSE"
        default: nil
        }
    }

    /// Floating point's words for what isn't a finite number: NaN and infinity, either sign.
    static func isSpecialFloat(_ text: String) -> Bool {
        ["nan", "infinity", "+infinity", "-infinity", "inf", "+inf", "-inf"].contains(text.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// Whether text is hex digits, an even number of them (how Redshift prints VARBYTE and spatial values).
    static func isHex(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        return !scalars.isEmpty && scalars.count % 2 == 0
            && scalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }
    }
}

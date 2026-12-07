import Foundation

/// Values written for Snowflake by their column's type.
///
/// Most values go as text or a plain literal that Snowflake converts where it's used (`'2024-01-02'` into a DATE,
/// `'5'` compared with a NUMBER). Some types take a conversion around the value: BINARY `TO_BINARY(…, 'HEX')`,
/// VARIANT `PARSE_JSON(…)` (OBJECT, ARRAY, MAP and structured types cast to their type after it), GEOGRAPHY and GEOMETRY
/// `TO_GEOGRAPHY(…)` and `TO_GEOMETRY(…)`, VECTOR `PARSE_JSON(…)::ARRAY::VECTOR(…)`. Snowflake doesn't take those
/// conversions in an INSERT's VALUES, so rows that need them are inserted with a SELECT.
enum SnowflakeLiterals {
    /// A value written for SQL with its type (`SnowflakeDialect.typedLiteral`): NULL; a number bare; FLOAT's `inf`,
    /// `-inf` and `NaN` as `'inf'::FLOAT`; TRUE and FALSE; a date, time or timestamp cast to its type
    /// (`'2024-01-02'::DATE`); the conversions above; and everything else a string literal.
    static func typed(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "NULL" }
        let parsed = SnowflakeColumnTypes.parse(type.name)
        switch SnowflakeValues.category(of: type) {
        case .integer, .decimal:
            return number(text) ?? SnowflakeNames.literal(text)
        case .floatingPoint:
            if let number = number(text) { return number }
            return SnowflakeValues.float(text) != nil ? SnowflakeNames.literal(text) + "::FLOAT" : SnowflakeNames.literal(text)
        case .boolean:
            return SnowflakeValues.boolean(text).map { $0 ? "TRUE" : "FALSE" } ?? SnowflakeNames.literal(text)
        case .date, .time, .timestamp, .timestampWithTimeZone:
            return SnowflakeNames.literal(text) + "::" + parsed.base.rawValue
        default:
            return converted(SnowflakeNames.literal(text), type: type)
        }
    }

    /// A value as a plain literal, the way the builder and the row writers write one: NULL, a number bare in a column of
    /// numbers, TRUE or FALSE in a BOOLEAN one, and a string literal otherwise (it goes into `converted` where the type
    /// needs a conversion).
    static func plain(_ text: String?, type: RelationalColumnType?) -> String {
        guard let text else { return "NULL" }
        switch type.map(SnowflakeValues.category) ?? .other {
        case .integer, .decimal, .floatingPoint:
            return number(text) ?? SnowflakeNames.literal(text)
        case .boolean:
            return SnowflakeValues.boolean(text).map { $0 ? "TRUE" : "FALSE" } ?? SnowflakeNames.literal(text)
        default:
            return SnowflakeNames.literal(text)
        }
    }

    /// Whether a type's values need a conversion around them (BINARY, semi-structured and structured types, GEOGRAPHY,
    /// GEOMETRY, VECTOR).
    static func needsConversion(_ type: RelationalColumnType?) -> Bool {
        guard let type else { return false }
        switch SnowflakeValues.category(of: type) {
        case .binary, .json, .spatial, .vector: return true
        default: return false
        }
    }

    /// An expression (a `?`, a string literal, a VALUES column) converted into a type's value where the type needs it;
    /// the expression as it is otherwise.
    static func converted(_ expression: String, type: RelationalColumnType?) -> String {
        guard let type else { return expression }
        let parsed = SnowflakeColumnTypes.parse(type.name)
        switch parsed.base {
        case .binary: return "TO_BINARY(" + expression + ", 'HEX')"
        case .variant: return "PARSE_JSON(" + expression + ")"
        case .object, .array, .map: return "PARSE_JSON(" + expression + ")::" + SnowflakeColumnTypes.normalized(type.name)
        case .geography: return "TO_GEOGRAPHY(" + expression + ")"
        case .geometry: return "TO_GEOMETRY(" + expression + ")"
        case .vector: return "PARSE_JSON(" + expression + ")::ARRAY::" + SnowflakeColumnTypes.normalized(type.name)
        default:
            return SnowflakeValues.category(of: type) == .json ? "PARSE_JSON(" + expression + ")" : expression
        }
    }

    /// A number as Snowflake reads one bare, when the text is one: `42`, `-1.5`, `1e-7`; nil for other text (`inf`, `+1`,
    /// `.5`, `1,000`).
    static func number(_ text: String) -> String? {
        guard let first = text.unicodeScalars.first, first == "-" || ("0"..."9").contains(first),
              text.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ".eE+-".unicodeScalars.contains($0) }),
              let value = RelationalDecimalText(text), value.kind == .finite, !text.hasPrefix("-.") else { return nil }
        return text
    }
}

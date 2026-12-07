import Foundation

/// The builder's rows, sort columns and columns to show written in Snowflake's SQL.
///
/// - Groups are joined with AND or OR, a group inside another in parentheses, and none as `NOT (… OR …)`.
/// - Names are quoted where Snowflake needs it (`ID`, `"name"`). Values are plain literals by the column's type
///   (`QTY = 5`, `NAME = 'Ann'`, `FLAG = TRUE`, `DAY >= '2024-01-01'`), with the conversion a BINARY, semi-structured,
///   spatial or vector column needs (`TO_BINARY('00FF', 'HEX')`, `PARSE_JSON('{"a":1}')` for an object or array);
///   values marked as expressions go as they are, in parentheses when they hold an AND or OR.
/// - LIKE and ILIKE take the pattern as written; contains, starts with and ends with are `CONTAINS`, `STARTSWITH` and
///   `ENDSWITH`, which match the text exactly. Matches is `RLIKE`, and matches ignoring case `REGEXP_LIKE(…, 'i')`: both
///   match the whole text, as Snowflake's regular expressions do.
/// - IS TRUE and IS FALSE are `= TRUE` and `= FALSE`; contains value is `ARRAY_CONTAINS(value, column)` with the value
///   as JSON (or as text when it isn't JSON); has key is `GET(column, 'key') IS NOT NULL`.
/// - Custom SQL is written as it is, in parentheses when it holds an AND or OR of its own.
struct SnowflakeConditionWriter {
    private let types: RelationalColumnTypes

    init(types: RelationalColumnTypes) {
        self.types = types
    }

    // MARK: Clauses

    /// The WHERE condition the root group's enabled, complete rows make, without the word; "" for none.
    func whereClause(_ root: RelationalConditionGroup) -> String {
        let parts = root.items.compactMap(write)
        guard !parts.isEmpty else { return "" }
        return join(parts, match: root.match, items: root.items)
    }

    /// The ORDER BY list the sort columns make, each once, without the words; "" for none.
    static func orderBy(_ sort: [RelationalSortColumn]) -> String {
        var seen: Set<String> = []
        return sort.compactMap { item -> String? in
            let column = item.column.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !column.isEmpty else { return nil }
            let written = item.isExpression ? column : SnowflakeNames.quoted(item.column)
            guard seen.insert(item.isExpression ? "\u{0}" + written : item.column).inserted else { return nil }
            var text = written + (item.ascending ? "" : " DESC")
            if let nullsFirst = item.nullsFirst { text += nullsFirst ? " NULLS FIRST" : " NULLS LAST" }
            return text
        }.joined(separator: ", ")
    }

    /// The columns to show, each once, quoted as needed.
    static func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        var seen: Set<String> = []
        return columns.map(\.column).filter { !$0.isEmpty && seen.insert($0).inserted }.map(SnowflakeNames.quoted)
    }

    // MARK: Items

    /// An item's SQL; nil when it writes nothing (switched off, incomplete, or a group with nothing to write).
    func write(_ item: RelationalConditionItem) -> String? {
        switch item {
        case .condition(let condition):
            guard condition.isEnabled, condition.isComplete else { return nil }
            return write(condition)
        case .group(let group):
            guard group.isEnabled else { return nil }
            let parts = group.items.compactMap(write)
            guard !parts.isEmpty else { return nil }
            switch group.match {
            case .all, .any: return "(" + join(parts, match: group.match, items: group.items) + ")"
            case .none: return join(parts, match: .none, items: group.items)
            }
        }
    }

    /// Items' SQL joined as their group's match joins them. NOT's parentheses hold a lone AND group without its own.
    private func join(_ parts: [String], match: RelationalConditionGroup.Match, items: [RelationalConditionItem]) -> String {
        switch match {
        case .all: return parts.joined(separator: " AND ")
        case .any: return parts.joined(separator: " OR ")
        case .none:
            let written = items.filter { write($0) != nil }
            if parts.count == 1, written.count == 1, case .group(let only) = written[0], only.match == .all, parts[0].hasPrefix("(") {
                return "NOT " + parts[0]
            }
            return "NOT (" + parts.joined(separator: " OR ") + ")"
        }
    }

    private func write(_ condition: RelationalCondition) -> String {
        let values = condition.values
        if condition.op == .custom { return Self.expression(values[0]) }
        let column = SnowflakeNames.quoted(condition.column)
        let type = types[condition.column]
        func value(_ text: String) -> String {
            condition.valuesAreExpressions ? Self.expression(text) : Self.value(text, type: type)
        }
        func text(_ text: String) -> String {
            condition.valuesAreExpressions ? Self.expression(text) : SnowflakeNames.literal(text)
        }
        switch condition.op {
        case .equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual:
            return column + " " + condition.op.rawValue + " " + value(values[0])
        case .like, .notLike, .iLike, .notILike:
            return column + " " + condition.op.rawValue + " " + text(values[0])
        case .contains:
            return "CONTAINS(" + column + ", " + text(values[0]) + ")"
        case .startsWith:
            return "STARTSWITH(" + column + ", " + text(values[0]) + ")"
        case .endsWith:
            return "ENDSWITH(" + column + ", " + text(values[0]) + ")"
        case .matchesRegex:
            return column + " RLIKE " + text(values[0])
        case .matchesRegexIgnoringCase:
            return "REGEXP_LIKE(" + column + ", " + text(values[0]) + ", 'i')"
        case .isIn, .notIn:
            return column + " " + condition.op.rawValue + " (" + values.map(value).joined(separator: ", ") + ")"
        case .between, .notBetween:
            return column + " " + condition.op.rawValue + " " + value(values[0]) + " AND " + value(values[1])
        case .isNull, .isNotNull:
            return column + " " + condition.op.rawValue
        case .isTrue:
            return column + " = TRUE"
        case .isFalse:
            return column + " = FALSE"
        case .containsValue:
            let element = condition.valuesAreExpressions ? Self.expression(values[0]) : Self.jsonValue(values[0])
            return "ARRAY_CONTAINS(" + element + ", " + column + ")"
        case .hasKey:
            return "GET(" + column + ", " + text(values[0]) + ") IS NOT NULL"
        case .custom:
            return Self.expression(values[0])
        }
    }

    /// A value compared with a column of `type`: a plain literal, converted where the type needs it; for a
    /// semi-structured column, an object or array as `PARSE_JSON('…')` and anything else plain (`v:name = 'Ann'`); for a
    /// column whose type isn't known, a number bare and anything else a string.
    static func value(_ text: String, type: RelationalColumnType?) -> String {
        guard let type else { return SnowflakeLiterals.number(text) ?? SnowflakeNames.literal(text) }
        switch SnowflakeValues.category(of: type) {
        case .json:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return "PARSE_JSON(" + SnowflakeNames.literal(text) + ")" }
            return SnowflakeLiterals.number(text) ?? SnowflakeNames.literal(text)
        case .binary, .spatial, .vector:
            return SnowflakeLiterals.converted(SnowflakeNames.literal(text), type: type)
        default:
            return SnowflakeLiterals.plain(text, type: type)
        }
    }

    /// A value for ARRAY_CONTAINS: JSON as `PARSE_JSON('…')`, other text as `TO_VARIANT('…')`.
    static func jsonValue(_ text: String) -> String {
        let isJSON = (try? RelationalJSONParser.parse(text)) != nil
        return (isJSON ? "PARSE_JSON(" : "TO_VARIANT(") + SnowflakeNames.literal(text) + ")"
    }

    /// SQL as written, in parentheses when it holds an AND or OR of its own, so it stays one piece among others.
    static func expression(_ text: String) -> String {
        let sql = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SnowflakeConditionReader(sql).hasTopLevelBoolean ? "(" + sql + ")" : sql
    }
}

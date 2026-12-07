import Foundation

/// The builder's rows, sort columns and columns to show written in Redshift's SQL.
///
/// - Groups are joined with AND or OR, a group inside another in parentheses, and none as `NOT (… OR …)`.
/// - Names are quoted where Redshift needs it. Values are literals by the column's type, all from `RedshiftLiterals`
///   (`qty = 5`, `name = 'Ann'`, `flag = TRUE`, `day >= '2024-01-01'`, `bytes = FROM_HEX('00ff')`); a SUPER column
///   compares an object or array as `JSON_PARSE('…')`, a number bare and anything else as a string. Values marked as
///   expressions go as they are, in parentheses when they hold an AND or OR.
/// - LIKE and ILIKE take the pattern as written. Contains, starts with and ends with are LIKE with the text's `%`, `_`
///   and backslashes escaped (LIKE's escape character is the backslash), or with an expression joined to `'%'` by `||`.
///   These and `~` read a number, date or time column as text (`qty::VARCHAR LIKE '5%'`).
/// - Matches is `~` (POSIX); matches ignoring case is `REGEXP_COUNT(column, 'pattern', 1, 'i') > 0`, since Redshift has
///   no `~*`.
/// - IS TRUE and IS FALSE as written; Redshift takes them in a WHERE clause. Contains value and has key aren't offered:
///   Redshift has no containment or key operators, and a row with one writes nothing.
/// - Custom SQL is written as it is, in parentheses when it holds an AND or OR of its own.
struct RedshiftConditionWriter {
    let dialect: RedshiftDialect
    let types: RelationalColumnTypes

    /// The operators the builder offers, in menu order.
    static let operators: [RelationalConditionOperator] = [
        .equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual, .like, .notLike, .iLike, .notILike, .contains, .startsWith, .endsWith,
        .matchesRegex, .matchesRegexIgnoringCase, .isIn, .notIn, .between, .notBetween, .isNull, .isNotNull, .isTrue, .isFalse, .custom,
    ]

    /// Categories whose columns LIKE and `~` read as text, cast to VARCHAR.
    static let castForText: Set<RelationalValueCategory> = [.integer, .decimal, .floatingPoint, .money, .date, .time, .timestamp,
                                                            .timestampWithTimeZone, .interval]

    // MARK: Clauses

    /// The WHERE condition the root group's enabled, complete rows make, without the word; "" for none.
    func whereClause(_ root: RelationalConditionGroup) -> String {
        let parts = root.items.compactMap(write)
        guard !parts.isEmpty else { return "" }
        return join(parts, match: root.match, items: root.items)
    }

    /// The ORDER BY list the sort columns make, each once, without the words; "" for none.
    func orderBy(_ sort: [RelationalSortColumn]) -> String {
        var seen: Set<String> = []
        return sort.compactMap { item -> String? in
            let column = item.column.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !column.isEmpty else { return nil }
            let written = item.isExpression ? column : dialect.quoteIdentifier(item.column)
            guard seen.insert(item.isExpression ? "\u{0}" + written : item.column).inserted else { return nil }
            var text = written + (item.ascending ? "" : " DESC")
            if let nullsFirst = item.nullsFirst { text += nullsFirst ? " NULLS FIRST" : " NULLS LAST" }
            return text
        }.joined(separator: ", ")
    }

    /// The columns to show, each once, quoted as needed.
    func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        var seen: Set<String> = []
        return columns.map(\.column).filter { !$0.isEmpty && seen.insert($0).inserted }.map(dialect.quoteIdentifier)
    }

    // MARK: Items

    /// An item's SQL; nil when it writes nothing (switched off, incomplete, an operator Redshift has no form for, or a
    /// group with nothing to write).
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

    private func write(_ condition: RelationalCondition) -> String? {
        let values = condition.values
        if condition.op == .custom { return expression(values[0]) }
        let column = dialect.quoteIdentifier(condition.column)
        let type = types[condition.column]
        func value(_ text: String) -> String {
            condition.valuesAreExpressions ? expression(text) : Self.value(text, type: type)
        }
        func text(_ text: String) -> String {
            condition.valuesAreExpressions ? expression(text) : RedshiftLiterals.string(text)
        }
        let textColumn = type.map { Self.castForText.contains($0.category) } == true ? column + "::VARCHAR" : column
        switch condition.op {
        case .equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual:
            return column + " " + condition.op.rawValue + " " + value(values[0])
        case .like, .notLike, .iLike, .notILike:
            return textColumn + " " + condition.op.rawValue + " " + text(values[0])
        case .contains, .startsWith, .endsWith:
            let anyBefore = condition.op != .startsWith
            let anyAfter = condition.op != .endsWith
            guard condition.valuesAreExpressions else {
                return textColumn + " LIKE " + RedshiftLiterals.likePattern(values[0], anyBefore: anyBefore, anyAfter: anyAfter)
            }
            let operand = "(" + values[0].trimmingCharacters(in: .whitespacesAndNewlines) + ")"
            return textColumn + " LIKE " + (anyBefore ? "'%' || " : "") + operand + (anyAfter ? " || '%'" : "")
        case .matchesRegex:
            return textColumn + " ~ " + text(values[0])
        case .matchesRegexIgnoringCase:
            return "REGEXP_COUNT(" + textColumn + ", " + text(values[0]) + ", 1, 'i') > 0"
        case .isIn, .notIn:
            return column + " " + condition.op.rawValue + " (" + values.map(value).joined(separator: ", ") + ")"
        case .between, .notBetween:
            return column + " " + condition.op.rawValue + " " + value(values[0]) + " AND " + value(values[1])
        case .isNull, .isNotNull, .isTrue, .isFalse:
            return column + " " + condition.op.rawValue
        case .containsValue, .hasKey:
            return nil
        case .custom:
            return expression(values[0])
        }
    }

    /// A value compared with a column of `type`: `RedshiftLiterals.typed`'s literal; for a SUPER column, an object or
    /// array as `JSON_PARSE('…')`, a number bare and anything else a string; for a column whose type isn't known, a number
    /// bare and anything else a string.
    static func value(_ text: String, type: RelationalColumnType?) -> String {
        guard let type else { return RedshiftLiterals.isPlainNumber(text) ? text : RedshiftLiterals.string(text) }
        guard RedshiftLiterals.baseTypeName(type.name) == "super" else { return RedshiftLiterals.typed(text, type: type) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return "JSON_PARSE(" + RedshiftLiterals.string(text) + ")" }
        return RedshiftLiterals.isPlainNumber(text) ? text : RedshiftLiterals.string(text)
    }

    /// SQL as written, in parentheses when it holds an AND or OR of its own, so it stays one piece among others.
    func expression(_ text: String) -> String {
        let sql = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return RedshiftConditionText(sql, dialect: dialect).hasTopLevelBoolean ? "(" + sql + ")" : sql
    }
}

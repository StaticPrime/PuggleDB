import Foundation

/// The builder's rows, sort columns and columns to show written in SQLite.
///
/// - Groups are joined with AND or OR, a group inside another in parentheses, and none as `NOT (… OR …)`.
/// - Values are literals by the column's type (`SQLiteQueryValue`): `qty = 5`, `name = 'Ann'`, `flag = 1`,
///   `data = X'00FF'`; values marked as expressions are written as they are, in parentheses when they hold an AND or OR.
/// - Contains, starts with and ends with are LIKE with `%` around the value, and `%`, `_` and `\` in it escaped with
///   `ESCAPE '\'` when there are any. SQLite's LIKE ignores the case of ASCII letters.
/// - Has key is `json_type(column, '$."key"') IS NOT NULL`, for JSON text and JSONB alike.
/// - Custom SQL is written as it is, in parentheses when it holds an AND or OR of its own.
///
/// SQLite has no ILIKE (LIKE already ignores case), no regular expressions unless a REGEXP function is added, and no
/// JSON containment operator, so the builder doesn't offer them; rows with them are written as LIKE, REGEXP and a
/// `json_each` search.
struct SQLiteConditionWriter {
    private let types: RelationalColumnTypes
    private let folded: [String: RelationalColumnType]

    init(types: RelationalColumnTypes) {
        self.types = types
        var folded: [String: RelationalColumnType] = [:]
        for column in types.columns.sorted(by: { $0.name < $1.name }) where folded[SQLiteNames.folded(column.name)] == nil {
            folded[SQLiteNames.folded(column.name)] = column.type
        }
        self.folded = folded
    }

    /// A column's type by its name, as SQLite matches names (ASCII letters in any case).
    func type(of column: String) -> RelationalColumnType? {
        types[column] ?? folded[SQLiteNames.folded(column)]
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
            let written = item.isExpression ? column : SQLiteNames.quoted(column)
            guard seen.insert(item.isExpression ? written : SQLiteNames.folded(column)).inserted else { return nil }
            var text = written + (item.ascending ? "" : " DESC")
            if let nullsFirst = item.nullsFirst { text += nullsFirst ? " NULLS FIRST" : " NULLS LAST" }
            return text
        }.joined(separator: ", ")
    }

    /// The columns to show, each once (as SQLite matches names), quoted as needed.
    static func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        var seen: Set<String> = []
        return columns.map(\.column).filter { !$0.isEmpty && seen.insert(SQLiteNames.folded($0)).inserted }.map(SQLiteNames.quoted)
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
        let column = SQLiteNames.quoted(condition.column)
        let type = type(of: condition.column)
        func value(_ text: String) -> String {
            condition.valuesAreExpressions ? Self.expression(text) : SQLiteQueryValue(text, type: type).literal
        }
        func pattern(_ text: String) -> String {
            condition.valuesAreExpressions ? Self.expression(text) : SQLiteNames.literal(text)
        }
        switch condition.op {
        case .equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual:
            return column + " " + condition.op.rawValue + " " + value(values[0])
        case .like, .iLike:
            return column + " LIKE " + pattern(values[0])
        case .notLike, .notILike:
            return column + " NOT LIKE " + pattern(values[0])
        case .contains, .startsWith, .endsWith:
            let before = condition.op != .startsWith
            let after = condition.op != .endsWith
            if condition.valuesAreExpressions {
                let parts = (before ? ["'%'"] : []) + [Self.expression(values[0])] + (after ? ["'%'"] : [])
                return column + " LIKE " + parts.joined(separator: " || ")
            }
            let escaped = Self.likeEscaped(values[0])
            let text = (before ? "%" : "") + escaped + (after ? "%" : "")
            return column + " LIKE " + SQLiteNames.literal(text) + (escaped == values[0] ? "" : " ESCAPE '\\'")
        case .matchesRegex, .matchesRegexIgnoringCase:
            return column + " REGEXP " + pattern(values[0])
        case .isIn, .notIn:
            return column + " " + condition.op.rawValue + " (" + values.map(value).joined(separator: ", ") + ")"
        case .between, .notBetween:
            return column + " " + condition.op.rawValue + " " + value(values[0]) + " AND " + value(values[1])
        case .isNull, .isNotNull, .isTrue, .isFalse:
            return column + " " + condition.op.rawValue
        case .containsValue:
            return "EXISTS (SELECT 1 FROM json_each(" + column + ") WHERE value = " + value(values[0]) + ")"
        case .hasKey:
            let path = condition.valuesAreExpressions ? Self.expression(values[0]) : SQLiteNames.literal("$.\"" + values[0] + "\"")
            return "json_type(" + column + ", " + path + ") IS NOT NULL"
        case .custom:
            return Self.expression(values[0])
        }
    }

    /// SQL as written, in parentheses when it holds an AND or OR of its own, so it stays one piece among others.
    static func expression(_ text: String) -> String {
        let sql = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SQLiteConditionReader(sql).hasTopLevelBoolean ? "(" + sql + ")" : sql
    }

    /// Text LIKE matches exactly with `ESCAPE '\'`: `%`, `_` and `\` escaped.
    static func likeEscaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if character == "%" || character == "_" || character == "\\" { result.append("\\") }
            result.append(character)
        }
        return result
    }
}

import Foundation

/// Writes the builder’s rows as a T-SQL WHERE condition, and its sort columns as an ORDER BY list.
///
/// Names go in brackets only when T-SQL needs them. A value is a Unicode string literal (`N'…'`), which SQL Server
/// converts to the column’s type, except that a number stays bare for a numeric column, `1` or `0` for a `bit`, `0x…`
/// for a binary one, and an ASCII value is a plain `'…'` for a `char` or `varchar` column, which keeps its indexes
/// usable. Text operators read a column that isn’t text as text: `CONVERT(nvarchar(max), [created], 121) LIKE …`
/// (dates and times as ISO text, money with four decimals, binary as `0x…`). Contains, starts with and ends with are LIKE
/// with `%`, `_` and `[` put in brackets (`N'%50[%]%'`). T-SQL has no IS TRUE, so IS TRUE and IS FALSE are `= 1` and
/// `= 0`; regular expressions are `REGEXP_LIKE` (SQL Server 2025, Azure SQL Database), and has key is
/// `JSON_PATH_EXISTS(…) = 1` (SQL Server 2022 and later). Groups go in parentheses (so reading the text back finds the
/// same groups), a none group as `NOT (… OR …)`, a custom row as written (in parentheses when it holds an AND or OR of
/// its own). T-SQL has no NULLS FIRST or LAST, so a sort that wants NULLs where SQL Server doesn’t put them sorts by
/// `CASE WHEN … IS NULL THEN … END` first.
struct SQLServerConditionWriter {
    /// The columns’ types, by name; a column without one is written without casts, its values as string literals.
    var types: [String: RelationalColumnType]
    /// For comparing rows rather than sending them: no types, a literal written as an expression written as the literal,
    /// and a custom row written as what its SQL reads back as, so two rows that say the same thing write the same text.
    var isCanonical = false

    /// The writer that compares rows.
    static let canonical = SQLServerConditionWriter(types: [:], isCanonical: true)

    // MARK: Clauses

    /// The WHERE condition the root group’s enabled, complete rows make, without the word; "" for none.
    func whereClause(_ root: RelationalConditionGroup) -> String {
        let parts = root.items.compactMap(write)
        guard !parts.isEmpty else { return "" }
        return join(parts, match: root.match, items: [])
    }

    /// The ORDER BY list the sort columns make, each once, without the words; "" for none.
    func orderBy(_ sort: [RelationalSortColumn]) -> String {
        var seen: Set<String> = []
        return sort.compactMap { item -> String? in
            let column = item.column.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !column.isEmpty else { return nil }
            let written = item.isExpression ? column : SQLServerQueryText.quotedIfNeeded(column)
            guard seen.insert(written).inserted else { return nil }
            let direction = item.ascending ? "" : " DESC"
            // SQL Server puts NULLs first going up and last going down; anything else needs a sort key of its own.
            guard let nullsFirst = item.nullsFirst, nullsFirst != item.ascending else { return written + direction }
            let nullKey = "CASE WHEN " + written + " IS NULL THEN " + (nullsFirst ? "0 ELSE 1" : "1 ELSE 0") + " END"
            return nullKey + ", " + written + direction
        }.joined(separator: ", ")
    }

    /// The columns to show, each once, quoted as needed.
    static func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        var seen: Set<String> = []
        return columns.map(\.column).filter { !$0.isEmpty && seen.insert($0).inserted }.map(SQLServerQueryText.quotedIfNeeded)
    }

    // MARK: Items

    /// An item’s SQL: a condition as it is, a group in parentheses (`NOT (…)` for none), a custom row in parentheses when
    /// it needs them; nil when it writes nothing (switched off, incomplete, an operator T-SQL can’t write, or a group
    /// with nothing to write).
    func write(_ item: RelationalConditionItem) -> String? {
        switch item {
        case .condition(let condition):
            guard condition.isEnabled, condition.isComplete else { return nil }
            if condition.op == .custom {
                let sql = condition.values[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let written = SQLServerConditionReader.hasTopLevelBoolean(sql) ? "(" + sql + ")" : sql
                guard isCanonical else { return written }
                // A custom row says what its SQL reads back as: `x = 1` typed as SQL says what the row x = 1 does.
                let read = SQLServerConditionReader.root(from: written)
                if read.items.count == 1, let only = read.items[0].condition, only.op != .custom { return write(.condition(only)) }
                return written
            }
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

    /// Items’ SQL joined as their group’s match joins them. NOT’s parentheses hold a lone AND group without its own.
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

    // MARK: Conditions

    private func write(_ condition: RelationalCondition) -> String? {
        let type = isCanonical ? nil : types[condition.column]
        let column = SQLServerQueryText.quotedIfNeeded(condition.column)
        let values = condition.values
        switch condition.op {
        case .equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual:
            return column + " " + condition.op.rawValue + " " + value(values[0], condition, type)
        case .like, .notLike:
            return textColumn(column, type) + " " + condition.op.rawValue + " " + value(values[0], condition, nil)
        case .iLike, .notILike:
            // T-SQL has no ILIKE: both sides in lower case say the same whatever the collation.
            let negated = condition.op == .notILike ? " NOT" : ""
            return "LOWER(" + textColumn(column, type) + ")" + negated + " LIKE LOWER(" + value(values[0], condition, nil) + ")"
        case .contains, .startsWith, .endsWith:
            let before = condition.op == .startsWith ? "" : "%"
            let after = condition.op == .endsWith ? "" : "%"
            if condition.valuesAreExpressions {
                let parts = (before.isEmpty ? [] : ["N'%'"]) + [expression(values[0])] + (after.isEmpty ? [] : ["N'%'"])
                return textColumn(column, type) + " LIKE CONCAT(" + parts.joined(separator: ", ") + ")"
            }
            return textColumn(column, type) + " LIKE " + SQLServerQueryText.unicodeLiteral(before + Self.escapedForLike(values[0]) + after)
        case .matchesRegex, .matchesRegexIgnoringCase:
            let flags = condition.op == .matchesRegexIgnoringCase ? ", 'i'" : ""
            return "REGEXP_LIKE(" + textColumn(column, type) + ", " + value(values[0], condition, nil) + flags + ")"
        case .isIn, .notIn:
            return column + " " + condition.op.rawValue + " (" + values.map { value($0, condition, type) }.joined(separator: ", ") + ")"
        case .between, .notBetween:
            return column + " " + condition.op.rawValue + " " + value(values[0], condition, type) + " AND " + value(values[1], condition, type)
        case .isNull, .isNotNull:
            return column + " " + condition.op.rawValue
        case .isTrue, .isFalse:
            // Compared as text says what `= 1` read back from the filter bar says, so the row stays IS TRUE.
            let bit = condition.op == .isTrue ? "1" : "0"
            return column + " = " + (isCanonical ? SQLServerQueryText.unicodeLiteral(bit) : bit)
        case .hasKey:
            let path = condition.valuesAreExpressions ? expression(values[0]) : SQLServerQueryText.unicodeLiteral(Self.jsonPath(forKey: values[0]))
            return "JSON_PATH_EXISTS(" + column + ", " + path + ") = 1"
        case .containsValue:
            // T-SQL has nothing that says “contains this value” for every kind of column.
            return nil
        case .custom:
            return values[0]
        }
    }

    /// A value: an expression as written (in parentheses when it holds an AND or OR of its own), or a literal: bare for a
    /// number in a numeric column, `1` or `0` in a `bit` column and `0x…` in a binary one, a plain `'…'` for ASCII text in
    /// a `char` or `varchar` column, otherwise `N'…'`.
    private func value(_ text: String, _ condition: RelationalCondition, _ type: RelationalColumnType?) -> String {
        if condition.valuesAreExpressions { return expression(text) }
        guard let type else { return SQLServerQueryText.unicodeLiteral(text) }
        switch type.category {
        case .integer, .decimal, .floatingPoint, .money:
            return SQLServerQueryText.isNumber(text) ? text : SQLServerQueryText.unicodeLiteral(text)
        case .boolean:
            return SQLServerQueryText.bitLiteral(text) ?? SQLServerQueryText.unicodeLiteral(text)
        default:
            if SQLServerQueryText.isBinary(type), SQLServerQueryText.isBinaryLiteral(text) { return text }
            if SQLServerQueryText.isNonUnicodeText(type), SQLServerQueryText.isASCII(text) { return SQLServerQueryText.asciiLiteral(text) }
            return SQLServerQueryText.unicodeLiteral(text)
        }
    }

    private func expression(_ text: String) -> String {
        let written = plainExpression(text)
        return SQLServerConditionReader.hasTopLevelBoolean(written) ? "(" + written + ")" : written
    }

    private func plainExpression(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isCanonical else { return trimmed }
        // A literal written as an expression says what the literal does.
        let list = SQLServerBuilderTokens.List(trimmed)
        if let literal = SQLServerConditionReader(list: list).value(0..<list.count), !literal.isExpression {
            return SQLServerQueryText.unicodeLiteral(literal.text)
        }
        return trimmed
    }

    /// A column LIKE and REGEXP_LIKE can read: as it is when it’s text (or its type isn’t known), otherwise converted to
    /// text the way PuggleDB shows it: dates and times in ISO form (style 121), money with four decimals (style 2),
    /// binary as `0x…` (style 1).
    private func textColumn(_ column: String, _ type: RelationalColumnType?) -> String {
        guard let type, type.category != .text, type.category != .other else { return column }
        switch type.category {
        case .date, .time, .timestamp, .timestampWithTimeZone: return "CONVERT(nvarchar(max), " + column + ", 121)"
        case .money: return "CONVERT(nvarchar(max), " + column + ", 2)"
        case .binary: return "CONVERT(nvarchar(max), " + column + ", 1)"
        default: return "CONVERT(nvarchar(max), " + column + ")"
        }
    }

    // MARK: Text

    /// A LIKE pattern matching `text` exactly: `%`, `_` and `[` each in brackets.
    static func escapedForLike(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "%": result += "[%]"
            case "_": result += "[_]"
            case "[": result += "[[]"
            default: result.append(character)
            }
        }
        return result
    }

    /// The JSON path to a top-level key: `$.name`, or `$."first name"` with `"` and `\` escaped when the key isn’t a
    /// plain name.
    static func jsonPath(forKey key: String) -> String {
        let plain = !key.isEmpty && key.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) }
            && !(key.unicodeScalars.first.map { ("0"..."9").contains($0) } ?? true)
        if plain { return "$." + key }
        return "$.\"" + key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// SQL with its tokens one space apart and its comments left out, for comparing.
    static func normalized(_ sql: String) -> String {
        let source = SQLServerBuilderTokens(sql)
        return source.tokens.filter { $0.kind != .comment }.map { source.text(of: $0) }.joined(separator: " ")
    }
}

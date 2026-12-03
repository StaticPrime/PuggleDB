import Foundation

/// Writes the builder’s rows as a MySQL WHERE condition, and its sort columns as an ORDER BY list.
///
/// Names go in backticks only when MySQL needs them. A value is a string literal, which MySQL converts to the column’s
/// type, except that a number stays bare for a numeric column, `1` or `0` for a boolean, `0x…` for a binary column and
/// `b'…'` for a BIT one; a FLOAT column compares a number it shows but doesn’t hold exactly as a FLOAT
/// (`CAST(1.1 AS FLOAT)`), since no FLOAT equals the number 1.1; a JSON column compares with `CAST('…' AS JSON)`, so
/// `{"a": 1}` equals `{"a":1}`, and a VECTOR column (MySQL 9) with `STRING_TO_VECTOR('[…]')`, since it takes no text.
/// String literals double their quotes, and their backslashes unless the session has `NO_BACKSLASH_ESCAPES`.
///
/// Contains, starts with and ends with are LIKE with `%` around the value; a value holding `%`, `_` or `!` escapes them
/// with `!` and says so (`LIKE '%50!%%' ESCAPE '!'`), which reads the same in every `sql_mode`, and so does a value with a
/// backslash, which LIKE then reads as itself. Text operators read a BIT
/// column as its binary digits and a binary one as `0x…`, as PuggleDB shows them, and a vector through
/// `VECTOR_TO_STRING` (which writes each number as `2.50000e+00`); MySQL reads numbers and dates as text by itself (a
/// FLOAT with 6 significant digits). Regular expressions are `REGEXP` (as the column’s collation compares, usually
/// ignoring case) and `REGEXP_LIKE(…, 'i')`; JSON contains is `JSON_CONTAINS(…)` and has key
/// `JSON_CONTAINS_PATH(…, 'one', '$.key')`. IS TRUE and IS FALSE are MySQL’s own. Groups go in parentheses (so reading the text back finds the same groups), a none group
/// as `NOT (… OR …)`, a custom row as written (in parentheses when it holds an AND or OR of its own). MySQL has no NULLS
/// FIRST or LAST, so a sort that wants NULLs where MySQL doesn’t put them (first going up, last going down) sorts by
/// `column IS NULL` first.
struct MySQLConditionWriter {
    /// The columns’ types, by name; a column without one is written without casts, its values as string literals.
    var types: [String: RelationalColumnType]
    /// How the session reads quotes and backslashes.
    var mode = MySQLBuilderTokens.Mode()
    /// Whether the server has `CAST(… AS FLOAT)` (`MySQLDialect.comparesExactly`).
    var castsToFloat = true
    /// For comparing rows rather than sending them: no types, a literal written as an expression written as the literal,
    /// and a custom row written as what its SQL reads back as, so two rows that say the same thing write the same text.
    var isCanonical = false

    /// The writer that compares rows, for text read in `mode`.
    static func canonical(mode: MySQLBuilderTokens.Mode) -> MySQLConditionWriter {
        MySQLConditionWriter(types: [:], mode: mode, isCanonical: true)
    }

    /// The character contains, starts with and ends with escape `%` and `_` with.
    static let likeEscape: Unicode.Scalar = "!"

    // MARK: Clauses

    /// The WHERE condition the root group’s enabled, complete rows make, without the word; "" for none.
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
            let written = item.isExpression ? column : MySQLQueryText.quotedIfNeeded(column)
            guard seen.insert(written).inserted else { return nil }
            let direction = item.ascending ? "" : " DESC"
            // MySQL puts NULLs first going up and last going down; anything else sorts by `IS NULL` first.
            guard let nullsFirst = item.nullsFirst, nullsFirst != item.ascending else { return written + direction }
            return written + " IS NULL" + (nullsFirst ? " DESC" : "") + ", " + written + direction
        }.joined(separator: ", ")
    }

    /// The columns to show, each once, quoted as needed.
    static func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        var seen: Set<String> = []
        return columns.map(\.column).filter { !$0.isEmpty && seen.insert($0).inserted }.map(MySQLQueryText.quotedIfNeeded)
    }

    // MARK: Items

    /// An item’s SQL: a condition as it is, a group in parentheses (`NOT (…)` for none), a custom row in parentheses when
    /// it needs them; nil when it writes nothing (switched off, incomplete, or a group with nothing to write).
    func write(_ item: RelationalConditionItem) -> String? {
        switch item {
        case .condition(let condition):
            guard condition.isEnabled, condition.isComplete else { return nil }
            if condition.op == .custom {
                let sql = condition.values[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let written = MySQLConditionReader.hasTopLevelBoolean(sql, mode: mode) ? "(" + sql + ")" : sql
                guard isCanonical else { return written }
                // A custom row says what its SQL reads back as: `x = 1` typed as SQL says what the row x = 1 does.
                let read = MySQLConditionReader.root(from: written, mode: mode)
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
        let column = MySQLQueryText.quotedIfNeeded(condition.column)
        let values = condition.values
        switch condition.op {
        case .equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual:
            return column + " " + condition.op.rawValue + " " + value(values[0], condition, type)
        case .like, .notLike:
            return textColumn(column, type) + " " + condition.op.rawValue + " " + value(values[0], condition, nil)
        case .iLike, .notILike:
            // MySQL has no ILIKE: both sides in lower case say the same whatever the collation.
            let negated = condition.op == .notILike ? " NOT" : ""
            return "LOWER(" + textColumn(column, type) + ")" + negated + " LIKE LOWER(" + value(values[0], condition, nil) + ")"
        case .contains, .startsWith, .endsWith:
            let before = condition.op == .startsWith ? "" : "%"
            let after = condition.op == .endsWith ? "" : "%"
            if condition.valuesAreExpressions {
                let parts = (before.isEmpty ? [] : ["'%'"]) + [expression(values[0])] + (after.isEmpty ? [] : ["'%'"])
                return textColumn(column, type) + " LIKE CONCAT(" + parts.joined(separator: ", ") + ")"
            }
            let escaped = Self.escapedForLike(values[0])
            let pattern = literal(before + escaped + after)
            // With its own ESCAPE character, LIKE reads a backslash as itself whatever the mode.
            let needsEscape = escaped != values[0] || MySQLQuoting.contains("\\", in: values[0])
            let escape = needsEscape ? " ESCAPE '" + String(Self.likeEscape) + "'" : ""
            return textColumn(column, type) + " LIKE " + pattern + escape
        case .matchesRegex:
            return textColumn(column, type) + " REGEXP " + value(values[0], condition, nil)
        case .matchesRegexIgnoringCase:
            return "REGEXP_LIKE(" + textColumn(column, type) + ", " + value(values[0], condition, nil) + ", 'i')"
        case .isIn, .notIn:
            return column + " " + condition.op.rawValue + " (" + values.map { value($0, condition, type) }.joined(separator: ", ") + ")"
        case .between, .notBetween:
            return column + " " + condition.op.rawValue + " " + value(values[0], condition, type) + " AND " + value(values[1], condition, type)
        case .isNull, .isNotNull, .isTrue, .isFalse:
            return column + " " + condition.op.rawValue
        case .containsValue:
            let document = condition.valuesAreExpressions ? expression(values[0]) : literal(Self.jsonDocument(values[0]))
            return "JSON_CONTAINS(" + column + ", " + document + ")"
        case .hasKey:
            let path = condition.valuesAreExpressions ? expression(values[0]) : literal(Self.jsonPath(forKey: values[0]))
            return "JSON_CONTAINS_PATH(" + column + ", 'one', " + path + ")"
        case .custom:
            return values[0]
        }
    }

    /// A value: an expression as written (in parentheses when it holds an AND or OR of its own), or a literal: bare for a
    /// number in a numeric column (cast for a FLOAT that shows it), `1` or `0` for a boolean, `0x…` in a binary column,
    /// `b'…'` in a BIT one, `CAST('…' AS JSON)` in a JSON one, otherwise a string literal.
    private func value(_ text: String, _ condition: RelationalCondition, _ type: RelationalColumnType?) -> String {
        if condition.valuesAreExpressions { return expression(text) }
        guard let type else { return literal(text) }
        switch MySQLQueryText.valueKind(type) {
        case .signedInteger, .unsignedInteger, .decimal, .fixedFloat, .double:
            return MySQLQueryText.isNumber(text) ? text : literal(text)
        case .float:
            return MySQLQueryText.isNumber(text) ? MySQLNumberText.floatOperand(text, castsToFloat: castsToFloat) : literal(text)
        case .boolean:
            return MySQLQueryText.booleanLiteral(text) ?? (MySQLQueryText.isNumber(text) ? text : literal(text))
        case .binary:
            return MySQLQueryText.binaryLiteral(text) ?? literal(text)
        case .bit:
            if let digits = MySQLQueryText.bitDigits(text) { return "b'" + digits + "'" }
            return MySQLQueryText.isInteger(text) ? text : literal(text)
        case .json:
            return "CAST(" + literal(text) + " AS JSON)"
        case .vector:
            return "STRING_TO_VECTOR(" + literal(text) + ")"
        default:
            return literal(text)
        }
    }

    /// A string literal as the session reads it.
    private func literal(_ text: String) -> String {
        MySQLQueryText.readableLiteral(text, backslashEscapes: mode.backslashEscapes)
    }

    private func expression(_ text: String) -> String {
        let written = plainExpression(text)
        return MySQLConditionReader.hasTopLevelBoolean(written, mode: mode) ? "(" + written + ")" : written
    }

    private func plainExpression(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isCanonical else { return trimmed }
        // A literal written as an expression says what the literal does.
        let list = MySQLBuilderTokens.List(trimmed, mode: mode)
        if let literal = MySQLConditionReader(list: list).value(0..<list.count), !literal.isExpression {
            return self.literal(literal.text)
        }
        return trimmed
    }

    /// A column LIKE and REGEXP can read as PuggleDB shows it: as it is (MySQL reads numbers, dates and JSON as text by
    /// itself), a BIT column as its binary digits, a binary one as `0x…`, a vector as `VECTOR_TO_STRING` writes it (MySQL
    /// reads no vector as text by itself).
    private func textColumn(_ column: String, _ type: RelationalColumnType?) -> String {
        guard let type else { return column }
        switch MySQLQueryText.valueKind(type) {
        case .bit(let width): return "LPAD(BIN(" + column + "), \(width), '0')"
        case .binary: return "CONCAT('0x', HEX(" + column + "))"
        case .vector: return "VECTOR_TO_STRING(" + column + ")"
        default: return column
        }
    }

    // MARK: Text

    /// A LIKE pattern matching `text` exactly, with `%`, `_` and the escape character itself escaped by `!`.
    static func escapedForLike(_ text: String) -> String {
        MySQLQuoting.escapedForLike(text, escape: likeEscape)
    }

    /// The JSON document JSON_CONTAINS looks for: the text as it is when it’s JSON (`"red"`, `[1, 2]`, `{"a": 1}`, `42`),
    /// otherwise a JSON string of it, so `red` looks for "red".
    static func jsonDocument(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, (try? RelationalJSONParser.parse(trimmed)) != nil { return trimmed }
        return String(decoding: RelationalJSONWriter.bytes(.string(text), pretty: false), as: UTF8.self)
    }

    /// The JSON path to a top-level key: `$.name`, or `$."first name"` with `"` and `\` escaped when the key isn’t a
    /// plain name.
    static func jsonPath(forKey key: String) -> String {
        let plain = !key.isEmpty && key.unicodeScalars.allSatisfy { $0 == "_" || $0 == "$" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) }
            && !(key.unicodeScalars.first.map { ("0"..."9").contains($0) } ?? true)
        return "$." + (plain ? key : MySQLQuoting.jsonPathKey(key))
    }

    /// SQL with its tokens one space apart and its comments left out, for comparing.
    static func normalized(_ sql: String, mode: MySQLBuilderTokens.Mode) -> String {
        let source = MySQLBuilderTokens(sql, mode: mode)
        return source.tokens.filter { $0.kind != .comment }.map { source.text(of: $0) }.joined(separator: " ")
    }
}

import Foundation

/// Writes the builder’s rows as a MySQL WHERE condition, and its sort columns as an ORDER BY list.
///
/// Names go in backticks only when MySQL needs them. A value is a string literal, which MySQL converts to the column’s
/// type, except that a number stays bare for a numeric column, `1` or `0` for a boolean, `0x…` for a binary column and
/// `b'…'` for a BIT one; a FLOAT column compares a number it shows but doesn’t hold exactly as a FLOAT
/// (`CAST(1.1 AS FLOAT)`), since no FLOAT equals the number 1.1; a JSON column compares with `CAST('…' AS JSON)`, so
/// `{"a": 1}` equals `{"a":1}`, a VECTOR column (MySQL 9) with `STRING_TO_VECTOR('[…]')`, since it takes no text, and a
/// spatial column with `ST_GeomFromText('POINT(1 2)', 4326)` for `SRID=4326;POINT(1 2)`, or with `0x…` for its bytes.
/// String literals double their quotes, and their backslashes unless the session has `NO_BACKSLASH_ESCAPES`.
///
/// Contains, starts with and ends with are LIKE with `%` around the value; a value holding `%`, `_` or `!` escapes them
/// with `!` and says so (`LIKE '%50!%%' ESCAPE '!'`), which reads the same in every `sql_mode`, and so does a value with a
/// backslash, which LIKE then reads as itself. Text operators read a BIT
/// column as its binary digits and a binary one as `0x…`, as PuggleDB shows them (LIKE and its kin as `HEX(…)`’s digits,
/// the `0x` matched here, as `CONCAT('0x', HEX(…))` is NULL for a value over half of `max_allowed_packet`), and a vector through
/// `VECTOR_TO_STRING` (which writes each number as `2.50000e+00`); MySQL reads numbers and dates as text by itself (a
/// FLOAT with 6 significant digits). Regular expressions are `REGEXP` (as the column’s collation compares, usually
/// ignoring case) and `REGEXP_LIKE(…, 'i')`; JSON contains is `JSON_CONTAINS(…)` and has key
/// `JSON_CONTAINS_PATH(…, 'one', '$.key')`. IS TRUE and IS FALSE are MySQL’s own. Groups go in parentheses (so reading the text back finds the same groups), a none group
/// as `NOT (… OR …)`, a custom row as written (in parentheses when it holds an AND or OR of its own). MySQL has no NULLS
/// FIRST or LAST, so a sort that wants NULLs where MySQL doesn’t put them (first going up, last going down) sorts by
/// `column IS NULL` first.
struct MySQLConditionWriter {
    /// The columns’ types, by name (in any case, as MySQL compares column names); a column without one is written without
    /// casts, its values as string literals.
    var types: RelationalColumnTypes
    /// How the session reads quotes and backslashes.
    var mode = MySQLBuilderTokens.Mode()
    /// Whether the server has `CAST(… AS FLOAT)` (`MySQLDialect.comparesExactly`).
    var castsToFloat = true
    /// For comparing rows rather than sending them: a literal written as an expression written as that literal where the
    /// reader reads it as the value (a string anywhere else), and a custom row written as what its SQL reads back as by
    /// the types, so two rows that say the same thing write the same text, and a row whose SQL says something else (a
    /// custom row, `data = '0x0A'` beside the bytes `0x0A`) never writes another’s.
    var isCanonical = false

    /// The writer that compares rows, for text read in `mode` by the columns’ `types`.
    static func canonical(mode: MySQLBuilderTokens.Mode, types: RelationalColumnTypes = [:]) -> MySQLConditionWriter {
        MySQLConditionWriter(types: types, mode: mode, isCanonical: true)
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

    /// The ORDER BY list the sort columns make, each once (scalar by scalar: two columns whose names differ only in how an
    /// accent is written, which MySQL keeps apart, are two), without the words; "" for none.
    func orderBy(_ sort: [RelationalSortColumn]) -> String {
        var seen: Set<ScalarName> = []
        return sort.compactMap { item -> String? in
            let column = item.column.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !column.isEmpty else { return nil }
            let written = item.isExpression ? column : MySQLQueryText.quotedIfNeeded(column)
            guard seen.insert(ScalarName(written)).inserted else { return nil }
            let direction = item.ascending ? "" : " DESC"
            // MySQL puts NULLs first going up and last going down; anything else sorts by `IS NULL` first.
            guard let nullsFirst = item.nullsFirst, nullsFirst != item.ascending else { return written + direction }
            return written + " IS NULL" + (nullsFirst ? " DESC" : "") + ", " + written + direction
        }.joined(separator: ", ")
    }

    /// The columns to show, each once (scalar by scalar), quoted as needed.
    static func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        var seen: Set<ScalarName> = []
        return columns.map(\.column).filter { !$0.isEmpty && seen.insert(ScalarName($0)).inserted }.map(MySQLQueryText.quotedIfNeeded)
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
                let read = MySQLConditionReader.root(from: written, mode: mode, types: types)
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
        let type = MySQLQueryText.type(of: condition.column, in: types)
        let column = MySQLQueryText.quotedIfNeeded(condition.column)
        let values = condition.values
        switch condition.op {
        case .equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual:
            return column + " " + condition.op.rawValue + " " + value(values[0], condition, type)
        case .like, .notLike:
            if let digits = hexDigitsLike(condition, column, type) { return digits }
            return textColumn(column, type) + " " + condition.op.rawValue + " " + pattern(values[0], condition)
        case .iLike, .notILike:
            // MySQL has no ILIKE: both sides in lower case say the same whatever the collation.
            let negated = condition.op == .notILike ? " NOT" : ""
            return "LOWER(" + textColumn(column, type) + ")" + negated + " LIKE LOWER(" + pattern(values[0], condition) + ")"
        case .contains, .startsWith, .endsWith:
            let before = condition.op == .startsWith ? "" : "%"
            let after = condition.op == .endsWith ? "" : "%"
            if condition.valuesAreExpressions {
                let parts = (before.isEmpty ? [] : ["'%'"]) + [expression(values[0])] + (after.isEmpty ? [] : ["'%'"])
                return textColumn(column, type) + " LIKE CONCAT(" + parts.joined(separator: ", ") + ")"
            }
            if let digits = hexDigitsLike(condition, column, type) { return digits }
            let like = Self.likePattern(condition.op, values[0])
            let escape = like.escapes ? " ESCAPE '" + String(Self.likeEscape) + "'" : ""
            return textColumn(column, type) + " LIKE " + literal(like.pattern) + escape
        case .matchesRegex:
            return textColumn(column, type) + " REGEXP " + pattern(values[0], condition)
        case .matchesRegexIgnoringCase:
            if mode.isMariaDB {
                // MariaDB has no REGEXP_LIKE: the pattern itself says to ignore case.
                let ignoring = condition.valuesAreExpressions ? "CONCAT('(?i)', " + expression(values[0]) + ")" : literal("(?i)" + values[0])
                return textColumn(column, type) + " REGEXP " + ignoring
            }
            return "REGEXP_LIKE(" + textColumn(column, type) + ", " + pattern(values[0], condition) + ", 'i')"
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
    /// `b'…'` in a BIT one, `CAST('…' AS JSON)` in a JSON one, `ST_GeomFromText('…', srid)` (or `0x…`) in a spatial one,
    /// otherwise a string literal.
    private func value(_ text: String, _ condition: RelationalCondition, _ type: RelationalColumnType?) -> String {
        guard condition.valuesAreExpressions else { return typedValue(text, type) }
        // Comparing rows, a literal written as an expression says what the value it reads as does.
        if isCanonical, let literal = Self.literal(in: text, mode: mode),
           MySQLQueryText.readsAsValue(literal.form, literal.text, kind: type.map(MySQLQueryText.valueKind)) {
            return typedValue(literal.text, type)
        }
        return expression(text)
    }

    /// A pattern, which the writer writes as a string: an expression as written, or a string literal.
    private func pattern(_ text: String, _ condition: RelationalCondition) -> String {
        condition.valuesAreExpressions ? expression(text) : literal(text)
    }

    /// A value’s literal for a column of `type`, as `value` describes.
    private func typedValue(_ text: String, _ type: RelationalColumnType?) -> String {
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
            // MariaDB keeps JSON as its text, and compares it so.
            return mode.isMariaDB ? literal(text) : "CAST(" + literal(text) + " AS JSON)"
        case .vector:
            // MariaDB’s results give a vector as its bytes (`0x…`), which compare as they are.
            if mode.isMariaDB, let bytes = MySQLQueryText.binaryLiteral(text) { return bytes }
            return (mode.isMariaDB ? "VEC_FromText(" : "STRING_TO_VECTOR(") + literal(text) + ")"
        case .spatial:
            // A geometry compares with a geometry: its own bytes (`0x…`), or its WKT read in its SRID, which a string
            // literal never equals.
            if let bytes = MySQLQueryText.binaryLiteral(text) { return bytes }
            let (srid, wkt) = MySQLQueryText.spatialText(text)
            return "ST_GeomFromText(" + literal(wkt) + ", \(srid))"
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
        // A string written as an expression says what the string does.
        if let literal = Self.literal(in: trimmed, mode: mode), literal.form == .string { return self.literal(literal.text) }
        return trimmed
    }

    /// The literal `text` is, as the reader reads one; nil when it isn’t one.
    private static func literal(in text: String, mode: MySQLBuilderTokens.Mode) -> (text: String, form: MySQLQueryText.LiteralForm)? {
        let list = MySQLBuilderTokens.List(text, mode: mode)
        return list.count > 0 ? MySQLConditionReader(list: list).literal(0..<list.count) : nil
    }

    /// A column LIKE and REGEXP can read as PuggleDB shows it: as it is (MySQL reads numbers, dates and JSON as text by
    /// itself), a BIT column as its binary digits, a binary one as `0x…`, a vector as `VECTOR_TO_STRING` writes it (MySQL
    /// reads no vector as text by itself).
    private func textColumn(_ column: String, _ type: RelationalColumnType?) -> String {
        guard let type else { return column }
        switch MySQLQueryText.valueKind(type) {
        case .bit(let width): return "LPAD(BIN(" + column + "), \(width), '0')"
        case .binary: return "CONCAT('0x', HEX(" + column + "))"
        case .vector: return (mode.isMariaDB ? "VEC_ToText(" : "VECTOR_TO_STRING(") + column + ")"
        default: return column
        }
    }

    /// LIKE on a binary column’s `HEX(column)`, its digits, with the `0x` PuggleDB shows before them matched here, which
    /// reads a value of any length; nil for other columns, and for a pattern on `CONCAT('0x', HEX(column))` alone (see
    /// `hexDigitsPattern`), which is NULL for a value over half of `max_allowed_packet`.
    private func hexDigitsLike(_ condition: RelationalCondition, _ column: String, _ type: RelationalColumnType?) -> String? {
        guard let type, MySQLQueryText.valueKind(type) == .binary, let digits = Self.hexDigitsPattern(for: condition, mode: mode) else { return nil }
        let op = condition.op == .notLike ? " NOT LIKE " : " LIKE "
        return "HEX(" + column + ")" + op + literal(digits.pattern) + (digits.escapes ? " ESCAPE '" + String(Self.likeEscape) + "'" : "")
    }

    // MARK: Text

    /// A LIKE pattern matching `text` exactly, with `%`, `_` and the escape character itself escaped by `!`.
    static func escapedForLike(_ text: String) -> String {
        MySQLQuoting.escapedForLike(text, escape: likeEscape)
    }

    /// The pattern contains, starts with or ends with matches its value with: `%` before it, after it or both, with `%`,
    /// `_` and `!` escaped by `!`; `escapes` when it needs `ESCAPE '!'`, which a backslash needs too, so that LIKE reads it
    /// as itself whatever the mode.
    static func likePattern(_ op: RelationalConditionOperator, _ value: String) -> (pattern: String, escapes: Bool) {
        let escaped = escapedForLike(value)
        let before = op == .startsWith ? "" : "%"
        let after = op == .endsWith ? "" : "%"
        return (before + escaped + after, escaped != value || MySQLQuoting.contains("\\", in: value))
    }

    /// The pattern on a binary value’s `HEX(…)` digits that a contains, starts with, ends with, LIKE or NOT LIKE row with
    /// a value (not an expression) finds exactly the values with, those whose `0x…` its own pattern matches, and whether
    /// it needs `ESCAPE '!'`: `0A%` for starts with `0x0A`, `%0A%` for contains `0A`. Nil when there’s no one such pattern
    /// (see `patternOnDigits`).
    static func hexDigitsPattern(for condition: RelationalCondition, mode: MySQLBuilderTokens.Mode) -> (pattern: String, escapes: Bool)? {
        guard !condition.valuesAreExpressions, let value = condition.values.first else { return nil }
        let pattern: (pattern: String, escapes: Bool)
        let escape: Unicode.Scalar?
        switch condition.op {
        case .contains, .startsWith, .endsWith:
            pattern = likePattern(condition.op, value)
            escape = pattern.escapes ? likeEscape : nil
        case .like, .notLike:
            // Written without ESCAPE, so a backslash escapes unless the session has NO_BACKSLASH_ESCAPES.
            pattern = (value, false)
            escape = mode.backslashEscapes ? "\\" : nil
        default:
            return nil
        }
        return patternOnDigits(pattern.pattern, escape: escape).map { ($0, pattern.escapes) }
    }

    /// What a LIKE pattern on `0x` and hex digits leaves for the digits once it has matched the `0x`, whatever the
    /// collation, as the rest of its own text (so it reads with the same escape character): `0A%` of `0x0A%`, all of
    /// `%0A%`, `0A%` of `%x0A%` (no digit is an x). LIKE matches a character at a time: `0` and `x` match themselves,
    /// `_` any one, `%` any run, and another printable ASCII character neither, nor ever a hex digit, so a rest holding
    /// one is left out. Nil when the collation decides (an `X`, which is `x` where case is ignored, or a character outside
    /// ASCII, which may be `0` or `x` where width or accents are), or when two rests are left (`%%0A%`).
    static func patternOnDigits(_ pattern: String, escape: Unicode.Scalar?) -> String? {
        enum Piece { case character(Unicode.Scalar), one, any }
        let scalars = pattern.unicodeScalars
        var pieces: [(piece: Piece, start: String.UnicodeScalarView.Index)] = []
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let start = index
            let scalar = scalars[index]
            scalars.formIndex(after: &index)
            if let escape, scalar == escape {
                // An escape character that ends the pattern stands for itself: left to CONCAT.
                guard index < scalars.endIndex else { return nil }
                pieces.append((.character(scalars[index]), start))
                scalars.formIndex(after: &index)
            } else {
                pieces.append((scalar == "%" ? .any : scalar == "_" ? .one : .character(scalar), start))
            }
        }
        func isPrintableASCII(_ scalar: Unicode.Scalar) -> Bool { (0x20...0x7E).contains(scalar.value) }
        // Where the pattern can go on once the piece at `position` (or a `%` before it) has matched `shown`; nil when
        // the collation decides.
        func matching(_ shown: Unicode.Scalar, from position: Int) -> Set<Int>? {
            guard position < pieces.count else { return [] }
            switch pieces[position].piece {
            case .any:
                return matching(shown, from: position + 1)?.union([position])
            case .one:
                return [position + 1]
            case .character(let written):
                if written == shown { return [position + 1] }
                return isPrintableASCII(written) && String(written).lowercased() != String(shown) ? [] : nil
            }
        }
        guard let afterZero = matching("0", from: 0) else { return nil }
        var rests: Set<Int> = []
        for position in afterZero {
            guard let afterX = matching("x", from: position) else { return nil }
            rests.formUnion(afterX)
        }
        let possible = rests.filter { rest in
            !pieces[rest...].contains { piece in
                guard case .character(let written) = piece.piece else { return false }
                return isPrintableASCII(written) && !written.properties.isASCIIHexDigit
            }
        }
        guard possible.count == 1, let rest = possible.first else { return nil }
        return rest == pieces.count ? "" : String(scalars[pieces[rest].start...])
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

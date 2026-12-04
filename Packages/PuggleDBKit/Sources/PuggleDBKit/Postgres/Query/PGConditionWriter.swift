import Foundation

/// Writes the builder's rows as a WHERE condition and an ORDER BY list.
///
/// Columns are quoted when they must be. A value is a string literal, which takes the column's type without a cast,
/// except that numbers stay bare for numeric columns and `true`/`false` for boolean ones. Casts go where an operator
/// needs one: a column that isn't text is read as text for LIKE and regular expressions (`id::text LIKE '%7%'`),
/// json is read as jsonb for `@>` and `?`, a JSON value is `'{"a":1}'::jsonb`, and an array element is
/// `ARRAY['a']`, cast to the column's array type unless that's `text[]`. Groups are written in parentheses (so
/// reading the text back finds the same groups), NOT groups as `NOT (… OR …)`, and a custom row's SQL as written, in
/// parentheses when it holds an AND or OR of its own.
struct PGConditionWriter {
    /// The columns' types, by name scalar by scalar: of two columns whose names differ only in how an accent is
    /// written, each writes by its own.
    var types: PGColumnTypes
    /// For comparing rows rather than sending them: no types, a literal written as an expression written as the
    /// literal, and a custom row written as what its SQL reads back as, so two rows that say the same thing write the
    /// same text (once `normalized` evens out its spacing).
    var isCanonical = false

    static let canonical = PGConditionWriter(types: [:], isCanonical: true)

    // MARK: Clauses

    func whereClause(_ root: PGConditionGroup) -> String {
        let parts = root.items.compactMap(write)
        guard !parts.isEmpty else { return "" }
        return join(parts, match: root.match)
    }

    func orderBy(_ sort: [PGSortColumn]) -> String {
        // Each column once, scalar by scalar: two columns whose names differ only in how an accent is written are two.
        var seen: Set<ScalarName> = []
        return sort.compactMap { item -> String? in
            let column = item.column.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !column.isEmpty else { return nil }
            var text = item.isExpression ? column : PostgresSQL.quoteIdentifier(column)
            guard seen.insert(ScalarName(text)).inserted else { return nil }
            if !item.ascending { text += " DESC" }
            if let nullsFirst = item.nullsFirst { text += nullsFirst ? " NULLS FIRST" : " NULLS LAST" }
            return text
        }.joined(separator: ", ")
    }

    // MARK: Items

    /// An item's SQL: a condition as it is, a group in parentheses (`NOT (…)` for none), a custom row in parentheses
    /// when it needs them; nil when it writes nothing (switched off, incomplete, or a group with nothing to write).
    func write(_ item: PGConditionItem) -> String? {
        switch item {
        case .condition(let condition):
            guard condition.isEnabled, condition.isCompleteForWriting else { return nil }
            if condition.op == .custom {
                let sql = condition.values[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let written = PGConditionParser.hasTopLevelBoolean(sql) ? "(" + sql + ")" : sql
                guard isCanonical else { return written }
                // A custom row says what its SQL reads back as: `x = 1` typed as SQL says what the row x = 1 does.
                let read = PGConditionParser.root(from: written)
                if read.items.count == 1, read.items[0].condition?.op != .custom { return write(read.items[0]) }
                return written
            }
            return write(condition)
        case .group(let group):
            guard group.isEnabled else { return nil }
            let parts = group.items.compactMap(write)
            guard !parts.isEmpty else { return nil }
            switch group.match {
            case .all, .any: return "(" + join(parts, match: group.match) + ")"
            case .none: return join(parts, match: .none, items: group.items)
            }
        }
    }

    /// Items' SQL joined as their group's match joins them. NOT's parentheses hold an AND group without its own.
    private func join(_ parts: [String], match: PGConditionGroup.Match, items: [PGConditionItem] = []) -> String {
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

    private func write(_ condition: PGCondition) -> String {
        let type = isCanonical ? nil : types[condition.column]
        let column = PostgresSQL.quoteIdentifier(condition.column)
        let values = condition.values
        switch condition.op {
        case .equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual:
            return column + " " + condition.op.rawValue + " " + value(values[0], condition, type)
        case .like, .notLike, .iLike, .notILike:
            return textColumn(column, type) + " " + condition.op.rawValue + " " + value(values[0], condition, nil)
        case .contains, .startsWith, .endsWith:
            let before = condition.op == .startsWith ? "" : "%"
            let after = condition.op == .endsWith ? "" : "%"
            if condition.valuesAreExpressions {
                var pattern = expression(values[0])
                if !before.isEmpty { pattern = "'%' || " + pattern }
                if !after.isEmpty { pattern += " || '%'" }
                return textColumn(column, type) + " LIKE " + pattern
            }
            return textColumn(column, type) + " LIKE " + PGValues.literal(before + Self.escapedForLike(values[0]) + after)
        case .matchesRegex, .matchesRegexIgnoringCase:
            return textColumn(column, type) + " " + condition.op.rawValue + " " + value(values[0], condition, nil)
        case .isIn, .notIn:
            return column + " " + condition.op.rawValue + " (" + values.map { value($0, condition, type) }.joined(separator: ", ") + ")"
        case .between, .notBetween:
            return column + " " + condition.op.rawValue + " " + value(values[0], condition, type) + " AND " + value(values[1], condition, type)
        case .isNull, .isNotNull, .isTrue, .isFalse:
            return column + " " + condition.op.rawValue
        case .containsValue:
            return containment(column, values[0], condition, type)
        case .hasKey:
            return jsonbColumn(column, type) + " ? " + value(values[0], condition, nil)
        case .custom:
            return values[0]
        }
    }

    /// A value: an expression as written (in parentheses when it holds an AND or OR of its own), or a literal: bare
    /// for a number in a numeric column and for true or false in a boolean one, otherwise a string literal.
    private func value(_ text: String, _ condition: PGCondition, _ type: PGType?) -> String {
        if condition.valuesAreExpressions { return expression(text) }
        switch type?.category {
        case .integer?, .decimal?, .floatingPoint?:
            return Self.isNumber(text) ? text : PGValues.literal(text)
        case .boolean?:
            return ["true", "false"].contains(text.lowercased()) ? text : PGValues.literal(text)
        default:
            return PGValues.literal(text)
        }
    }

    private func expression(_ text: String) -> String {
        let written = plainExpression(text)
        return PGConditionParser.hasTopLevelBoolean(written) ? "(" + written + ")" : written
    }

    private func plainExpression(_ text: String) -> String {
        guard isCanonical else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        // A literal written as an expression says what the literal does.
        let list = PGTokenList(PGSource(text))
        if let literal = PGConditionParser(list: list).value(0..<list.count), !literal.isExpression {
            return PGValues.literal(literal.text)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `@>`: JSON as jsonb, an array element as an array of the column's type, a range's element as its type.
    private func containment(_ column: String, _ text: String, _ condition: PGCondition, _ type: PGType?) -> String {
        if condition.valuesAreExpressions { return jsonbColumn(column, type) + " @> " + expression(text) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let literal = PGValues.literal(text)
        switch type?.category {
        case .json?:
            return jsonbColumn(column, type) + " @> " + literal + "::jsonb"
        case .array?:
            if trimmed.unicodeScalars.first == "{" { return column + " @> " + literal }
            let cast = type.map { $0.name == "text[]" ? "" : "::" + PGCastTypes.castName($0.name) } ?? ""
            return column + " @> ARRAY[" + literal + "]" + cast
        case .range?:
            if let first = trimmed.unicodeScalars.first, first == "[" || first == "(" || trimmed.lowercased() == "empty" { return column + " @> " + literal }
            guard let element = type.flatMap({ PGCastTypes.rangeElement($0.name) }) else { return column + " @> " + literal }
            return column + " @> " + literal + "::" + element
        default:
            if Self.isJSONContainer(trimmed) { return column + " @> " + literal + "::jsonb" }
            if trimmed.unicodeScalars.first == "{" { return column + " @> " + literal }
            return column + " @> ARRAY[" + literal + "]"
        }
    }

    /// A column LIKE and `~` can read: cast to text when its type isn't text.
    private func textColumn(_ column: String, _ type: PGType?) -> String {
        guard let type, type.category != .text, type.category != .other else { return column }
        return column + "::text"
    }

    /// A column `@>` and `?` can read as JSON: json is cast to jsonb.
    private func jsonbColumn(_ column: String, _ type: PGType?) -> String {
        type?.oid == PGTypeOID.json ? column + "::jsonb" : column
    }

    // MARK: Text

    /// A LIKE pattern matching `text` exactly: `\`, `%` and `_` escaped with a backslash, whatever mark joins them.
    static func escapedForLike(_ text: String) -> String {
        ScalarText.rewriting(text) { $0 == "\\" || $0 == "%" || $0 == "_" ? "\\" + String($0) : nil }
    }

    /// A number SQL reads as one: `42`, `-3.5`, `.5`, `1e10`.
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

    /// A JSON object or array (what `@>` compares as jsonb).
    static func isJSONContainer(_ text: String) -> Bool {
        guard let first = text.first, first == "{" || first == "[", let data = text.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])).map { $0 is [Any] || $0 is [String: Any] } ?? false
    }

    /// SQL with its tokens one space apart and its comments left out, for comparing.
    static func normalized(_ sql: String) -> String {
        let source = PGSource(sql)
        return source.tokens.filter { $0.kind != .comment }.map { source.text(of: $0) }.joined(separator: " ")
    }
}

/// Type names as casts write them.
enum PGCastTypes {
    /// A column's type (`format_type`'s name) as a cast that keeps a value whole: without length or precision, which
    /// would cut a value short instead of failing (`character varying(10)[]` → `character varying[]`,
    /// `numeric(10,2)` → `numeric`), with `character(n)` as `bpchar` and `bit(n)` as `bit varying` (the plain names
    /// mean a length of one).
    static func castName(_ typeName: String) -> String {
        var result = String.UnicodeScalarView()
        var depth = 0
        var inQuotes = false
        for scalar in typeName.unicodeScalars {
            if scalar == "\"" { inQuotes.toggle() }
            if !inQuotes {
                if scalar == "(" { depth += 1; continue }
                if scalar == ")" { depth = max(depth - 1, 0); continue }
                // Spaces run together outside quotes only: a quoted name keeps its own.
                if scalar == " ", result.last == " " { continue }
            }
            if depth == 0 { result.append(scalar) }
        }
        var base = String(result).trimmingCharacters(in: .whitespaces)
        var suffix = ""
        while base.hasSuffix("[]") {
            suffix += "[]"
            base = String(base.dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        switch base {
        case "character", "char": base = "bpchar"
        case "bit": base = "bit varying"
        default: break
        }
        return base + suffix
    }

    /// The element type of a built-in range or multirange type.
    static func rangeElement(_ typeName: String) -> String? {
        switch typeName {
        case "int4range", "int4multirange": "integer"
        case "int8range", "int8multirange": "bigint"
        case "numrange", "nummultirange": "numeric"
        case "tsrange", "tsmultirange": "timestamp"
        case "tstzrange", "tstzmultirange": "timestamp with time zone"
        case "daterange", "datemultirange": "date"
        default: nil
        }
    }
}

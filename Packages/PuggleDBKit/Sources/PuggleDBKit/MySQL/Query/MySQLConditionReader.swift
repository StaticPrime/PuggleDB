import Foundation

/// Reads a MySQL WHERE condition into the builder’s rows, and an ORDER BY list into its sort.
///
/// AND (`&&`), OR (`||`) and NOT (`!`) nest as MySQL nests them, AND before OR; parentheses make a group, NOT a none group.
/// A condition becomes a row when it’s a column (bare or in backticks, or read as text where the writer reads it so)
/// compared with a value: `=`, `<>`, `!=`, `<`, `<=`, `>`, `>=` (either way round), `[NOT] LIKE` (with or without ESCAPE),
/// `REGEXP` and `RLIKE`, `REGEXP_LIKE(…)` with no flags or `'i'`, `[NOT] IN (…)`, `[NOT] BETWEEN … AND …`, `IS [NOT] NULL`,
/// `IS TRUE`, `IS FALSE`, `JSON_CONTAINS(column, document)` and `JSON_CONTAINS_PATH(column, 'one', '$.key')`. LIKE
/// patterns of the form `'%x%'`, `'x%'` and `'%x'`, with the escape character (ESCAPE’s, else a backslash unless the
/// session has `NO_BACKSLASH_ESCAPES`) before a `%` or `_` that’s meant as itself, are contains, starts with and ends
/// with, and so are LIKE `CONCAT('%', …, '%')` and its halves. A value is a literal (a string with or without `N` or a
/// character set, a number, `0x…`, `X'…'`, `b'…'`, `0b…`, `CAST('…' AS JSON)`, a number cast as the writer casts one a
/// FLOAT shows, `CAST(1.1 AS FLOAT)`) or else an expression, kept as written.
/// Anything else is a custom row holding its SQL as written.
struct MySQLConditionReader {
    /// The clause’s tokens.
    let list: MySQLBuilderTokens.List

    /// How the session reads quotes and backslashes.
    var mode: MySQLBuilderTokens.Mode { list.source.mode }

    // MARK: Conditions

    /// The builder rows a WHERE clause reads as (its WHERE taken off when it was typed), in a root group.
    static func root(from whereClause: String, mode: MySQLBuilderTokens.Mode) -> RelationalConditionGroup {
        let text = MySQLTableQuerySQL.clauseText(whereClause, dropping: ["where"], mode: mode)
        let reader = MySQLConditionReader(list: MySQLBuilderTokens.List(text, mode: mode))
        guard reader.list.count > 0 else { return RelationalConditionGroup() }
        switch reader.orChain(0..<reader.list.count) {
        case .chain(let match, let items): return RelationalConditionGroup(match: match, items: items)
        case .item(let item): return RelationalConditionGroup(match: .all, items: [item])
        }
    }

    /// Items joined by AND (all) or OR (any) without parentheses of their own, or one item.
    private enum Node {
        case chain(RelationalConditionGroup.Match, [RelationalConditionItem])
        case item(RelationalConditionItem)
    }

    private func orChain(_ range: Range<Int>) -> Node {
        let parts = split(range, at: ["or", "||"])
        guard parts.count > 1 else { return andChain(parts.first ?? range) }
        return .chain(.any, parts.map { part in
            switch andChain(part) {
            case .chain(let match, let items): .group(RelationalConditionGroup(match: match, items: items))
            case .item(let item): item
            }
        })
    }

    private func andChain(_ range: Range<Int>) -> Node {
        let parts = split(range, at: ["and", "&&"])
        guard parts.count > 1 else { return .item(unary(parts.first ?? range)) }
        return .chain(.all, parts.map(unary))
    }

    /// NOT … (or `!` …), a group in parentheses, or a condition.
    private func unary(_ range: Range<Int>) -> RelationalConditionItem {
        if list.isWord(range.lowerBound, "not") || list.isMark(range.lowerBound, "!"), range.count > 1, !hasTopLevel(["xor"], in: range) {
            let rest = (range.lowerBound + 1)..<range.upperBound
            if isParenthesized(rest) {
                switch orChain((rest.lowerBound + 1)..<(rest.upperBound - 1)) {
                case .chain(.any, let items): return .group(RelationalConditionGroup(match: .none, items: items))
                case .chain(let match, let items):
                    return .group(RelationalConditionGroup(match: .none, items: [.group(RelationalConditionGroup(match: match, items: items))]))
                case .item(let item): return .group(RelationalConditionGroup(match: .none, items: [item]))
                }
            }
            return .group(RelationalConditionGroup(match: .none, items: [unary(rest)]))
        }
        if isParenthesized(range) {
            switch orChain((range.lowerBound + 1)..<(range.upperBound - 1)) {
            case .chain(let match, let items): return .group(RelationalConditionGroup(match: match, items: items))
            case .item(let item): return .group(RelationalConditionGroup(match: .all, items: [item]))
            }
        }
        return .condition(condition(range) ?? RelationalCondition(op: .custom, values: [list.text(range)]))
    }

    private func isParenthesized(_ range: Range<Int>) -> Bool {
        range.count >= 2 && list.closing(range.lowerBound, limit: range.upperBound) == range.upperBound - 1
    }

    /// Whether one of the words is at the top level of the range (outside parentheses and CASE … END).
    private func hasTopLevel(_ words: Set<String>, in range: Range<Int>) -> Bool {
        split(range, at: words).count > 1
    }

    /// The range split at the words (or `&&`/`||`) in `separators` outside parentheses and CASE … END, skipping BETWEEN’s
    /// AND.
    private func split(_ range: Range<Int>, at separators: Set<String>) -> [Range<Int>] {
        var parts: [Range<Int>] = []
        var start = range.lowerBound
        var depth = 0
        var cases = 0
        var betweens = 0
        for position in range {
            if list.isMark(position, "(") { depth += 1 }
            if list.isMark(position, ")") { depth -= 1 }
            guard depth == 0 else { continue }
            let separator: String?
            if let word = list.word(position) {
                switch word {
                case "case":
                    cases += 1
                    continue
                case "end":
                    cases = max(cases - 1, 0)
                    continue
                case "between" where cases == 0:
                    betweens += 1
                    continue
                case "and" where cases == 0 && betweens > 0:
                    betweens -= 1
                    continue
                default:
                    separator = word
                }
            } else if list.isMark(position, "&&") {
                separator = "&&"
            } else if list.isMark(position, "||") {
                separator = "||"
            } else {
                separator = nil
            }
            if cases == 0, let separator, separators.contains(separator) {
                if position > start { parts.append(start..<position) }
                start = position + 1
            }
        }
        if start < range.upperBound { parts.append(start..<range.upperBound) }
        return parts
    }

    /// Whether SQL holds an AND, OR or XOR outside parentheses, so it needs them to sit among other conditions.
    static func hasTopLevelBoolean(_ sql: String, mode: MySQLBuilderTokens.Mode) -> Bool {
        let reader = MySQLConditionReader(list: MySQLBuilderTokens.List(sql, mode: mode))
        return reader.split(0..<reader.list.count, at: ["and", "or", "xor", "&&", "||"]).count > 1
    }

    // MARK: One condition

    private func condition(_ range: Range<Int>) -> RelationalCondition? {
        guard !hasTopLevel(["xor"], in: range) else { return nil }
        if let function = functionCondition(range) { return function }
        if let column = column(at: range.lowerBound, end: range.upperBound) {
            return condition(column, end: range.upperBound)
        }
        // A value compared with a column: `5 < total` is `total > 5`.
        guard let operatorPosition = (range.lowerBound..<range.upperBound).first(where: { comparison(at: $0) != nil }),
              let value = value(range.lowerBound..<operatorPosition), !value.isExpression,
              let column = column(at: operatorPosition + 1, end: range.upperBound), !column.isText, column.next == range.upperBound,
              let op = comparison(at: operatorPosition) else { return nil }
        return RelationalCondition(column: column.name, op: Self.swapped(op), values: [value.text])
    }

    /// A column, where it stands: its name, whether it’s read as text (only LIKE and REGEXP take that), and the position
    /// after it.
    private typealias Column = (name: String, isText: Bool, next: Int)

    /// A column at `position`: a name that isn’t a reserved word, not a function’s, a variable or a qualified one; or
    /// `LPAD(BIN(column), n, '0')`, `CONCAT('0x', HEX(column))` and `VECTOR_TO_STRING(column)`, as the writer reads a BIT,
    /// binary or vector column as text.
    private func column(at position: Int, end: Int) -> Column? {
        guard position < end, let token = list.token(position) else { return nil }
        if list.isWord(position, "vector_to_string"), list.isMark(position + 1, "("), let name = plainName(position + 2),
           list.isMark(position + 3, ")"), position + 3 < end {
            // VECTOR_TO_STRING ( column )
            return (name, true, position + 4)
        }
        if list.isWord(position, "lpad"), let close = list.closing(position + 1, limit: end) {
            // LPAD ( BIN ( column ) , n , '0' )
            let arguments = list.elements((position + 2)..<close)
            guard arguments.count == 3, arguments[0].count == 4, list.isWord(arguments[0].lowerBound, "bin"),
                  list.isMark(arguments[0].lowerBound + 1, "("), let name = plainName(arguments[0].lowerBound + 2),
                  list.isMark(arguments[0].lowerBound + 3, ")"), arguments[1].count == 1, list.token(arguments[1].lowerBound)?.kind == .number,
                  let pad = value(arguments[2]), !pad.isExpression, pad.text == "0" else { return nil }
            return (name, true, close + 1)
        }
        if list.isWord(position, "concat"), let close = list.closing(position + 1, limit: end) {
            // CONCAT ( '0x' , HEX ( column ) )
            let arguments = list.elements((position + 2)..<close)
            guard arguments.count == 2, let prefix = value(arguments[0]), !prefix.isExpression, prefix.text == "0x", arguments[1].count == 4,
                  list.isWord(arguments[1].lowerBound, "hex"), list.isMark(arguments[1].lowerBound + 1, "("),
                  let name = plainName(arguments[1].lowerBound + 2), list.isMark(arguments[1].lowerBound + 3, ")") else { return nil }
            return (name, true, close + 1)
        }
        guard token.kind == .word || token.kind == .quotedName, let name = plainName(position) else { return nil }
        return (name, false, position + 1)
    }

    /// The name at `position` when it’s a plain column reference: a bare word that isn’t reserved, or a closed quoted
    /// name, not followed by `(` (a function) or `.` (a qualified name), nor after a `.`.
    func plainName(_ position: Int) -> String? {
        guard let token = list.token(position), !list.isMark(position + 1, "("), !list.isMark(position + 1, "."),
              !list.isMark(position - 1, ".") else { return nil }
        switch token.kind {
        case .word:
            guard let word = list.word(position), !MySQLQueryText.reservedWords.contains(word) else { return nil }
            return list.source.name(token)
        case .quotedName:
            guard !token.isUnterminated else { return nil }
            return list.source.name(token)
        default:
            return nil
        }
    }

    private func condition(_ column: Column, end: Int) -> RelationalCondition? {
        let position = column.next
        func make(_ op: RelationalConditionOperator, _ values: [String] = [], expressions: Bool = false) -> RelationalCondition {
            RelationalCondition(column: column.name, op: op, values: values, valuesAreExpressions: expressions)
        }
        if !column.isText {
            switch Array(position..<end).map({ list.word($0) }) {
            case ["is", "null"]: return make(.isNull)
            case ["is", "not", "null"]: return make(.isNotNull)
            case ["is", "true"]: return make(.isTrue)
            case ["is", "false"]: return make(.isFalse)
            default: break
            }
        }
        var next = position
        let negated = list.isWord(next, "not")
        if negated { next += 1 }
        if list.isWord(next, "like") {
            return like(column.name, negated: negated, (next + 1)..<end)
        }
        if !negated, list.isWord(next, "regexp") || list.isWord(next, "rlike"), let pattern = value((next + 1)..<end) {
            return make(.matchesRegex, [pattern.text], expressions: pattern.isExpression)
        }
        if list.isWord(next, "in"), !column.isText, let close = list.closing(next + 1, limit: end) {
            guard close == end - 1, close > next + 2, !startsQuery(next + 2) else { return nil }
            guard let values = values(list.elements((next + 2)..<close)) else { return nil }
            return make(negated ? .notIn : .isIn, values.texts, expressions: values.areExpressions)
        }
        if list.isWord(next, "between"), !column.isText {
            let low = next + 1
            guard let and = firstAnd(low..<end), let values = values([low..<and, (and + 1)..<end]) else { return nil }
            return make(negated ? .notBetween : .between, values.texts, expressions: values.areExpressions)
        }
        guard !negated, !column.isText, let op = comparison(at: position), let value = value((position + 1)..<end) else { return nil }
        return make(op, [value.text], expressions: value.isExpression)
    }

    /// LIKE with a pattern, and perhaps ESCAPE: a pattern of the form `'%x%'`, `'x%'` or `'%x'` is contains, starts with
    /// or ends with, and so is `CONCAT('%', x, '%')` and its halves.
    private func like(_ column: String, negated: Bool, _ range: Range<Int>) -> RelationalCondition? {
        var patternRange = range
        var escape: Unicode.Scalar? = mode.backslashEscapes ? "\\" : nil
        var hasEscapeClause = false
        if let escapeWord = range.first(where: { list.isWord($0, "escape") && list.depth(from: range.lowerBound, to: $0) == 0 }) {
            guard let written = value((escapeWord + 1)..<range.upperBound), !written.isExpression, written.text.unicodeScalars.count <= 1 else { return nil }
            escape = written.text.unicodeScalars.first
            hasEscapeClause = true
            patternRange = range.lowerBound..<escapeWord
        }
        if !negated, !hasEscapeClause, let shape = concatShape(patternRange) {
            return RelationalCondition(column: column, op: shape.op, values: [shape.value], valuesAreExpressions: true)
        }
        guard let pattern = value(patternRange) else { return nil }
        if !negated, !pattern.isExpression, let shape = Self.likeShape(pattern.text, escape: escape) {
            return RelationalCondition(column: column, op: shape.op, values: [shape.value])
        }
        // A pattern with its own ESCAPE character can’t be a LIKE row, which writes none.
        guard !hasEscapeClause else { return nil }
        return RelationalCondition(column: column, op: negated ? .notLike : .like, values: [pattern.text], valuesAreExpressions: pattern.isExpression)
    }

    /// `CONCAT('%', x, '%')`, `CONCAT(x, '%')` or `CONCAT('%', x)`, with `x` an expression: contains, starts with or ends
    /// with it.
    private func concatShape(_ range: Range<Int>) -> (op: RelationalConditionOperator, value: String)? {
        guard list.isWord(range.lowerBound, "concat"), let close = list.closing(range.lowerBound + 1, limit: range.upperBound),
              close == range.upperBound - 1 else { return nil }
        let arguments = list.elements((range.lowerBound + 2)..<close)
        func isPercent(_ argument: Range<Int>) -> Bool {
            guard let value = value(argument) else { return false }
            return !value.isExpression && value.text == "%"
        }
        switch arguments.count {
        case 3 where isPercent(arguments[0]) && isPercent(arguments[2]) && !isPercent(arguments[1]): return (.contains, list.text(arguments[1]))
        case 2 where isPercent(arguments[1]) && !isPercent(arguments[0]): return (.startsWith, list.text(arguments[0]))
        case 2 where isPercent(arguments[0]) && !isPercent(arguments[1]): return (.endsWith, list.text(arguments[1]))
        default: return nil
        }
    }

    /// The text a LIKE pattern matches when it’s that text with `%` before it, after it or both, and no other wildcard:
    /// `%50!%%` with `!` as its escape character contains "50%". The escape character makes the one after it itself. Each is
    /// a character of its own, as MySQL reads them, whatever combining mark follows it.
    static func likeShape(_ pattern: String, escape: Unicode.Scalar?) -> (op: RelationalConditionOperator, value: String)? {
        var scalars: [(scalar: Unicode.Scalar, isWildcard: Bool)] = []
        var rest = Array(pattern.unicodeScalars)[...]
        while let scalar = rest.popFirst() {
            if let escape, scalar == escape {
                guard let escaped = rest.popFirst() else { return nil }
                scalars.append((escaped, false))
            } else {
                scalars.append((scalar, scalar == "%" || scalar == "_"))
            }
        }
        guard scalars.count >= 2 else { return nil }
        let starts = scalars.first.map { $0.scalar == "%" && $0.isWildcard } ?? false
        let ends = scalars.last.map { $0.scalar == "%" && $0.isWildcard } ?? false
        let middle = scalars.dropFirst(starts ? 1 : 0).dropLast(ends ? 1 : 0)
        guard starts || ends, !middle.contains(where: \.isWildcard) else { return nil }
        let text = String(String.UnicodeScalarView(middle.map(\.scalar)))
        switch (starts, ends) {
        case (true, true): return (.contains, text)
        case (false, true): return text.isEmpty ? nil : (.startsWith, text)
        case (true, false): return text.isEmpty ? nil : (.endsWith, text)
        default: return nil
        }
    }

    /// `REGEXP_LIKE(column, pattern[, 'i'])`, `JSON_CONTAINS(column, document)` and
    /// `JSON_CONTAINS_PATH(column, 'one', '$.key')`.
    private func functionCondition(_ range: Range<Int>) -> RelationalCondition? {
        guard let close = list.closing(range.lowerBound + 1, limit: range.upperBound), close == range.upperBound - 1 else { return nil }
        let arguments = list.elements((range.lowerBound + 2)..<close)
        if list.isWord(range.lowerBound, "regexp_like") {
            guard (2...3).contains(arguments.count), let column = column(at: arguments[0].lowerBound, end: arguments[0].upperBound),
                  column.next == arguments[0].upperBound, let pattern = value(arguments[1]) else { return nil }
            var op = RelationalConditionOperator.matchesRegex
            if arguments.count == 3 {
                guard let flags = value(arguments[2]), !flags.isExpression, flags.text == "i" else { return nil }
                op = .matchesRegexIgnoringCase
            }
            return RelationalCondition(column: column.name, op: op, values: [pattern.text], valuesAreExpressions: pattern.isExpression)
        }
        if list.isWord(range.lowerBound, "json_contains") {
            guard arguments.count == 2, arguments[0].count == 1, let name = plainName(arguments[0].lowerBound), let document = value(arguments[1])
            else { return nil }
            return RelationalCondition(column: name, op: .containsValue, values: [document.text], valuesAreExpressions: document.isExpression)
        }
        if list.isWord(range.lowerBound, "json_contains_path") {
            guard arguments.count == 3, arguments[0].count == 1, let name = plainName(arguments[0].lowerBound), let which = value(arguments[1]),
                  !which.isExpression, which.text.lowercased() == "one", let path = value(arguments[2]) else { return nil }
            if path.isExpression { return RelationalCondition(column: name, op: .hasKey, values: [path.text], valuesAreExpressions: true) }
            guard let key = Self.key(inJSONPath: path.text) else { return nil }
            return RelationalCondition(column: name, op: .hasKey, values: [key])
        }
        return nil
    }

    /// The key a JSON path names when it names one key at the top: `$.name`, `$."first name"` (with JSON’s escapes); nil
    /// otherwise.
    static func key(inJSONPath path: String) -> String? {
        var rest = Array(path.trimmingCharacters(in: .whitespaces).unicodeScalars)[...]
        guard rest.popFirst() == "$", rest.popFirst() == "." else { return nil }
        guard rest.first == "\"" else {
            guard !rest.isEmpty, !rest.contains(where: { [".", "[", " ", "\"", "*"].contains($0) }) else { return nil }
            return String(String.UnicodeScalarView(rest))
        }
        // The quoted key is a JSON string, up to its closing quote, which ends the path.
        rest.removeFirst()
        var isEscaped = false
        guard let close = rest.firstIndex(where: { scalar in
            defer { isEscaped = scalar == "\\" && !isEscaped }
            return scalar == "\"" && !isEscaped
        }), close == rest.endIndex - 1 else { return nil }
        let written = "\"" + String(String.UnicodeScalarView(rest[..<close])) + "\""
        guard case .string(let key)? = try? RelationalJSONParser.parse(written) else { return nil }
        return key
    }

    // MARK: Values

    /// A literal’s text (a string with its quotes and escapes resolved, a number, `0x…` for bytes, the digits of a bit
    /// literal, the JSON of `CAST('…' AS JSON)`, the vector of `STRING_TO_VECTOR('[…]')`, the number of a
    /// `CAST(1.1 AS FLOAT)` the writer writes), or else an expression’s SQL as written.
    func value(_ range: Range<Int>) -> (text: String, isExpression: Bool)? {
        guard !range.isEmpty, let first = list.token(range.lowerBound) else { return nil }
        if range.count == 1 {
            let text = list.source.text(of: first)
            switch first.kind {
            case .string:
                if let literal = list.source.stringValue(first) { return (literal, false) }
            case .number:
                return (text, false)
            case .bytes:
                if !first.isUnterminated, let literal = Self.bytesText(text) { return (literal, false) }
            default:
                break
            }
        }
        // A character set’s introducer before a hex literal: `_utf8mb4 X'616263'`.
        if range.count == 2, first.kind == .word, list.source.text(of: first).hasPrefix("_"), let second = list.token(range.lowerBound + 1) {
            if second.kind == .string, let literal = list.source.stringValue(second) { return (literal, false) }
            if second.kind == .bytes, !second.isUnterminated, let digits = MySQLQueryText.hexDigits(ofBinary: Self.bytesText(list.source.text(of: second)) ?? ""),
               let text = Self.utf8Text(ofHex: digits) {
                return (text, false)
            }
        }
        if range.count == 2, list.isMark(range.lowerBound, "-") || list.isMark(range.lowerBound, "+"),
           let number = list.token(range.lowerBound + 1), number.kind == .number, number.range.location == first.end {
            return (list.source.text(of: first) + list.source.text(of: number), false)
        }
        // STRING_TO_VECTOR ( '[…]' )
        if range.count == 4, list.isWord(range.lowerBound, "string_to_vector"), list.isMark(range.lowerBound + 1, "("),
           list.isMark(range.lowerBound + 3, ")"), let string = list.token(range.lowerBound + 2), string.kind == .string,
           let literal = list.source.stringValue(string) {
            return (literal, false)
        }
        // CAST ( 1.1 AS FLOAT ), with or without a sign.
        if range.count == 6 || range.count == 7, list.isWord(range.lowerBound, "cast"), list.isMark(range.lowerBound + 1, "("),
           list.isWord(range.upperBound - 3, "as"), list.isWord(range.upperBound - 2, "float"), list.isMark(range.upperBound - 1, ")"),
           let number = value((range.lowerBound + 2)..<(range.upperBound - 3)), !number.isExpression, MySQLQueryText.isNumber(number.text),
           MySQLNumberText.floatOperand(number.text) != number.text {
            return number
        }
        // CAST ( 'json' AS JSON )
        if range.count == 6, list.isWord(range.lowerBound, "cast"), list.isMark(range.lowerBound + 1, "("), list.isWord(range.lowerBound + 3, "as"),
           list.isWord(range.lowerBound + 4, "json"), list.isMark(range.lowerBound + 5, ")"), let string = list.token(range.lowerBound + 2),
           let literal = list.source.stringValue(string) {
            return (literal, false)
        }
        return (list.text(range), true)
    }

    /// Values that are all literals, or else all expressions as written.
    private func values(_ ranges: [Range<Int>]) -> (texts: [String], areExpressions: Bool)? {
        let values = ranges.map(value)
        guard values.allSatisfy({ $0 != nil }) else { return nil }
        if values.allSatisfy({ $0?.isExpression == false }) { return (values.map { $0!.text }, false) }
        return (ranges.map(list.text), true)
    }

    /// A hex or bit literal’s canonical text: `0x0A0B` for `0x0A0B` and `X'0a0b'`, the digits for `b'0101'` and `0b0101`.
    static func bytesText(_ written: String) -> String? {
        let lower = written.lowercased()
        if lower.hasPrefix("x'"), lower.hasSuffix("'"), written.count >= 3 { return "0x" + written.dropFirst(2).dropLast().uppercased() }
        if lower.hasPrefix("0x") { return "0x" + written.dropFirst(2).uppercased() }
        return MySQLQueryText.bitDigits(written)
    }

    /// The text hex digits spell in UTF-8; nil when they aren’t whole bytes of valid UTF-8.
    static func utf8Text(ofHex digits: String) -> String? {
        guard digits.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    // MARK: Helpers

    private func comparison(at position: Int) -> RelationalConditionOperator? {
        guard let token = list.token(position), token.kind == .operator else { return nil }
        switch list.source.text(of: token) {
        case "=": return .equals
        case "<>", "!=": return .notEquals
        case "<": return .less
        case "<=": return .lessOrEqual
        case ">": return .greater
        case ">=": return .greaterOrEqual
        default: return nil
        }
    }

    private static func swapped(_ op: RelationalConditionOperator) -> RelationalConditionOperator {
        switch op {
        case .less: .greater
        case .lessOrEqual: .greaterOrEqual
        case .greater: .less
        case .greaterOrEqual: .lessOrEqual
        default: op
        }
    }

    private func startsQuery(_ position: Int) -> Bool {
        guard let word = list.word(position) else { return false }
        return ["select", "with", "values", "table"].contains(word)
    }

    /// The first AND outside parentheses and CASE … END: the one that ends BETWEEN’s low bound.
    private func firstAnd(_ range: Range<Int>) -> Int? {
        var depth = 0
        var cases = 0
        for position in range {
            if list.isMark(position, "(") { depth += 1 }
            if list.isMark(position, ")") { depth -= 1 }
            guard depth == 0, let word = list.word(position) else { continue }
            if word == "case" { cases += 1 }
            if word == "end" { cases = max(cases - 1, 0) }
            if word == "and", cases == 0 { return position }
        }
        return nil
    }

    // MARK: Sorting

    /// The sort columns an ORDER BY list reads as (its ORDER BY taken off when it was typed).
    static func sort(from orderBy: String, mode: MySQLBuilderTokens.Mode) -> [RelationalSortColumn] {
        let list = MySQLBuilderTokens.List(MySQLTableQuerySQL.clauseText(orderBy, dropping: ["order", "by"], mode: mode), mode: mode)
        let reader = MySQLConditionReader(list: list)
        guard list.count > 0 else { return [] }
        var sort: [RelationalSortColumn] = []
        var pendingNulls: (column: String, nullsFirst: Bool)?
        for range in list.elements(0..<list.count) where !range.isEmpty {
            var end = range.upperBound
            var ascending = true
            if end - range.lowerBound >= 2, list.isWord(end - 1, "desc") || list.isWord(end - 1, "asc") {
                ascending = list.isWord(end - 1, "asc")
                end -= 1
            }
            let item = range.lowerBound..<end
            if let nulls = reader.nullsKey(item) {
                // A `column IS NULL` key belongs to the column sorted right after it.
                pendingNulls = (nulls.column, ascending ? nulls.nullsFirst : !nulls.nullsFirst)
                sort.append(RelationalSortColumn(column: list.text(item), ascending: ascending, isExpression: true))
                continue
            }
            if item.count == 1, let name = reader.plainName(item.lowerBound) {
                if let pending = pendingNulls, pending.column == name, let last = sort.last, last.isExpression {
                    sort.removeLast()
                    sort.append(RelationalSortColumn(column: name, ascending: ascending, nullsFirst: pending.nullsFirst))
                } else {
                    sort.append(RelationalSortColumn(column: name, ascending: ascending))
                }
            } else {
                sort.append(RelationalSortColumn(column: list.text(item), ascending: ascending, isExpression: true))
            }
            pendingNulls = nil
        }
        return sort
    }

    /// `column IS NULL`, `ISNULL(column)` or `CASE WHEN column IS NULL THEN a ELSE b END` with numbers `a` and `b`: the
    /// column, and whether it puts NULLs first when sorted up.
    private func nullsKey(_ range: Range<Int>) -> (column: String, nullsFirst: Bool)? {
        let start = range.lowerBound
        if range.count == 3, let name = plainName(start), list.isWord(start + 1, "is"), list.isWord(start + 2, "null") { return (name, false) }
        if range.count == 4, list.isWord(start + 1, "is"), list.isWord(start + 2, "not"), list.isWord(start + 3, "null"), let name = plainName(start) {
            return (name, true)
        }
        if range.count == 4, list.isWord(start, "isnull"), list.isMark(start + 1, "("), list.isMark(start + 3, ")"),
           let token = list.token(start + 2), token.kind == .word || token.kind == .quotedName, let name = list.source.name(token),
           !MySQLQueryText.reservedWords.contains(name.lowercased()) || token.kind == .quotedName {
            return (name, false)
        }
        guard range.count == 10, list.isWord(start, "case"), list.isWord(start + 1, "when"), let name = plainName(start + 2),
              list.isWord(start + 3, "is"), list.isWord(start + 4, "null"), list.isWord(start + 5, "then"), list.isWord(start + 7, "else"),
              list.isWord(start + 9, "end"), let then = list.token(start + 6), let otherwise = list.token(start + 8),
              then.kind == .number, otherwise.kind == .number,
              let thenValue = Double(list.source.text(of: then)), let elseValue = Double(list.source.text(of: otherwise)), thenValue != elseValue else { return nil }
        return (name, thenValue < elseValue)
    }
}

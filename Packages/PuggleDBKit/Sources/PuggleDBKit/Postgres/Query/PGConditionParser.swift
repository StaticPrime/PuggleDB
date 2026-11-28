import Foundation

/// Reads a WHERE condition into the builder's rows and an ORDER BY into its sort.
///
/// AND, OR and NOT nest as SQL nests them, AND before OR; parentheses make a group, NOT a "none" group. A condition
/// becomes a row when it's a column (bare or quoted, perhaps cast to text or jsonb where the builder writes such a
/// cast) compared with a value: `=`, `<>`, `!=`, `<`, `<=`, `>`, `>=` (either way round), `[NOT] LIKE`, `[NOT]
/// ILIKE` (and `~~`, `~~*`), `~`, `~*`, `[NOT] IN (…)`, `[NOT] BETWEEN … AND …`, `IS [NOT] NULL`, `IS TRUE`, `IS
/// FALSE`, `@>` and `?`. `LIKE '%x%'`, `'x%'` and `'%x'`, minding the backslash escapes, are contains, starts with and
/// ends with. A value is a literal (a string, a number, true or false) or else an expression, kept as written.
/// Anything else is a custom row holding its SQL as written.
struct PGConditionParser {
    let list: PGTokenList

    init(list: PGTokenList) {
        self.list = list
    }

    // MARK: Conditions

    static func root(from whereClause: String) -> PGConditionGroup {
        let text = PGTableQuerySQL.text(whereClause, dropping: ["where"])
        let parser = PGConditionParser(list: PGTokenList(PGSource(text)))
        guard parser.list.count > 0 else { return PGConditionGroup() }
        switch parser.orChain(0..<parser.list.count) {
        case .chain(let match, let items): return PGConditionGroup(match: match, items: items)
        case .item(let item): return PGConditionGroup(match: .all, items: [item])
        }
    }

    private enum Node {
        /// Items joined by AND (all) or OR (any), without parentheses of their own.
        case chain(PGConditionGroup.Match, [PGConditionItem])
        case item(PGConditionItem)
    }

    private func orChain(_ range: Range<Int>) -> Node {
        let parts = split(range, at: ["or"])
        guard parts.count > 1 else { return andChain(parts.first ?? range) }
        return .chain(.any, parts.map { part in
            switch andChain(part) {
            case .chain(let match, let items): .group(PGConditionGroup(match: match, items: items))
            case .item(let item): item
            }
        })
    }

    private func andChain(_ range: Range<Int>) -> Node {
        let parts = split(range, at: ["and"])
        guard parts.count > 1 else { return .item(unary(parts.first ?? range)) }
        return .chain(.all, parts.map(unary))
    }

    /// NOT …, a parenthesized group, or a condition.
    private func unary(_ range: Range<Int>) -> PGConditionItem {
        if list.isWord(range.lowerBound, "not"), range.count > 1 {
            let rest = (range.lowerBound + 1)..<range.upperBound
            if isParenthesized(rest) {
                switch orChain((rest.lowerBound + 1)..<(rest.upperBound - 1)) {
                case .chain(.any, let items): return .group(PGConditionGroup(match: .none, items: items))
                case .chain(let match, let items): return .group(PGConditionGroup(match: .none, items: [.group(PGConditionGroup(match: match, items: items))]))
                case .item(let item): return .group(PGConditionGroup(match: .none, items: [item]))
                }
            }
            return .group(PGConditionGroup(match: .none, items: [unary(rest)]))
        }
        if isParenthesized(range) {
            switch orChain((range.lowerBound + 1)..<(range.upperBound - 1)) {
            case .chain(let match, let items): return .group(PGConditionGroup(match: match, items: items))
            case .item(let item): return .group(PGConditionGroup(match: .all, items: [item]))
            }
        }
        return .condition(condition(range) ?? PGCondition(op: .custom, values: [text(range)]))
    }

    private func isParenthesized(_ range: Range<Int>) -> Bool {
        range.count >= 2 && list.isMark(range.lowerBound, "(") && list.closing(range.lowerBound, limit: range.upperBound) == range.upperBound - 1
    }

    /// The range split at the words in `separators` outside parentheses, CASE … END, and the AND of BETWEEN.
    private func split(_ range: Range<Int>, at separators: Set<String>) -> [Range<Int>] {
        var parts: [Range<Int>] = []
        var start = range.lowerBound
        var depth = 0
        var cases = 0
        var betweens = 0
        for position in range {
            if list.isMark(position, "(") || list.isMark(position, "[") { depth += 1 }
            if list.isMark(position, ")") || list.isMark(position, "]") { depth -= 1 }
            guard depth == 0, let word = list.word(position) else { continue }
            switch word {
            case "case": cases += 1
            case "end": cases = max(cases - 1, 0)
            case "between" where cases == 0: betweens += 1
            case "and" where cases == 0 && betweens > 0: betweens -= 1
            default:
                if cases == 0, separators.contains(word) {
                    if position > start { parts.append(start..<position) }
                    start = position + 1
                }
            }
        }
        if start < range.upperBound { parts.append(start..<range.upperBound) }
        return parts
    }

    /// Whether SQL holds an AND or OR outside parentheses, so it needs them to sit among other conditions.
    static func hasTopLevelBoolean(_ sql: String) -> Bool {
        let parser = PGConditionParser(list: PGTokenList(PGSource(sql)))
        return parser.split(0..<parser.list.count, at: ["and", "or"]).count > 1
    }

    // MARK: One condition

    private func condition(_ range: Range<Int>) -> PGCondition? {
        if let column = column(at: range.lowerBound, end: range.upperBound) {
            return condition(column, range.upperBound)
        }
        // A value compared with a column: `5 < total` is `total > 5`.
        guard let operatorPosition = (range.lowerBound..<range.upperBound).first(where: { isComparison($0) }),
              let value = value(range.lowerBound..<operatorPosition), !value.isExpression,
              let column = column(at: operatorPosition + 1, end: range.upperBound), column.cast == nil, column.next == range.upperBound,
              let op = comparison(at: operatorPosition) else { return nil }
        return PGCondition(column: column.name, op: Self.swapped(op), values: [value.text])
    }

    private typealias Column = (name: String, cast: String?, next: Int)

    /// A column at `position`: a name that isn't a reserved word, not a function's or a qualified one, perhaps cast
    /// to text or jsonb.
    private func column(at position: Int, end: Int) -> Column? {
        guard position < end, let token = list.token(position) else { return nil }
        let name: String
        switch token.kind {
        case .word:
            guard let word = list.word(position), !PostgresSQL.quotedKeywords.contains(word) else { return nil }
            name = word
        case .quotedIdentifier:
            guard list.source.text(of: token).hasPrefix("\""), !token.isUnterminated, let quoted = list.source.name(token) else { return nil }
            name = quoted
        default:
            return nil
        }
        guard !list.isMark(position + 1, "("), !list.isMark(position + 1, ".") else { return nil }
        if list.isMark(position + 1, "::"), let cast = list.word(position + 2), cast == "text" || cast == "jsonb", position + 3 <= end {
            return (name, cast, position + 3)
        }
        return (name, nil, position + 1)
    }

    private func condition(_ column: Column, _ end: Int) -> PGCondition? {
        let position = column.next
        let cast = column.cast
        func make(_ op: PGConditionOperator, _ values: [String] = [], expressions: Bool = false) -> PGCondition {
            PGCondition(column: column.name, op: op, values: values, valuesAreExpressions: expressions)
        }
        // IS [NOT] NULL, IS TRUE, IS FALSE, ISNULL, NOTNULL.
        if cast == nil {
            let rest = Array(position..<end).map { list.word($0) }
            switch rest {
            case ["is", "null"], ["isnull"]: return make(.isNull)
            case ["is", "not", "null"], ["notnull"]: return make(.isNotNull)
            case ["is", "true"]: return make(.isTrue)
            case ["is", "false"]: return make(.isFalse)
            default: break
            }
        }
        var next = position
        let negated = list.isWord(next, "not")
        if negated { next += 1 }
        if list.isWord(next, "like") || list.isWord(next, "ilike") {
            guard cast != "jsonb", let pattern = value((next + 1)..<end) else { return nil }
            return like(column.name, ignoringCase: list.isWord(next, "ilike"), negated: negated, pattern)
        }
        if list.isWord(next, "in"), list.isMark(next + 1, "("), cast == nil {
            let close = list.closing(next + 1, limit: end)
            guard close == end - 1, close > next + 2, !startsQuery(next + 2) else { return nil }
            let items = split(elements: (next + 2)..<close)
            guard let values = values(items) else { return nil }
            return make(negated ? .notIn : .isIn, values.texts, expressions: values.areExpressions)
        }
        if list.isWord(next, "between"), cast == nil {
            var low = next + 1
            if list.isWord(low, "asymmetric") { low += 1 }
            guard !list.isWord(low, "symmetric"), let and = firstAnd(low..<end), let values = values([low..<and, (and + 1)..<end]) else { return nil }
            return make(negated ? .notBetween : .between, values.texts, expressions: values.areExpressions)
        }
        guard !negated, let token = list.token(position), token.kind == .operator, let value = value((position + 1)..<end) else { return nil }
        switch list.source.text(of: token) {
        case "=", "<>", "!=", "<", "<=", ">", ">=":
            guard cast == nil, let op = comparison(at: position) else { return nil }
            return make(op, [value.text], expressions: value.isExpression)
        case "~~": return cast == "jsonb" ? nil : like(column.name, ignoringCase: false, negated: false, value)
        case "!~~": return cast == "jsonb" ? nil : like(column.name, ignoringCase: false, negated: true, value)
        case "~~*": return cast == "jsonb" ? nil : like(column.name, ignoringCase: true, negated: false, value)
        case "!~~*": return cast == "jsonb" ? nil : like(column.name, ignoringCase: true, negated: true, value)
        case "~": return cast == "jsonb" ? nil : make(.matchesRegex, [value.text], expressions: value.isExpression)
        case "~*": return cast == "jsonb" ? nil : make(.matchesRegexIgnoringCase, [value.text], expressions: value.isExpression)
        case "@>":
            guard cast != "text" else { return nil }
            let contained = containedValue((position + 1)..<end) ?? value
            return make(.containsValue, [contained.text], expressions: contained.isExpression)
        case "?":
            guard cast != "text" else { return nil }
            return make(.hasKey, [value.text], expressions: value.isExpression)
        default:
            return nil
        }
    }

    /// LIKE with a pattern: `'%x%'`, `'x%'` and `'%x'` are contains, starts with and ends with.
    private func like(_ column: String, ignoringCase: Bool, negated: Bool, _ pattern: (text: String, isExpression: Bool)) -> PGCondition {
        if !ignoringCase, !negated, !pattern.isExpression, let shape = Self.likeShape(pattern.text) {
            return PGCondition(column: column, op: shape.op, values: [shape.value])
        }
        let op: PGConditionOperator = switch (negated, ignoringCase) {
        case (false, false): .like
        case (true, false): .notLike
        case (false, true): .iLike
        case (true, true): .notILike
        }
        return PGCondition(column: column, op: op, values: [pattern.text], valuesAreExpressions: pattern.isExpression)
    }

    /// The text a LIKE pattern matches when it's that text with `%` before it, after it or both, and no other
    /// wildcard: `%50\%%` contains "50%".
    static func likeShape(_ pattern: String) -> (op: PGConditionOperator, value: String)? {
        var characters: [(Character, isWildcard: Bool)] = []
        var iterator = Array(pattern).makeIterator()
        while let character = iterator.next() {
            if character == "\\" {
                guard let escaped = iterator.next() else { return nil }
                characters.append((escaped, false))
            } else {
                characters.append((character, character == "%" || character == "_"))
            }
        }
        guard characters.count >= 2 else { return nil }
        let starts = characters.first.map { $0.0 == "%" && $0.isWildcard } ?? false
        let ends = characters.last.map { $0.0 == "%" && $0.isWildcard } ?? false
        let middle = characters.dropFirst(starts ? 1 : 0).dropLast(ends ? 1 : 0)
        guard starts || ends, !middle.contains(where: \.isWildcard) else { return nil }
        let text = String(middle.map(\.0))
        switch (starts, ends) {
        case (true, true): return (.contains, text)
        case (false, true): return text.isEmpty ? nil : (.startsWith, text)
        case (true, false): return text.isEmpty ? nil : (.endsWith, text)
        default: return nil
        }
    }

    /// `@>`'s value with the casts the builder writes taken off: `'{"a":1}'::jsonb`, `ARRAY['a']::character
    /// varying[]`, `'5'::integer`; several array elements as an array's text (`{a,b}`).
    private func containedValue(_ range: Range<Int>) -> (text: String, isExpression: Bool)? {
        var end = range.upperBound
        if let cast = (range.lowerBound..<range.upperBound).first(where: { list.isMark($0, "::") && depth(range.lowerBound, $0) == 0 }) {
            end = cast
        }
        let inner = range.lowerBound..<end
        if list.isWord(inner.lowerBound, "array"), list.isMark(inner.lowerBound + 1, "["),
           list.closing(inner.lowerBound + 1, limit: end) == end - 1 {
            let elements = split(elements: (inner.lowerBound + 2)..<(end - 1))
            guard !elements.isEmpty, let values = values(elements), !values.areExpressions else { return nil }
            if values.texts.count == 1 { return (values.texts[0], false) }
            return ("{" + values.texts.map(Self.arrayElement).joined(separator: ",") + "}", false)
        }
        guard let value = value(inner), !value.isExpression else { return nil }
        return value
    }

    /// An element of an array's text form, quoted when it must be.
    private static func arrayElement(_ text: String) -> String {
        let special = text.isEmpty || text.uppercased() == "NULL" || text.contains { "{},\"\\ \t\n".contains($0) }
        guard special else { return text }
        return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // MARK: Values

    /// A literal's text (a string with its quotes and escapes resolved, a number, true or false), or else an
    /// expression's SQL as written.
    func value(_ range: Range<Int>) -> (text: String, isExpression: Bool)? {
        guard !range.isEmpty, let first = list.token(range.lowerBound) else { return nil }
        if range.count == 1 {
            let text = list.source.text(of: first)
            switch first.kind {
            case .string:
                if let literal = Self.stringLiteral(text) { return (literal, false) }
            case .dollarString where !first.isUnterminated:
                let tag = text.dropFirst().prefix { $0 != "$" }.count + 2
                return (String(text.dropFirst(tag).dropLast(tag)), false)
            case .number:
                return (text, false)
            case .word:
                if let word = list.word(range.lowerBound), word == "true" || word == "false" { return (text, false) }
            default:
                break
            }
        }
        if range.count == 2, list.isMark(range.lowerBound, "-") || list.isMark(range.lowerBound, "+"),
           let number = list.token(range.lowerBound + 1), number.kind == .number, number.range.location == first.end {
            return (list.source.text(of: first) + list.source.text(of: number), false)
        }
        return (text(range), true)
    }

    /// Values that are all literals, or else all expressions as written.
    private func values(_ ranges: [Range<Int>]) -> (texts: [String], areExpressions: Bool)? {
        let values = ranges.map(value)
        guard values.allSatisfy({ $0 != nil }) else { return nil }
        if values.allSatisfy({ $0?.isExpression == false }) { return (values.map { $0!.text }, false) }
        return (ranges.map(text), true)
    }

    /// A string literal's text: '…' with '' resolved, N'…', E'…' with its backslash escapes; nil for the kinds kept
    /// as written (U&'…', B'…', X'…') and an unfinished one.
    static func stringLiteral(_ text: String) -> String? {
        var body = Substring(text)
        var escapes = false
        switch body.first {
        case "'": break
        case "N", "n": body = body.dropFirst()
        case "E", "e":
            body = body.dropFirst()
            escapes = true
        default: return nil
        }
        guard body.count >= 2, body.hasPrefix("'"), body.hasSuffix("'") else { return nil }
        body = body.dropFirst().dropLast()
        guard escapes else { return body.replacingOccurrences(of: "''", with: "'") }
        return unescaped(body)
    }

    /// An E'…' string's backslash escapes resolved: `\n`, `\t`, `\'`, `\\`, octal, `\x` hex and `\u` / `\U` Unicode.
    private static func unescaped(_ body: Substring) -> String {
        var result = ""
        var characters = Array(body)[...]
        func hex(_ count: Int) -> Character? {
            let digits = characters.prefix(count).prefix { $0.isHexDigit }
            guard !digits.isEmpty, let value = UInt32(String(digits), radix: 16), let scalar = Unicode.Scalar(value) else { return nil }
            characters = characters.dropFirst(digits.count)
            return Character(scalar)
        }
        while let character = characters.popFirst() {
            if character == "'", characters.first == "'" {
                characters.removeFirst()
                result.append("'")
                continue
            }
            guard character == "\\", let next = characters.popFirst() else {
                result.append(character)
                continue
            }
            switch next {
            case "b": result.append("\u{8}")
            case "f": result.append("\u{C}")
            case "n": result.append("\n")
            case "r": result.append("\r")
            case "t": result.append("\t")
            case "x": result.append(hex(2) ?? "x")
            case "u": result.append(hex(4) ?? "u")
            case "U": result.append(hex(8) ?? "U")
            case "0"..."7":
                var digits = String(next)
                while digits.count < 3, let digit = characters.first, ("0"..."7").contains(digit) {
                    digits.append(digit)
                    characters.removeFirst()
                }
                if let value = UInt32(digits, radix: 8), let scalar = Unicode.Scalar(value) { result.append(Character(scalar)) }
            default: result.append(next)
            }
        }
        return result
    }

    // MARK: Helpers

    /// The original text from the range's first token to its last.
    private func text(_ range: Range<Int>) -> String {
        guard let first = list.token(range.lowerBound), let last = list.token(range.upperBound - 1) else { return "" }
        return list.source.text(NSRange(location: first.range.location, length: last.end - first.range.location))
    }

    private func isComparison(_ position: Int) -> Bool { comparison(at: position) != nil }

    private func comparison(at position: Int) -> PGConditionOperator? {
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

    private static func swapped(_ op: PGConditionOperator) -> PGConditionOperator {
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

    /// The first AND outside parentheses and CASE … END: the one that ends BETWEEN's low bound.
    private func firstAnd(_ range: Range<Int>) -> Int? {
        var depth = 0
        var cases = 0
        for position in range {
            if list.isMark(position, "(") || list.isMark(position, "[") { depth += 1 }
            if list.isMark(position, ")") || list.isMark(position, "]") { depth -= 1 }
            guard depth == 0, let word = list.word(position) else { continue }
            if word == "case" { cases += 1 }
            if word == "end" { cases = max(cases - 1, 0) }
            if word == "and", cases == 0 { return position }
        }
        return nil
    }

    /// How deep in parentheses `position` is, counting from `start`.
    private func depth(_ start: Int, _ position: Int) -> Int {
        var depth = 0
        for index in start..<position {
            if list.isMark(index, "(") || list.isMark(index, "[") { depth += 1 }
            if list.isMark(index, ")") || list.isMark(index, "]") { depth -= 1 }
        }
        return depth
    }

    /// The comma-separated elements of a list (an IN list's, an ARRAY's), split outside parentheses.
    private func split(elements range: Range<Int>) -> [Range<Int>] {
        var elements: [Range<Int>] = []
        var start = range.lowerBound
        var depth = 0
        for position in range {
            if list.isMark(position, "(") || list.isMark(position, "[") { depth += 1 }
            if list.isMark(position, ")") || list.isMark(position, "]") { depth -= 1 }
            if depth == 0, list.isMark(position, ",") {
                elements.append(start..<position)
                start = position + 1
            }
        }
        elements.append(start..<range.upperBound)
        return elements
    }

    // MARK: Sorting

    static func sort(from orderBy: String) -> [PGSortColumn] {
        let text = PGTableQuerySQL.text(orderBy, dropping: ["order", "by"])
        let parser = PGConditionParser(list: PGTokenList(PGSource(text)))
        let list = parser.list
        guard list.count > 0 else { return [] }
        return parser.split(elements: 0..<list.count).compactMap { range -> PGSortColumn? in
            guard !range.isEmpty else { return nil }
            if (range.lowerBound..<range.upperBound).contains(where: { list.isWord($0, "using") && parser.depth(range.lowerBound, $0) == 0 }) {
                return PGSortColumn(column: parser.text(range), isExpression: true)
            }
            var end = range.upperBound
            var nullsFirst: Bool?
            if end - range.lowerBound >= 3, list.isWord(end - 2, "nulls"), list.isWord(end - 1, "first") || list.isWord(end - 1, "last") {
                nullsFirst = list.isWord(end - 1, "first")
                end -= 2
            }
            var ascending = true
            if end - range.lowerBound >= 2, list.isWord(end - 1, "desc") || list.isWord(end - 1, "asc") {
                ascending = list.isWord(end - 1, "asc")
                end -= 1
            }
            let item = range.lowerBound..<end
            if item.count == 1, let column = parser.column(at: item.lowerBound, end: end), column.cast == nil {
                return PGSortColumn(column: column.name, ascending: ascending, nullsFirst: nullsFirst)
            }
            return PGSortColumn(column: parser.text(item), ascending: ascending, nullsFirst: nullsFirst, isExpression: true)
        }
    }
}

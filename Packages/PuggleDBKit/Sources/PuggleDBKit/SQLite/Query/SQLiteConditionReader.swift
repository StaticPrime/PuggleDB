import Foundation

/// WHERE and ORDER BY text read back into the builder's rows and sort columns, so writing and reading give the same SQL.
///
/// AND and OR make groups (OR binding more loosely), parentheses a group of their own, and `NOT (…)` a none group. A
/// piece reads as a row when it's one the writer writes: a column (bare or quoted) compared with a value, LIKE (contains,
/// starts with and ends with when the pattern is `%` around plain text), IN, BETWEEN, IS [NOT] NULL, IS TRUE, IS FALSE,
/// or `json_type(column, '$."key"') IS NOT NULL`. Its values are values when the writer would write them back the same
/// way (`'Ann'`, `5`, `-1.5`), and the row's SQL as written otherwise (`'5'`, `X'00'`, `lower(x)`): a string that reads
/// as a number, a blob or true means what it says only as written. Anything else, and text with comments, is custom SQL.
struct SQLiteConditionReader {
    let source: SQLiteSource
    /// The text's tokens without its comments.
    let tokens: [SQLiteSource.Token]

    init(_ text: String) {
        source = SQLiteSource(text)
        tokens = source.codeTokens
    }

    /// The builder rows WHERE text reads as (a leading WHERE is left out).
    static func conditions(_ text: String) -> RelationalConditionGroup {
        let clause = SQLiteTableQuerySQL.clauseText(text, dropping: ["where"])
        let reader = SQLiteConditionReader(clause)
        guard !reader.tokens.isEmpty else { return RelationalConditionGroup() }
        let all = 0..<reader.tokens.count
        guard reader.isPlain, reader.pieces(all, at: "or").allSatisfy({ !reader.pieces($0, at: "and").contains(where: \.isEmpty) }) else {
            return RelationalConditionGroup(items: [.condition(RelationalCondition(op: .custom, values: [clause]))])
        }
        return reader.group(all)
    }

    /// The sort columns ORDER BY text reads as (a leading ORDER BY is left out): a column with ASC or DESC and NULLS
    /// FIRST or LAST, or an expression as written.
    static func sort(_ text: String) -> [RelationalSortColumn] {
        let clause = SQLiteTableQuerySQL.clauseText(text, dropping: ["order", "by"])
        let reader = SQLiteConditionReader(clause)
        guard !reader.tokens.isEmpty else { return [] }
        guard reader.isPlain else { return [RelationalSortColumn(column: clause, isExpression: true)] }
        return reader.pieces(0..<reader.tokens.count, at: ",").compactMap { piece in
            guard !piece.isEmpty else { return nil }
            var end = piece.upperBound
            var nullsFirst: Bool?
            if end - piece.lowerBound >= 3, reader.isWord(end - 2, "nulls"), reader.isWord(end - 1, "first") || reader.isWord(end - 1, "last") {
                nullsFirst = reader.isWord(end - 1, "first")
                end -= 2
            }
            var ascending = true
            if end - piece.lowerBound >= 2, reader.isWord(end - 1, "asc") || reader.isWord(end - 1, "desc") {
                ascending = reader.isWord(end - 1, "asc")
                end -= 1
            }
            let body = piece.lowerBound..<end
            if body.count == 1, let name = reader.name(at: body.lowerBound) {
                return RelationalSortColumn(column: name, ascending: ascending, nullsFirst: nullsFirst)
            }
            return RelationalSortColumn(column: reader.text(body), ascending: ascending, nullsFirst: nullsFirst, isExpression: true)
        }
    }

    /// Whether the text has an AND or OR outside parentheses (not a BETWEEN's AND).
    var hasTopLevelBoolean: Bool {
        let all = 0..<tokens.count
        return pieces(all, at: "or").count > 1 || pieces(all, at: "and").count > 1
    }

    /// Text without comments and quotes or comments left open, which is read token by token.
    private var isPlain: Bool {
        !source.tokens.contains { $0.kind == .comment || $0.isUnterminated }
    }

    // MARK: Tokens

    /// The text from the first token of `range` to the end of its last.
    func text(_ range: Range<Int>) -> String {
        guard let first = range.first else { return "" }
        let start = tokens[first].location
        return source.text(NSRange(location: start, length: tokens[range.upperBound - 1].end - start))
    }

    func isWord(_ index: Int, _ word: String) -> Bool {
        tokens.indices.contains(index) && source.isWord(tokens[index], word)
    }

    func isMark(_ index: Int, _ mark: String) -> Bool {
        tokens.indices.contains(index) && source.isMark(tokens[index], mark)
    }

    /// The column a token names: a bare word that isn't a function's or a table's, or a quoted name; nil otherwise.
    func name(at index: Int) -> String? {
        guard tokens.indices.contains(index), !isMark(index + 1, "("), !isMark(index + 1, ".") else { return nil }
        let token = tokens[index]
        switch token.kind {
        case .quoted: return source.name(token)
        case .word:
            let notNames: Set<String> = ["not", "case", "exists", "null", "true", "false", "select", "with", "cast", "raise",
                                         "current_date", "current_time", "current_timestamp"]
            return source.word(token).map(notNames.contains) == true ? nil : source.text(of: token)
        default: return nil
        }
    }

    /// The pieces of `range` between its top-level `separator`s (a word, or "," for commas): outside parentheses and
    /// CASE … END, and for AND not the one a BETWEEN takes.
    func pieces(_ range: Range<Int>, at separator: String) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = range.lowerBound
        var depth = 0
        var cases = 0
        var betweens = 0
        for index in range {
            let token = tokens[index]
            if source.isMark(token, "(") {
                depth += 1
            } else if source.isMark(token, ")") {
                depth -= 1
            } else if depth == 0, let word = source.word(token) {
                if word == "case" {
                    cases += 1
                } else if word == "end", cases > 0 {
                    cases -= 1
                } else if cases == 0 {
                    if word == "between" {
                        betweens += 1
                    } else if word == "and", betweens > 0 {
                        betweens -= 1
                    } else if word == separator {
                        result.append(start..<index)
                        start = index + 1
                    }
                }
            } else if depth == 0, cases == 0, separator == ",", source.isMark(token, ",") {
                result.append(start..<index)
                start = index + 1
            }
        }
        result.append(start..<range.upperBound)
        return result
    }

    /// Whether `range` is one parenthesized group.
    func isWrapped(_ range: Range<Int>) -> Bool {
        guard range.count >= 2, isMark(range.lowerBound, "("), isMark(range.upperBound - 1, ")") else { return false }
        var depth = 0
        for index in range {
            if isMark(index, "(") { depth += 1 } else if isMark(index, ")") { depth -= 1 }
            if depth == 0 { return index == range.upperBound - 1 }
        }
        return false
    }

    // MARK: Groups

    /// An OR list as an any group, or an AND list as an all group.
    private func group(_ range: Range<Int>) -> RelationalConditionGroup {
        let ors = pieces(range, at: "or")
        if ors.count > 1 { return RelationalConditionGroup(match: .any, items: ors.map(conjunction)) }
        return RelationalConditionGroup(match: .all, items: pieces(range, at: "and").map(item))
    }

    /// One piece of an OR list: an AND list as an all group, or an item.
    private func conjunction(_ range: Range<Int>) -> RelationalConditionItem {
        let ands = pieces(range, at: "and")
        return ands.count > 1 ? .group(RelationalConditionGroup(match: .all, items: ands.map(item))) : item(range)
    }

    /// A parenthesized group, `NOT (…)` as a none group, a row, or custom SQL.
    private func item(_ range: Range<Int>) -> RelationalConditionItem {
        if isWrapped(range) {
            let inner = range.lowerBound + 1..<range.upperBound - 1
            if !hasEmptyPiece(inner) { return .group(group(inner)) }
        }
        if isWord(range.lowerBound, "not"), isWrapped(range.lowerBound + 1..<range.upperBound) {
            let negated = range.lowerBound + 2..<range.upperBound - 1
            if !hasEmptyPiece(negated) {
                return .group(RelationalConditionGroup(match: .none, items: pieces(negated, at: "or").map(conjunction)))
            }
        }
        return .condition(condition(range) ?? RelationalCondition(op: .custom, values: [text(range)]))
    }

    private func hasEmptyPiece(_ range: Range<Int>) -> Bool {
        range.isEmpty || pieces(range, at: "or").contains { $0.isEmpty || pieces($0, at: "and").contains(where: \.isEmpty) }
    }

    // MARK: Rows

    /// The row a piece reads as, when it's one the writer writes.
    private func condition(_ range: Range<Int>) -> RelationalCondition? {
        if let key = hasKey(range) { return key }
        let start = range.lowerBound
        let end = range.upperBound
        guard range.count >= 2, let column = name(at: start) else { return nil }
        let count = range.count
        func word(_ offset: Int) -> String? { offset < count ? source.word(tokens[start + offset]) : nil }
        let symbol = tokens[start + 1].kind == .operator ? source.text(of: tokens[start + 1]) : nil
        let comparisons: [String: RelationalConditionOperator] = ["=": .equals, "==": .equals, "<>": .notEquals, "!=": .notEquals, "<": .less,
                                                                  "<=": .lessOrEqual, ">": .greater, ">=": .greaterOrEqual]
        if let symbol, let op = comparisons[symbol], count > 2 { return valued(column, op, [start + 2..<end]) }
        switch (count, word(1), word(2), word(3)) {
        case (2, "isnull", _, _): return RelationalCondition(column: column, op: .isNull)
        case (2, "notnull", _, _), (3, "not", "null", _), (4, "is", "not", "null"): return RelationalCondition(column: column, op: .isNotNull)
        case (3, "is", "null", _): return RelationalCondition(column: column, op: .isNull)
        case (3, "is", "true", _): return RelationalCondition(column: column, op: .isTrue)
        case (3, "is", "false", _): return RelationalCondition(column: column, op: .isFalse)
        default: break
        }
        let negated = word(1) == "not"
        let at = start + (negated ? 2 : 1)
        switch word(negated ? 2 : 1) {
        case "like": return like(column, negated: negated, at + 1..<end)
        case "in":
            guard isWrapped(at + 1..<end), !isWord(at + 2, "select"), !isWord(at + 2, "with"), !isWord(at + 2, "values") else { return nil }
            let items = pieces(at + 2..<end - 1, at: ",")
            guard !items.contains(where: \.isEmpty) else { return nil }
            return valued(column, negated ? .notIn : .isIn, items)
        case "between":
            let bounds = pieces(at + 1..<end, at: "and")
            guard bounds.count == 2, !bounds.contains(where: \.isEmpty) else { return nil }
            return valued(column, negated ? .notBetween : .between, bounds)
        default: return nil
        }
    }

    /// LIKE and NOT LIKE: contains, starts with and ends with when the pattern is plain text with `%` around it (escaped
    /// with `ESCAPE '\'`, or holding nothing to escape), or a value with `'%' ||` around it; LIKE with the pattern
    /// otherwise.
    private func like(_ column: String, negated: Bool, _ range: Range<Int>) -> RelationalCondition? {
        let parts = pieces(range, at: "escape")
        guard !range.isEmpty, parts.count <= 2, !parts.contains(where: \.isEmpty) else { return nil }
        let pattern = parts[0]
        let escapes = parts.count == 2
        if escapes {
            guard !negated, parts[1].count == 1, tokens[parts[1].lowerBound].kind == .string, SQLiteSource.unquoted(text(parts[1])) == "\\",
                  pattern.count == 1, tokens[pattern.lowerBound].kind == .string else { return nil }
        }
        if pattern.count == 1, tokens[pattern.lowerBound].kind == .string {
            let written = SQLiteSource.unquoted(text(pattern))
            if !negated, let plain = Self.plainPattern(written, escaped: escapes) { return RelationalCondition(column: column, op: plain.0, values: [plain.1]) }
            guard !escapes else { return nil }
            return RelationalCondition(column: column, op: negated ? .notLike : .like, values: [written])
        }
        if !negated {
            let before = isPercent(pattern.lowerBound) && isMark(pattern.lowerBound + 1, "||")
            let after = isPercent(pattern.upperBound - 1) && isMark(pattern.upperBound - 2, "||")
            let body = pattern.lowerBound + (before ? 2 : 0)..<pattern.upperBound - (after ? 2 : 0)
            if before || after, !body.isEmpty {
                let op: RelationalConditionOperator = before && after ? .contains : before ? .endsWith : .startsWith
                return RelationalCondition(column: column, op: op, values: [text(body)], valuesAreExpressions: true)
            }
        }
        return RelationalCondition(column: column, op: negated ? .notLike : .like, values: [text(pattern)], valuesAreExpressions: true)
    }

    private func isPercent(_ index: Int) -> Bool {
        tokens.indices.contains(index) && tokens[index].kind == .string && source.text(of: tokens[index]) == "'%'"
    }

    /// Contains (`%x%`), starts with (`x%`) or ends with (`%x`) and the text matched, for a pattern of plain text with `%`
    /// at one end or both. Escaped (`\` before `%`, `_` and `\`) when `escaped`; otherwise the text has none of them.
    static func plainPattern(_ pattern: String, escaped: Bool) -> (RelationalConditionOperator, String)? {
        var characters: [(character: Character, isLiteral: Bool)] = []
        var iterator = pattern.makeIterator()
        while let character = iterator.next() {
            if escaped, character == "\\" {
                guard let next = iterator.next() else { return nil }
                characters.append((next, true))
            } else {
                characters.append((character, !"%_\\".contains(character)))
            }
        }
        let before = characters.first.map { $0.character == "%" && !$0.isLiteral } ?? false
        let after = characters.count > 1 && characters.last.map { $0.character == "%" && !$0.isLiteral } == true
        let body = characters.dropFirst(before ? 1 : 0).dropLast(after ? 1 : 0)
        guard before || after, !body.isEmpty, body.allSatisfy(\.isLiteral) else { return nil }
        return (before && after ? .contains : before ? .endsWith : .startsWith, String(body.map(\.character)))
    }

    /// `json_type(column, '$."key"') IS NOT NULL` as has key.
    private func hasKey(_ range: Range<Int>) -> RelationalCondition? {
        let start = range.lowerBound
        guard range.count == 9, isWord(start, "json_type"), isMark(start + 1, "("), isMark(start + 3, ","), tokens[start + 4].kind == .string,
              isMark(start + 5, ")"), isWord(start + 6, "is"), isWord(start + 7, "not"), isWord(start + 8, "null") else { return nil }
        let token = tokens[start + 2]
        guard token.kind == .word || token.kind == .quoted, let column = source.name(token) else { return nil }
        let path = SQLiteSource.unquoted(source.text(of: tokens[start + 4]))
        guard path.hasPrefix("$.\""), path.hasSuffix("\""), path.count >= 4 else { return nil }
        let key = String(path.dropFirst(3).dropLast())
        guard !key.contains("\"") else { return nil }
        return RelationalCondition(column: column, op: .hasKey, values: [key])
    }

    /// A row with values read from `operands`: their values when each is one the writer writes back the same, otherwise
    /// all of them as written.
    private func valued(_ column: String, _ op: RelationalConditionOperator, _ operands: [Range<Int>]) -> RelationalCondition {
        let read = operands.map(operand)
        if read.allSatisfy({ $0.value != nil }) {
            return RelationalCondition(column: column, op: op, values: read.compactMap(\.value))
        }
        return RelationalCondition(column: column, op: op, values: read.map(\.written), valuesAreExpressions: true)
    }

    /// An operand's value, when it's a string, a number or a negative number the writer writes back the same, and its
    /// text as written.
    private func operand(_ range: Range<Int>) -> (value: String?, written: String) {
        let written = text(range)
        if range.count == 1 {
            switch tokens[range.lowerBound].kind {
            case .string:
                let value = SQLiteSource.unquoted(written)
                let isPlain = SQLiteQueryValue.number(value) == nil && SQLiteNames.hexDigits(value) == nil && SQLiteLiterals.boolean(value) == nil
                return (isPlain ? value : nil, written)
            case .number:
                return (SQLiteLiterals.number(written) == written ? written : nil, written)
            default:
                return (nil, written)
            }
        }
        if range.count == 2, isMark(range.lowerBound, "-"), tokens[range.lowerBound + 1].kind == .number {
            let number = "-" + source.text(of: tokens[range.lowerBound + 1])
            return (SQLiteLiterals.number(number) == number ? number : nil, written)
        }
        return (nil, written)
    }
}

import Foundation

/// WHERE and ORDER BY text read back into the builder's rows and sort columns, so writing and reading give the same SQL.
///
/// AND and OR make groups (OR binding more loosely), parentheses a group of their own, and `NOT (…)` a none group. A
/// piece reads as a row when it's one the writer writes: a column (bare, read in capitals as Snowflake reads it, or
/// quoted) compared with a value, `= TRUE` and `= FALSE`, [NOT] LIKE and [NOT] ILIKE with a pattern, `CONTAINS`,
/// `STARTSWITH` and `ENDSWITH`, `RLIKE`, `REGEXP_LIKE(…, 'i')`, IN, BETWEEN, IS [NOT] NULL, `ARRAY_CONTAINS(…, column)`
/// and `GET(column, 'key') IS NOT NULL`. A value is a value when the writer would write it back the same way (`'Ann'`,
/// `5`, `-1.5`), and the row's SQL as written otherwise (`'5'`, `'true'`, `'{"a":1}'`, `CURRENT_DATE()`), because a
/// column's type decides how those are written. Anything else (IS DISTINCT FROM, `v:name`, subqueries), and text with
/// comments, is custom SQL.
struct SnowflakeConditionReader {
    let source: SnowflakeSource
    /// The text's tokens without its comments.
    let tokens: [SnowflakeSource.Token]

    init(_ text: String) {
        source = SnowflakeSource(text)
        tokens = source.codeTokens
    }

    /// The builder rows WHERE text reads as (a leading WHERE is left out).
    static func conditions(_ text: String) -> RelationalConditionGroup {
        let clause = SnowflakeTableQuerySQL.clauseText(text, dropping: ["where"])
        let reader = SnowflakeConditionReader(clause)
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
        let clause = SnowflakeTableQuerySQL.clauseText(text, dropping: ["order", "by"])
        let reader = SnowflakeConditionReader(clause)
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

    /// The column a token names, as Snowflake resolves it: a bare word that isn't a reserved word, a function's or a
    /// table's, in capitals; a quoted name as written; nil otherwise.
    func name(at index: Int) -> String? {
        guard tokens.indices.contains(index), !isMark(index + 1, "("), !isMark(index + 1, "."), !isMark(index + 1, ":") else { return nil }
        let token = tokens[index]
        switch token.kind {
        case .quoted: return source.name(token)
        case .word:
            let name = SnowflakeNames.folded(source.text(of: token))
            return SnowflakeVocabulary.reserved.contains(name) ? nil : name
        default: return nil
        }
    }

    /// The pieces of `range` between its top-level `separator`s (a word, or "," for commas): outside parentheses,
    /// brackets and CASE … END, and for AND not the one a BETWEEN takes.
    func pieces(_ range: Range<Int>, at separator: String) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = range.lowerBound
        var depth = 0
        var cases = 0
        var betweens = 0
        for index in range {
            let token = tokens[index]
            if source.isMark(token, "(") || source.isMark(token, "[") {
                depth += 1
            } else if source.isMark(token, ")") || source.isMark(token, "]") {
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
        if let call = call(range) { return call }
        let start = range.lowerBound
        let end = range.upperBound
        guard range.count >= 2, let column = name(at: start) else { return nil }
        let count = range.count
        func word(_ offset: Int) -> String? { offset < count ? source.word(tokens[start + offset]) : nil }
        let symbol = tokens[start + 1].kind == .operator ? source.text(of: tokens[start + 1]) : nil
        let comparisons: [String: RelationalConditionOperator] = ["=": .equals, "<>": .notEquals, "!=": .notEquals, "<": .less,
                                                                  "<=": .lessOrEqual, ">": .greater, ">=": .greaterOrEqual]
        if let symbol, let op = comparisons[symbol], count > 2 {
            if op == .equals, count == 3, let truth = word(2), truth == "true" || truth == "false" {
                return RelationalCondition(column: column, op: truth == "true" ? .isTrue : .isFalse)
            }
            return valued(column, op, [start + 2..<end])
        }
        switch (count, word(1), word(2), word(3)) {
        case (3, "is", "null", _): return RelationalCondition(column: column, op: .isNull)
        case (4, "is", "not", "null"): return RelationalCondition(column: column, op: .isNotNull)
        default: break
        }
        let negated = word(1) == "not"
        let at = start + (negated ? 2 : 1)
        switch word(negated ? 2 : 1) {
        case "like": return like(column, negated ? .notLike : .like, at + 1..<end)
        case "ilike": return like(column, negated ? .notILike : .iLike, at + 1..<end)
        case "rlike":
            guard !negated, at + 1 < end else { return nil }
            return texted(column, .matchesRegex, at + 1..<end)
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

    /// [NOT] LIKE and [NOT] ILIKE with their pattern; nil with ESCAPE, ANY or ALL, which are custom SQL.
    private func like(_ column: String, _ op: RelationalConditionOperator, _ range: Range<Int>) -> RelationalCondition? {
        guard !range.isEmpty, pieces(range, at: "escape").count == 1,
              !isWord(range.lowerBound, "any"), !isWord(range.lowerBound, "all"), !isWord(range.lowerBound, "some") else { return nil }
        return texted(column, op, range)
    }

    /// The functions the writer writes a row as: `CONTAINS(column, 'x')`, `STARTSWITH`, `ENDSWITH`,
    /// `REGEXP_LIKE(column, 'x', 'i')`, `ARRAY_CONTAINS(value, column)` and `GET(column, 'key') IS NOT NULL`.
    private func call(_ range: Range<Int>) -> RelationalCondition? {
        let start = range.lowerBound
        guard range.count >= 4, tokens[start].kind == .word, let function = source.word(tokens[start]) else { return nil }
        var close = range.upperBound - 1
        let hasKey = function == "get"
        if hasKey {
            guard range.count >= 9, isWord(close - 2, "is"), isWord(close - 1, "not"), isWord(close, "null") else { return nil }
            close -= 3
        }
        guard isWrapped(start + 1..<close + 1) else { return nil }
        let arguments = pieces(start + 2..<close, at: ",")
        guard !arguments.contains(where: \.isEmpty) else { return nil }
        func column(_ argument: Range<Int>) -> String? { argument.count == 1 ? name(at: argument.lowerBound) : nil }
        switch function {
        case "contains", "startswith", "endswith", "get":
            guard arguments.count == 2, let name = column(arguments[0]) else { return nil }
            let ops: [String: RelationalConditionOperator] = ["contains": .contains, "startswith": .startsWith, "endswith": .endsWith, "get": .hasKey]
            return texted(name, ops[function] ?? .contains, arguments[1])
        case "regexp_like":
            guard arguments.count == 3, let name = column(arguments[0]), arguments[2].count == 1,
                  source.text(of: tokens[arguments[2].lowerBound]) == "'i'" else { return nil }
            return texted(name, .matchesRegexIgnoringCase, arguments[1])
        case "array_contains":
            guard arguments.count == 2, let name = column(arguments[1]) else { return nil }
            let element = arguments[0]
            if element.count == 4, isWrapped(element.lowerBound + 1..<element.upperBound), let value = plainText(element.lowerBound + 2..<element.upperBound - 1) {
                let isJSON = (try? RelationalJSONParser.parse(value)) != nil
                if isWord(element.lowerBound, "parse_json") && isJSON || isWord(element.lowerBound, "to_variant") && !isJSON {
                    return RelationalCondition(column: name, op: .containsValue, values: [value])
                }
            }
            return RelationalCondition(column: name, op: .containsValue, values: [text(element)], valuesAreExpressions: true)
        default:
            return nil
        }
    }

    /// A row whose one value the writer writes as a string literal whatever the column's type (a pattern, a key): the
    /// string when it's written back the same, its SQL as written otherwise.
    private func texted(_ column: String, _ op: RelationalConditionOperator, _ operand: Range<Int>) -> RelationalCondition {
        if let value = plainText(operand) { return RelationalCondition(column: column, op: op, values: [value]) }
        return RelationalCondition(column: column, op: op, values: [text(operand)], valuesAreExpressions: true)
    }

    /// The text of a string literal the writer writes back the same (`'Ann'`, `'it''s'`); nil for anything else.
    private func plainText(_ range: Range<Int>) -> String? {
        guard range.count == 1, let value = source.stringValue(tokens[range.lowerBound]) else { return nil }
        return SnowflakeNames.literal(value) == source.text(of: tokens[range.lowerBound]) ? value : nil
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

    /// An operand's value, when it's one the writer writes back the same whatever the column's type: a string that
    /// doesn't read as a number, true or false, or a JSON object or array; a number; a negative number. And its text as
    /// written.
    private func operand(_ range: Range<Int>) -> (value: String?, written: String) {
        let written = text(range)
        if let value = plainText(range) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let isPlain = SnowflakeLiterals.number(value) == nil && SnowflakeValues.boolean(value) == nil
                && SnowflakeValues.float(value) == nil && !trimmed.hasPrefix("{") && !trimmed.hasPrefix("[")
            return (isPlain ? value : nil, written)
        }
        if range.count == 1, tokens[range.lowerBound].kind == .number {
            return (SnowflakeLiterals.number(written) == written ? written : nil, written)
        }
        if range.count == 2, isMark(range.lowerBound, "-"), tokens[range.lowerBound + 1].kind == .number,
           tokens[range.lowerBound + 1].location == tokens[range.lowerBound].end {
            let number = "-" + source.text(of: tokens[range.lowerBound + 1])
            return (SnowflakeLiterals.number(number) == number ? number : nil, written)
        }
        return (nil, written)
    }
}

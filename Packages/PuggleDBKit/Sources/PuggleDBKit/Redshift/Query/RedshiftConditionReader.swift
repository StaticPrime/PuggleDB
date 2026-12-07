import Foundation

/// WHERE and ORDER BY text read back into the builder's rows and sort columns, so writing and reading give the same SQL.
///
/// AND and OR make groups (OR binding more loosely), parentheses a group of their own, and `NOT (…)` a none group. A
/// piece reads as a row when it's one the writer writes: a column (bare, folded to lower case as Redshift folds it, or
/// quoted) compared with a value; IS [NOT] NULL, IS TRUE and IS FALSE; [NOT] LIKE and [NOT] ILIKE with a pattern, where
/// LIKE `'%x%'`, `'x%'` and `'%x'` (minding the backslash escapes) are contains, starts with and ends with; `~`;
/// `REGEXP_COUNT(column, 'x', 1, 'i') > 0`; [NOT] IN; and [NOT] BETWEEN. A column the writer reads as text may be cast
/// to VARCHAR (`qty::VARCHAR LIKE '5%'`). A value is a value when the writer would write it back the same way whatever
/// the column's type (`'Ann'`, `5`, `-1.5`), and the row's SQL as written otherwise (`'5'`, `'true'`, `'{"a":1}'`,
/// `TRUE`, `CURRENT_DATE`). Anything else (`!~`, SIMILAR TO, IS DISTINCT FROM, subqueries), and text with comments or a
/// string left open, is custom SQL.
struct RedshiftConditionReader {
    let dialect: RedshiftDialect

    /// The builder rows WHERE text reads as (a leading WHERE is left out).
    func conditions(_ text: String) -> RelationalConditionGroup {
        let clause = RedshiftTableQuerySQL(dialect: dialect).clauseText(text, dropping: ["where"])
        let reader = Reading(text: RedshiftConditionText(clause, dialect: dialect))
        guard !reader.text.tokens.isEmpty else { return RelationalConditionGroup() }
        let all = 0..<reader.text.tokens.count
        guard reader.text.isPlain, !reader.hasEmptyPiece(all) else {
            return RelationalConditionGroup(items: [.condition(RelationalCondition(op: .custom, values: [clause]))])
        }
        return reader.group(all)
    }

    /// The sort columns ORDER BY text reads as (a leading ORDER BY is left out): a column with ASC or DESC and NULLS
    /// FIRST or LAST, or an expression as written.
    func sort(_ text: String) -> [RelationalSortColumn] {
        let clause = RedshiftTableQuerySQL(dialect: dialect).clauseText(text, dropping: ["order", "by"])
        let source = RedshiftConditionText(clause, dialect: dialect)
        guard !source.tokens.isEmpty else { return [] }
        guard source.isPlain else { return [RelationalSortColumn(column: clause, isExpression: true)] }
        return source.pieces(0..<source.tokens.count, at: ",").compactMap { piece in
            guard !piece.isEmpty else { return nil }
            var end = piece.upperBound
            var nullsFirst: Bool?
            if end - piece.lowerBound >= 3, source.isWord(end - 2, "nulls"), source.isWord(end - 1, "first") || source.isWord(end - 1, "last") {
                nullsFirst = source.isWord(end - 1, "first")
                end -= 2
            }
            var ascending = true
            if end - piece.lowerBound >= 2, source.isWord(end - 1, "asc") || source.isWord(end - 1, "desc") {
                ascending = source.isWord(end - 1, "asc")
                end -= 1
            }
            let body = piece.lowerBound..<end
            if body.count == 1, let name = source.name(at: body.lowerBound) {
                return RelationalSortColumn(column: name, ascending: ascending, nullsFirst: nullsFirst)
            }
            return RelationalSortColumn(column: source.text(body), ascending: ascending, nullsFirst: nullsFirst, isExpression: true)
        }
    }

    /// One clause's tokens, read into groups and rows.
    private struct Reading {
        let text: RedshiftConditionText

        // MARK: Groups

        /// An OR list as an any group, or an AND list as an all group.
        func group(_ range: Range<Int>) -> RelationalConditionGroup {
            let ors = text.pieces(range, at: "or")
            if ors.count > 1 { return RelationalConditionGroup(match: .any, items: ors.map(conjunction)) }
            return RelationalConditionGroup(match: .all, items: text.pieces(range, at: "and").map(item))
        }

        /// One piece of an OR list: an AND list as an all group, or an item.
        func conjunction(_ range: Range<Int>) -> RelationalConditionItem {
            let ands = text.pieces(range, at: "and")
            return ands.count > 1 ? .group(RelationalConditionGroup(match: .all, items: ands.map(item))) : item(range)
        }

        /// A parenthesized group, `NOT (…)` as a none group, a row, or custom SQL.
        func item(_ range: Range<Int>) -> RelationalConditionItem {
            if text.isWrapped(range) {
                let inner = range.lowerBound + 1..<range.upperBound - 1
                if !hasEmptyPiece(inner) { return .group(group(inner)) }
            }
            if text.isWord(range.lowerBound, "not"), text.isWrapped(range.lowerBound + 1..<range.upperBound) {
                let negated = range.lowerBound + 2..<range.upperBound - 1
                if !hasEmptyPiece(negated) {
                    return .group(RelationalConditionGroup(match: .none, items: text.pieces(negated, at: "or").map(conjunction)))
                }
            }
            return .condition(condition(range) ?? RelationalCondition(op: .custom, values: [text.text(range)]))
        }

        func hasEmptyPiece(_ range: Range<Int>) -> Bool {
            range.isEmpty || text.pieces(range, at: "or").contains { $0.isEmpty || text.pieces($0, at: "and").contains(where: \.isEmpty) }
        }

        // MARK: Rows

        /// The row a piece reads as, when it's one the writer writes.
        func condition(_ range: Range<Int>) -> RelationalCondition? {
            if let call = regexIgnoringCase(range) { return call }
            guard range.count >= 2, let column = text.name(at: range.lowerBound) else { return nil }
            let end = range.upperBound
            var at = range.lowerBound + 1
            // A column the writer reads as text: `qty::VARCHAR`.
            let isCast = text.isMark(at, "::") && text.isWord(at + 1, "varchar")
            if isCast { at += 2 }
            guard at < end else { return nil }
            func word(_ offset: Int) -> String? { at + offset < end ? text.word(at: at + offset) : nil }
            let token = text.tokens[at]
            let symbol = token.kind == .operator ? text.text(of: token) : nil
            let comparisons: [String: RelationalConditionOperator] = ["=": .equals, "<>": .notEquals, "!=": .notEquals, "<": .less,
                                                                      "<=": .lessOrEqual, ">": .greater, ">=": .greaterOrEqual]
            if !isCast, let symbol, let op = comparisons[symbol], at + 1 < end {
                return valued(column, op, [at + 1..<end])
            }
            if symbol == "~", at + 1 < end {
                return texted(column, .matchesRegex, at + 1..<end)
            }
            if !isCast {
                switch (end - at, word(0), word(1), word(2)) {
                case (2, "is", "null", _): return RelationalCondition(column: column, op: .isNull)
                case (3, "is", "not", "null"): return RelationalCondition(column: column, op: .isNotNull)
                case (2, "is", "true", _): return RelationalCondition(column: column, op: .isTrue)
                case (2, "is", "false", _): return RelationalCondition(column: column, op: .isFalse)
                default: break
                }
            }
            let negated = word(0) == "not"
            let operatorAt = at + (negated ? 1 : 0)
            let operand = operatorAt + 1..<end
            switch text.word(at: operatorAt) {
            case "like": return like(column, negated: negated, ignoringCase: false, operand)
            case "ilike": return like(column, negated: negated, ignoringCase: true, operand)
            case "in" where !isCast:
                guard text.isWrapped(operand), !text.isWord(operand.lowerBound + 1, "select"), !text.isWord(operand.lowerBound + 1, "with"),
                      !text.isWord(operand.lowerBound + 1, "values") else { return nil }
                let items = text.pieces(operand.lowerBound + 1..<operand.upperBound - 1, at: ",")
                guard !items.contains(where: \.isEmpty) else { return nil }
                return valued(column, negated ? .notIn : .isIn, items)
            case "between" where !isCast:
                guard !text.isWord(operand.lowerBound, "symmetric") else { return nil }
                let bounds = text.pieces(operand, at: "and")
                guard bounds.count == 2, !bounds.contains(where: \.isEmpty) else { return nil }
                return valued(column, negated ? .notBetween : .between, bounds)
            default:
                return nil
            }
        }

        /// [NOT] LIKE and [NOT] ILIKE with their pattern: LIKE with a pattern that matches one text with `%` before it,
        /// after it or both is contains, starts with or ends with, as is one joined to `'%'` by `||`. Nil with ESCAPE,
        /// ANY or ALL, which are custom SQL.
        func like(_ column: String, negated: Bool, ignoringCase: Bool, _ range: Range<Int>) -> RelationalCondition? {
            guard !range.isEmpty, text.pieces(range, at: "escape").count == 1, !text.isWord(range.lowerBound, "any"),
                  !text.isWord(range.lowerBound, "all"), !text.isWord(range.lowerBound, "some") else { return nil }
            if !negated, !ignoringCase {
                if let pattern = plainText(range), let shape = Self.likeShape(pattern) {
                    return RelationalCondition(column: column, op: shape.op, values: [shape.value])
                }
                if let shape = joinedShape(range) {
                    return RelationalCondition(column: column, op: shape.op, values: [shape.expression], valuesAreExpressions: true)
                }
            }
            let op: RelationalConditionOperator = switch (negated, ignoringCase) {
            case (false, false): .like
            case (true, false): .notLike
            case (false, true): .iLike
            case (true, true): .notILike
            }
            return texted(column, op, range)
        }

        /// `'%' || (expression) || '%'`, `(expression) || '%'` and `'%' || (expression)`: contains, starts with and ends
        /// with an expression's value.
        func joinedShape(_ range: Range<Int>) -> (op: RelationalConditionOperator, expression: String)? {
            var start = range.lowerBound
            var end = range.upperBound
            let before = range.count >= 3 && text.stringValue(at: start) == "%" && text.text(start..<start + 1) == "'%'" && text.isMark(start + 1, "||")
            if before { start += 2 }
            let after = end - start >= 3 && text.stringValue(at: end - 1) == "%" && text.text(end - 1..<end) == "'%'" && text.isMark(end - 2, "||")
            if after { end -= 2 }
            guard before || after, text.isWrapped(start..<end), end - start > 2 else { return nil }
            let inner = text.text(start + 1..<end - 1)
            switch (before, after) {
            case (true, true): return (.contains, inner)
            case (false, true): return (.startsWith, inner)
            default: return (.endsWith, inner)
            }
        }

        /// `REGEXP_COUNT(column, 'pattern', 1, 'i') > 0`: matches ignoring case.
        func regexIgnoringCase(_ range: Range<Int>) -> RelationalCondition? {
            let start = range.lowerBound
            let end = range.upperBound
            guard range.count >= 12, text.isWord(start, "regexp_count"), text.isMark(end - 2, ">"), text.tokens[end - 1].kind == .number,
                  text.text(end - 1..<end) == "0", text.isWrapped(start + 1..<end - 2) else { return nil }
            let arguments = text.pieces(start + 2..<end - 3, at: ",")
            guard arguments.count == 4, !arguments.contains(where: \.isEmpty), let source = arguments.first, let last = arguments.last,
                  arguments[2].count == 1, text.text(arguments[2]) == "1", last.count == 1, text.text(last) == "'i'" else { return nil }
            var column: String?
            if source.count == 1 {
                column = text.name(at: source.lowerBound)
            } else if source.count == 3, text.isMark(source.lowerBound + 1, "::"), text.isWord(source.lowerBound + 2, "varchar") {
                column = text.name(at: source.lowerBound)
            }
            guard let column else { return nil }
            return texted(column, .matchesRegexIgnoringCase, arguments[1])
        }

        /// The text a LIKE pattern matches when it's that text with `%` before it, after it or both, and no other
        /// wildcard: `%50\%%` contains "50%".
        static func likeShape(_ pattern: String) -> (op: RelationalConditionOperator, value: String)? {
            var scalars: [(scalar: Unicode.Scalar, isWildcard: Bool)] = []
            var iterator = pattern.unicodeScalars.makeIterator()
            while let scalar = iterator.next() {
                if scalar == "\\" {
                    guard let escaped = iterator.next() else { return nil }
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

        /// A row whose one value the writer writes as a string literal whatever the column's type (a pattern): the string
        /// when it's written back the same, its SQL as written otherwise.
        func texted(_ column: String, _ op: RelationalConditionOperator, _ operand: Range<Int>) -> RelationalCondition {
            if let value = plainText(operand) { return RelationalCondition(column: column, op: op, values: [value]) }
            return RelationalCondition(column: column, op: op, values: [text.text(operand)], valuesAreExpressions: true)
        }

        /// The text of a string literal the writer writes back the same (`'Ann'`, `'it''s'`, `'C:\\temp'`); nil for
        /// anything else.
        func plainText(_ range: Range<Int>) -> String? {
            guard range.count == 1, let value = text.stringValue(at: range.lowerBound) else { return nil }
            return RedshiftLiterals.string(value) == text.text(range) ? value : nil
        }

        /// A row with values read from `operands`: their values when each is one the writer writes back the same,
        /// otherwise all of them as written.
        func valued(_ column: String, _ op: RelationalConditionOperator, _ operands: [Range<Int>]) -> RelationalCondition {
            let read = operands.map(operand)
            if read.allSatisfy({ $0.value != nil }) {
                return RelationalCondition(column: column, op: op, values: read.compactMap(\.value))
            }
            return RelationalCondition(column: column, op: op, values: read.map(\.written), valuesAreExpressions: true)
        }

        /// An operand's value, when it's one the writer writes back the same whatever the column's type: a string that
        /// doesn't read as a number, a truth value, a special number or a JSON object or array; a number; a negative
        /// number. And its text as written.
        func operand(_ range: Range<Int>) -> (value: String?, written: String) {
            let written = text.text(range)
            if let value = plainText(range) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let isPlain = !RedshiftLiterals.isPlainNumber(value) && RedshiftLiterals.booleanKeyword(value) == nil
                    && !RedshiftLiterals.isSpecialFloat(value) && !trimmed.hasPrefix("{") && !trimmed.hasPrefix("[")
                return (isPlain ? value : nil, written)
            }
            if range.count == 1, text.tokens[range.lowerBound].kind == .number {
                return (RedshiftLiterals.isPlainNumber(written) ? written : nil, written)
            }
            if range.count == 2, text.isMark(range.lowerBound, "-"), text.tokens[range.lowerBound + 1].kind == .number,
               text.tokens[range.lowerBound + 1].range.location == NSMaxRange(text.tokens[range.lowerBound].range) {
                let number = "-" + text.text(of: text.tokens[range.lowerBound + 1])
                return (RedshiftLiterals.isPlainNumber(number) ? number : nil, written)
            }
            return (nil, written)
        }
    }
}

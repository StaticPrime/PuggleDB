import Foundation

/// Reads a T-SQL WHERE condition into the builder’s rows, and an ORDER BY list into its sort.
///
/// AND, OR and NOT nest as T-SQL nests them, AND before OR; parentheses make a group, NOT a none group. A condition
/// becomes a row when it’s a column (bare, in brackets or in double quotes, or converted to text where the writer puts
/// such a conversion) compared with a value: `=`, `<>`, `!=`, `<`, `<=`, `>`, `>=`, `!<`, `!>` (either way round),
/// `[NOT] LIKE` (with or without ESCAPE), `[NOT] IN (…)`, `[NOT] BETWEEN … AND …`, `IS [NOT] NULL`, `REGEXP_LIKE(…)` and
/// `JSON_PATH_EXISTS(…) = 1`. LIKE patterns of the form `'%x%'`, `'x%'` and `'%x'`, with `[%]`, `[_]` and `[[]` (or the
/// ESCAPE character) taken as the characters, are contains, starts with and ends with, and so are LIKE `CONCAT(N'%', …,
/// N'%')` and its halves. A value is a literal (a string, with or without `N`, read as the server reads it; strings
/// joined on as PuggleDB writes text one literal can’t hold; a number, or a binary `0x…`) or else an expression, kept as
/// written. Anything else is a custom row holding its SQL as written.
struct SQLServerConditionReader {
    /// The clause’s tokens.
    let list: SQLServerBuilderTokens.List

    // MARK: Conditions

    /// The builder rows a WHERE clause reads as (its WHERE taken off when it was typed), in a root group.
    static func root(from whereClause: String) -> RelationalConditionGroup {
        let reader = SQLServerConditionReader(list: SQLServerBuilderTokens.List(SQLServerTableQuerySQL.clauseText(whereClause, dropping: ["where"])))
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
        let parts = split(range, at: ["or"])
        guard parts.count > 1 else { return andChain(parts.first ?? range) }
        return .chain(.any, parts.map { part in
            switch andChain(part) {
            case .chain(let match, let items): .group(RelationalConditionGroup(match: match, items: items))
            case .item(let item): item
            }
        })
    }

    private func andChain(_ range: Range<Int>) -> Node {
        let parts = split(range, at: ["and"])
        guard parts.count > 1 else { return .item(unary(parts.first ?? range)) }
        return .chain(.all, parts.map(unary))
    }

    /// NOT …, a group in parentheses, or a condition.
    private func unary(_ range: Range<Int>) -> RelationalConditionItem {
        if list.isWord(range.lowerBound, "not"), range.count > 1 {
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

    /// The range split at the words in `separators` outside parentheses and CASE … END, skipping BETWEEN’s AND.
    private func split(_ range: Range<Int>, at separators: Set<String>) -> [Range<Int>] {
        var parts: [Range<Int>] = []
        var start = range.lowerBound
        var depth = 0
        var cases = 0
        var betweens = 0
        for position in range {
            if list.isMark(position, "(") { depth += 1 }
            if list.isMark(position, ")") { depth -= 1 }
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
        let reader = SQLServerConditionReader(list: SQLServerBuilderTokens.List(sql))
        return reader.split(0..<reader.list.count, at: ["and", "or"]).count > 1
    }

    // MARK: One condition

    private func condition(_ range: Range<Int>) -> RelationalCondition? {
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

    /// A column, where it stands: its name, whether it’s converted to text (only LIKE and REGEXP_LIKE take that), and
    /// the position after it.
    private typealias Column = (name: String, isText: Bool, next: Int)

    /// A column at `position`: a name that isn’t a reserved word, not a function’s, a variable or a qualified one;
    /// or `CONVERT(nvarchar(max), column[, style])` and `CAST(column AS nvarchar(max))`, as the writer reads a column
    /// that isn’t text.
    private func column(at position: Int, end: Int) -> Column? {
        guard position < end, let token = list.token(position) else { return nil }
        if list.isWord(position, "convert"), let close = list.closing(position + 1, limit: end) {
            // CONVERT ( nvarchar ( max ) , column [, style] )
            let arguments = list.elements((position + 2)..<close)
            guard (2...3).contains(arguments.count), isUnicodeMax(arguments[0]), arguments[1].count == 1,
                  let name = plainName(arguments[1].lowerBound),
                  arguments.count == 2 || (arguments[2].count == 1 && list.token(arguments[2].lowerBound)?.kind == .number) else { return nil }
            return (name, true, close + 1)
        }
        if list.isWord(position, "cast"), let close = list.closing(position + 1, limit: end) {
            // CAST ( column AS nvarchar ( max ) )
            let inside = (position + 2)..<close
            guard inside.count >= 3, let name = plainName(inside.lowerBound), list.isWord(inside.lowerBound + 1, "as"),
                  isUnicodeMax((inside.lowerBound + 2)..<close) else { return nil }
            return (name, true, close + 1)
        }
        guard token.kind == .word || token.kind == .quotedName, let name = plainName(position) else { return nil }
        return (name, false, position + 1)
    }

    /// The name at `position` when it’s a plain column reference: a bare word that isn’t reserved, or a closed quoted
    /// name, not followed by `(` (a function) or `.` (a qualified name).
    private func plainName(_ position: Int) -> String? {
        guard let token = list.token(position), !list.isMark(position + 1, "("), !list.isMark(position + 1, ".") else { return nil }
        switch token.kind {
        case .word:
            guard let word = list.word(position), !SQLServerQueryText.reservedWords.contains(word) else { return nil }
            return list.source.name(token)
        case .quotedName:
            guard !token.isUnterminated else { return nil }
            return list.source.name(token)
        default:
            return nil
        }
    }

    /// Whether the range is `nvarchar(max)` (or `nvarchar(MAX)`).
    private func isUnicodeMax(_ range: Range<Int>) -> Bool {
        range.count == 4 && list.isWord(range.lowerBound, "nvarchar") && list.isMark(range.lowerBound + 1, "(") && list.isWord(range.lowerBound + 2, "max")
            && list.isMark(range.lowerBound + 3, ")")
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
            default: break
            }
        }
        var next = position
        let negated = list.isWord(next, "not")
        if negated { next += 1 }
        if list.isWord(next, "like") {
            return like(column.name, negated: negated, (next + 1)..<end)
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
    /// or ends with, and so is `CONCAT(N'%', x, N'%')` and its halves.
    private func like(_ column: String, negated: Bool, _ range: Range<Int>) -> RelationalCondition? {
        var patternRange = range
        var escape: Unicode.Scalar?
        if let escapeWord = range.first(where: { list.isWord($0, "escape") && list.depth(from: range.lowerBound, to: $0) == 0 }) {
            guard let written = value((escapeWord + 1)..<range.upperBound), !written.isExpression, written.text.unicodeScalars.count == 1 else { return nil }
            escape = written.text.unicodeScalars.first
            patternRange = range.lowerBound..<escapeWord
        }
        if !negated, escape == nil, let shape = concatShape(patternRange) {
            return RelationalCondition(column: column, op: shape.op, values: [shape.value], valuesAreExpressions: true)
        }
        guard let pattern = value(patternRange) else { return nil }
        if !negated, !pattern.isExpression, let shape = Self.likeShape(pattern.text, escape: escape) {
            return RelationalCondition(column: column, op: shape.op, values: [shape.value])
        }
        // A pattern with its own ESCAPE character can’t be a LIKE row, which writes none.
        guard escape == nil else { return nil }
        return RelationalCondition(column: column, op: negated ? .notLike : .like, values: [pattern.text], valuesAreExpressions: pattern.isExpression)
    }

    /// `CONCAT(N'%', x, N'%')`, `CONCAT(x, N'%')` or `CONCAT(N'%', x)`, with `x` an expression: contains, starts with or
    /// ends with it.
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
    /// `%50[%]%` contains "50%". Without an ESCAPE character, `[%]`, `[_]` and `[[]` are the characters; with one, the
    /// character it comes before is.
    static func likeShape(_ pattern: String, escape: Unicode.Scalar? = nil) -> (op: RelationalConditionOperator, value: String)? {
        var scalars: [(Unicode.Scalar, isWildcard: Bool)] = []
        var rest = Array(pattern.unicodeScalars)[...]
        while let scalar = rest.popFirst() {
            if let escape, scalar == escape {
                guard let escaped = rest.popFirst() else { return nil }
                scalars.append((escaped, false))
            } else if escape == nil, scalar == "[" {
                // `[%]`, `[_]` and `[[]` are the characters; any other bracket is a character class.
                guard rest.count >= 2, let inner = rest.first, inner == "%" || inner == "_" || inner == "[", rest.dropFirst().first == "]" else { return nil }
                scalars.append((inner, false))
                rest = rest.dropFirst(2)
            } else {
                scalars.append((scalar, scalar == "%" || scalar == "_"))
            }
        }
        guard scalars.count >= 2 else { return nil }
        let starts = scalars.first.map { $0.0 == "%" && $0.isWildcard } ?? false
        let ends = scalars.last.map { $0.0 == "%" && $0.isWildcard } ?? false
        let middle = scalars.dropFirst(starts ? 1 : 0).dropLast(ends ? 1 : 0)
        guard starts || ends, !middle.contains(where: \.isWildcard) else { return nil }
        let text = String(String.UnicodeScalarView(middle.map(\.0)))
        switch (starts, ends) {
        case (true, true): return (.contains, text)
        case (false, true): return text.isEmpty ? nil : (.startsWith, text)
        case (true, false): return text.isEmpty ? nil : (.endsWith, text)
        default: return nil
        }
    }

    /// `REGEXP_LIKE(column, pattern[, 'i'])` and `JSON_PATH_EXISTS(column, N'$.key') = 1`.
    private func functionCondition(_ range: Range<Int>) -> RelationalCondition? {
        if list.isWord(range.lowerBound, "regexp_like"), let close = list.closing(range.lowerBound + 1, limit: range.upperBound),
           close == range.upperBound - 1 {
            let arguments = list.elements((range.lowerBound + 2)..<close)
            guard (2...3).contains(arguments.count), let column = column(at: arguments[0].lowerBound, end: arguments[0].upperBound),
                  column.next == arguments[0].upperBound, let pattern = value(arguments[1]) else { return nil }
            var op = RelationalConditionOperator.matchesRegex
            if arguments.count == 3 {
                guard let flags = value(arguments[2]), !flags.isExpression else { return nil }
                switch flags.text {
                case "i": op = .matchesRegexIgnoringCase
                case "c", "": op = .matchesRegex
                default: return nil
                }
            }
            return RelationalCondition(column: column.name, op: op, values: [pattern.text], valuesAreExpressions: pattern.isExpression)
        }
        if list.isWord(range.lowerBound, "json_path_exists"), let close = list.closing(range.lowerBound + 1, limit: range.upperBound),
           close == range.upperBound - 3, list.isMark(close + 1, "="), let one = list.token(close + 2), list.source.text(of: one) == "1" {
            let arguments = list.elements((range.lowerBound + 2)..<close)
            guard arguments.count == 2, arguments[0].count == 1, let name = plainName(arguments[0].lowerBound), let path = value(arguments[1]) else { return nil }
            if path.isExpression { return RelationalCondition(column: name, op: .hasKey, values: [path.text], valuesAreExpressions: true) }
            guard let key = Self.key(inJSONPath: path.text) else { return nil }
            return RelationalCondition(column: name, op: .hasKey, values: [key])
        }
        return nil
    }

    /// The key a JSON path names when it names one key at the top: `$.name`, `$."first name"`; nil otherwise.
    static func key(inJSONPath path: String) -> String? {
        var text = path.trimmingCharacters(in: .whitespaces)
        if text.lowercased().hasPrefix("lax ") { text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
        guard text.unicodeScalars.starts(with: "$.".unicodeScalars) else { return nil }
        var rest = text.unicodeScalars.dropFirst(2)
        if rest.first == "\"" {
            rest.removeFirst()
            var key = String.UnicodeScalarView()
            while let scalar = rest.popFirst() {
                if scalar == "\\" {
                    guard let escaped = rest.popFirst() else { return nil }
                    key.append(escaped)
                } else if scalar == "\"" {
                    return rest.isEmpty ? String(key) : nil
                } else {
                    key.append(scalar)
                }
            }
            return nil
        }
        guard !rest.isEmpty, !rest.contains(where: { $0 == "." || $0 == "[" || $0 == " " || $0 == "\"" }) else { return nil }
        return String(rest)
    }

    // MARK: Values

    /// A literal’s text (a string with its quotes and doubled quotes resolved, a number, a binary `0x…`, or strings
    /// joined on as PuggleDB writes text one literal can’t hold), or else an expression’s SQL as written.
    func value(_ range: Range<Int>) -> (text: String, isExpression: Bool)? {
        guard !range.isEmpty, let first = list.token(range.lowerBound) else { return nil }
        if range.count == 1 {
            let text = list.source.text(of: first)
            switch first.kind {
            case .string:
                if !first.isUnterminated, let literal = Self.stringLiteral(text) { return (literal, false) }
            case .number:
                if !text.hasPrefix("$") { return (text, false) }
            default:
                break
            }
        }
        if range.count == 2, list.isMark(range.lowerBound, "-") || list.isMark(range.lowerBound, "+"),
           let number = list.token(range.lowerBound + 1), number.kind == .number, number.range.location == first.end {
            let digits = list.source.text(of: number)
            if !digits.hasPrefix("$"), !digits.lowercased().hasPrefix("0x") { return (list.source.text(of: first) + digits, false) }
        }
        if let joined = joinedLiteral(range) { return (joined, false) }
        return (list.text(range), true)
    }

    /// The text of literals joined with `+`, as PuggleDB writes text that one literal can’t hold (a NUL, or a line break
    /// right after a backslash): `N'C:\dir\' + NCHAR(10) + N'next'`, the first piece perhaps `CAST(… AS nvarchar(max))`,
    /// and `'…' + CHAR(10) + '…'` for code page text. Pieces are string literals, `NCHAR(n)` and `CHAR(n)` of ASCII
    /// codes, and the first may be cast to a max type. Nil for anything else, and for text the server cuts as it joins
    /// the pieces: past 4,000 characters (8,000 while no piece is Unicode) before a max type.
    private func joinedLiteral(_ range: Range<Int>) -> String? {
        var position = range.lowerBound
        var text = ""
        var isUnicode = false
        var isMax = false
        var pieces = 0
        while position < range.upperBound {
            if pieces > 0 {
                guard list.isMark(position, "+") else { return nil }
                position += 1
            }
            guard let piece = joinedPiece(at: position, end: range.upperBound, isFirst: pieces == 0) else { return nil }
            text.unicodeScalars.append(contentsOf: piece.text.unicodeScalars)
            isUnicode = isUnicode || piece.isUnicode
            isMax = isMax || piece.isMax
            if !isMax, text.utf16.count > (isUnicode ? 4_000 : 8_000) { return nil }
            position = piece.next
            pieces += 1
        }
        return pieces > 1 ? text : nil
    }

    /// One piece of joined literals at `position`: a string literal, `NCHAR(n)` or `CHAR(n)` of an ASCII code, or (first)
    /// `CAST(<literal> AS nvarchar(max))` or `varchar(max)`; with whether it’s Unicode, whether it’s a max type, and where
    /// the next token is.
    private func joinedPiece(at position: Int, end: Int, isFirst: Bool) -> (text: String, isUnicode: Bool, isMax: Bool, next: Int)? {
        func literal(_ at: Int) -> (text: String, isUnicode: Bool)? {
            guard at < end, let token = list.token(at), token.kind == .string, !token.isUnterminated else { return nil }
            let written = list.source.text(of: token)
            guard let text = Self.stringLiteral(written) else { return nil }
            return (text, written.unicodeScalars.first == "N" || written.unicodeScalars.first == "n")
        }
        if let piece = literal(position) {
            return (piece.text, piece.isUnicode, piece.text.utf16.count > (piece.isUnicode ? 4_000 : 8_000), position + 1)
        }
        if list.isWord(position, "nchar") || list.isWord(position, "char"), position + 3 < end, list.isMark(position + 1, "("),
           let number = list.token(position + 2), number.kind == .number, list.isMark(position + 3, ")"),
           let code = UInt8(list.source.text(of: number)), code < 0x80 {
            return (String(Unicode.Scalar(code)), list.isWord(position, "nchar"), false, position + 4)
        }
        // CAST ( literal AS nvarchar ( max ) )
        if isFirst, list.isWord(position, "cast"), position + 8 < end, list.isMark(position + 1, "("), let piece = literal(position + 2),
           list.isWord(position + 3, "as"), list.isWord(position + 4, "nvarchar") || list.isWord(position + 4, "varchar"),
           list.isMark(position + 5, "("), list.isWord(position + 6, "max"), list.isMark(position + 7, ")"), list.isMark(position + 8, ")") {
            return (piece.text, piece.isUnicode || list.isWord(position + 4, "nvarchar"), true, position + 9)
        }
        return nil
    }

    /// Values that are all literals, or else all expressions as written.
    private func values(_ ranges: [Range<Int>]) -> (texts: [String], areExpressions: Bool)? {
        let values = ranges.map(value)
        guard values.allSatisfy({ $0 != nil }) else { return nil }
        if values.allSatisfy({ $0?.isExpression == false }) { return (values.map { $0!.text }, false) }
        return (ranges.map(list.text), true)
    }

    /// A string literal’s text as the server reads it: `'…'` or `N'…'`, with `''` made `'`, and a backslash right before
    /// a line break (LF, CR LF or CR) gone with the line break, which T-SQL takes for the line going on; nil for anything
    /// else.
    static func stringLiteral(_ text: String) -> String? {
        var body = text.unicodeScalars[...]
        if body.first == "N" || body.first == "n" { body.removeFirst() }
        guard body.count >= 2, body.first == "'", body.last == "'" else { return nil }
        var rest = body.dropFirst().dropLast()
        var read = String.UnicodeScalarView()
        while let scalar = rest.popFirst() {
            if scalar == "\\", rest.first == "\n" || rest.first == "\r" {
                if rest.popFirst() == "\r", rest.first == "\n" { rest.removeFirst() }
                continue
            }
            read.append(scalar)
        }
        return ScalarText.undoubling("'", in: String(read))
    }

    // MARK: Helpers

    private func comparison(at position: Int) -> RelationalConditionOperator? {
        guard let token = list.token(position), token.kind == .operator else { return nil }
        switch list.source.text(of: token) {
        case "=": return .equals
        case "<>", "!=": return .notEquals
        case "<": return .less
        case "<=", "!>": return .lessOrEqual
        case ">": return .greater
        case ">=", "!<": return .greaterOrEqual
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
        return ["select", "with", "values"].contains(word)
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
    static func sort(from orderBy: String) -> [RelationalSortColumn] {
        let list = SQLServerBuilderTokens.List(SQLServerTableQuerySQL.clauseText(orderBy, dropping: ["order", "by"]))
        let reader = SQLServerConditionReader(list: list)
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
                // A CASE WHEN … IS NULL key belongs to the column sorted right after it, the same scalar by scalar: not to
                // another whose name differs from it only in how an accent is written.
                pendingNulls = (nulls.column, ascending ? nulls.nullsFirst : !nulls.nullsFirst)
                sort.append(RelationalSortColumn(column: list.text(item), ascending: ascending, isExpression: true))
                continue
            }
            if item.count == 1, let name = reader.plainName(item.lowerBound) {
                if let pending = pendingNulls, ScalarName.same(pending.column, name), let last = sort.last, last.isExpression {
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

    /// `CASE WHEN column IS NULL THEN a ELSE b END` with numbers `a` and `b`: the column, and whether it puts NULLs
    /// first when sorted up.
    private func nullsKey(_ range: Range<Int>) -> (column: String, nullsFirst: Bool)? {
        let start = range.lowerBound
        guard range.count == 10, list.isWord(start, "case"), list.isWord(start + 1, "when"), let name = plainName(start + 2),
              list.isWord(start + 3, "is"), list.isWord(start + 4, "null"), list.isWord(start + 5, "then"), list.isWord(start + 7, "else"),
              list.isWord(start + 9, "end"), let then = list.token(start + 6), let otherwise = list.token(start + 8),
              then.kind == .number, otherwise.kind == .number,
              let thenValue = Double(list.source.text(of: then)), let elseValue = Double(list.source.text(of: otherwise)), thenValue != elseValue else { return nil }
        return (name, thenValue < elseValue)
    }
}

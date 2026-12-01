import Foundation

/// Colors T-SQL text: tells keywords, functions, types, names, variables and parameters apart by where they’re
/// written.
///
/// - A reserved keyword is always a keyword. Another keyword (`name`, `status`, `type`, `date`…) is a name where it’s
///   used as one: after a dot or before one, as a table after FROM, JOIN or INTO, as an alias after AS, or as an operand
///   (between a comma, an operator or a clause’s keyword and the end of an operand). Inside `WITH (…)` and
///   `OPTION (…)`, and after SET, the words are options: keywords.
/// - A built-in function’s name before `(` is a function, and so is a qualified name right before `(` (`dbo.total(`,
///   `geography::Point(`, `@shape.STArea(`).
/// - A built-in type is a type after a variable (`@total money`), after CAST’s AS, as CONVERT’s first argument, after
///   RETURNS, before `::`, and as a column’s type in CREATE TABLE, a table variable, ALTER TABLE ADD and ALTER COLUMN.
/// - `@name` is a variable when its batch declares it (DECLARE, or a procedure’s or function’s parameters), otherwise a
///   parameter the person supplies; `@@ROWCOUNT` and its kind are variables.
/// - `GO` lines, script commands and script variables (`$(name)`) are directives.
struct TSQLTokenClassifier {
    private let list: TSQLTokenList
    /// The variables each batch declares, by position of the batch, in lower case.
    private let declared: [Set<String>]
    /// Which batch each position is in.
    private let batchOf: [Int]
    /// The `(` each position is inside, by position; -1 outside parentheses.
    private let enclosing: [Int]

    private init(_ list: TSQLTokenList) {
        self.list = list
        let parser = TSQLStatementParser(list: list)
        var declared: [Set<String>] = []
        var batchOf = [Int](repeating: 0, count: list.count)
        var enclosing = [Int](repeating: -1, count: list.count)
        for (index, batch) in list.batches.enumerated() {
            declared.append(Self.declaredVariables(in: parser.statements(in: batch), list: list))
            var open: [Int] = []
            for position in batch {
                batchOf[position] = index
                if list.isMark(position, ")") { _ = open.popLast() }
                enclosing[position] = open.last ?? -1
                if list.isMark(position, "(") { open.append(position) }
            }
        }
        self.declared = declared
        self.batchOf = batchOf
        self.enclosing = enclosing
    }

    /// The tokens of `text` with their kinds, comments and directives included, white space left out.
    static func tokens(in text: String) -> [RelationalToken] {
        let source = TSQLSource(text)
        let list = TSQLTokenList(source)
        let classifier = TSQLTokenClassifier(list)
        var kinds = [RelationalTokenKind?](repeating: nil, count: source.tokens.count)
        for position in 0..<list.count { kinds[list.significant[position]] = classifier.kind(at: position) }
        return source.tokens.enumerated().map { index, token in
            let kind: RelationalTokenKind = kinds[index] ?? (token.kind == .comment ? .comment : .directive)
            return RelationalToken(kind: kind, range: token.range)
        }
    }

    /// The variables statements declare: DECLARE’s, and a module’s parameters.
    static func declaredVariables(in statements: [TSQLStatement], list: TSQLTokenList) -> Set<String> {
        var names: Set<String> = []
        func visit(_ statement: TSQLStatement) {
            switch statement.kind {
            case .module:
                let header = statement.positions.lowerBound..<(statement.bodyStart ?? statement.positions.upperBound)
                for position in header where list.token(position)?.kind == .variable { names.insert(list.text(position..<(position + 1)).lowercased()) }
            case .simple where statement.keyword == "declare":
                var depth = 0
                for position in statement.positions {
                    if list.isMark(position, "(") { depth += 1 } else if list.isMark(position, ")") { depth -= 1 }
                    guard depth == 0, list.token(position)?.kind == .variable,
                          list.isWord(position - 1, "declare") || list.isMark(position - 1, ",") else { continue }
                    names.insert(list.text(position..<(position + 1)).lowercased())
                }
            default:
                break
            }
            (statement.children + statement.otherChildren).forEach(visit)
        }
        statements.forEach(visit)
        return names
    }

    // MARK: Kinds

    private func kind(at position: Int) -> RelationalTokenKind {
        guard let token = list.token(position) else { return .punctuation }
        switch token.kind {
        case .word: return wordKind(at: position)
        case .bracketed, .quoted: return .quotedIdentifier
        case .string, .nationalString: return .string
        case .number, .binary: return .number
        case .variable:
            let name = list.text(position..<(position + 1)).lowercased()
            return declared.indices.contains(batchOf[position]) && declared[batchOf[position]].contains(name) ? .variable : .parameter
        case .globalVariable: return .variable
        case .operator: return .operator
        case .punctuation, .unknown: return .punctuation
        case .comment: return .comment
        case .scriptVariable, .directive: return .directive
        }
    }

    private func wordKind(at position: Int) -> RelationalTokenKind {
        guard let word = list.word(position) else { return .identifier }
        if word.hasPrefix("$") { return TSQLVocabulary.pseudoColumns.contains(word) ? .keyword : .identifier }
        if word.hasPrefix("#") { return .identifier }
        let afterDot = list.isMark(position - 1, ".") || list.isMark(position - 1, "::")
        let calls = list.isMark(position + 1, "(")
        if afterDot {
            return calls && isAdjacent(position, position + 1) ? .function : .identifier
        }
        if TSQLVocabulary.typeNames.contains(word), isTypePosition(position) { return .type }
        if calls, TSQLVocabulary.functionsByName[word] != nil || TSQLVocabulary.functionKeywords.contains(word),
           !["into", "table", "references", "view", "procedure", "proc", "function", "trigger", "type", "index"].contains(list.word(position - 1) ?? "") {
            return .function
        }
        if TSQLVocabulary.reservedKeywords.contains(word) { return .keyword }
        if list.isMark(position + 1, ".") || list.isMark(position + 1, "::") { return .identifier }
        guard TSQLVocabulary.keywords.contains(word) || TSQLVocabulary.typeNames.contains(word) else { return .identifier }
        return isName(at: position) ? .identifier : .keyword
    }

    /// Whether two tokens touch, with nothing between them.
    private func isAdjacent(_ first: Int, _ second: Int) -> Bool {
        guard let a = list.token(first), let b = list.token(second) else { return false }
        return a.end == b.range.location
    }

    // MARK: Types

    /// Whether a built-in type’s name at `position` names a type here.
    private func isTypePosition(_ position: Int) -> Bool {
        let previous = position - 1
        if list.isMark(position + 1, "::") { return true }
        guard let before = list.token(previous) else { return false }
        if before.kind == .variable { return true }
        switch list.word(previous) {
        case "returns":
            return true
        case "as":
            if list.token(previous - 1)?.kind == .variable { return true }
            if let open = enclosingParenthesis(of: position), let function = list.word(open - 1) {
                return ["cast", "try_cast", "parse", "try_parse"].contains(function)
            }
            return list.isWord(previous - 1, "sequence") || list.isWord(previous - 2, "sequence")
        case "from":
            return list.isWord(previous - 2, "type") || list.isWord(previous - 4, "type")
        default:
            break
        }
        if list.isMark(previous, "("), let function = list.word(previous - 1), ["convert", "try_convert"].contains(function) { return true }
        // A column’s type: right after its name, which follows `(`, `,`, ADD or COLUMN.
        guard list.isName(previous) || list.token(previous)?.kind == .bracketed else { return false }
        let start = previous - 1
        if list.isWord(start, "add") || list.isWord(start, "column") { return true }
        guard list.isMark(start, "(") || list.isMark(start, ","), let open = enclosingParenthesis(of: position) else { return false }
        return isTableDefinition(open)
    }

    /// The `(` that holds `position`, if any.
    private func enclosingParenthesis(of position: Int) -> Int? {
        guard enclosing.indices.contains(position), enclosing[position] >= 0 else { return nil }
        return enclosing[position]
    }

    /// Whether the `(` at `open` starts a table’s definition: after TABLE (a table variable, RETURNS @t TABLE, AS TABLE)
    /// or after CREATE TABLE’s name.
    private func isTableDefinition(_ open: Int) -> Bool {
        var before = open - 1
        if list.isWord(before, "table") { return true }
        // Back over a dotted name.
        while before >= 0, list.isName(before) || list.token(before)?.kind == .bracketed || list.token(before)?.kind == .scriptVariable {
            before -= 1
            guard list.isMark(before, ".") else { break }
            before -= 1
        }
        return list.isWord(before, "table")
    }

    // MARK: Names

    /// Words before which an operand starts.
    private static let operandStarters: Set<String> = [
        "select", "distinct", "where", "and", "or", "not", "on", "by", "having", "when", "then", "else", "return", "top", "between", "like", "in",
    ]

    /// Words that may follow a finished operand.
    private static let operandFollowers: Set<String> = [
        "from", "as", "and", "or", "where", "then", "when", "else", "end", "asc", "desc", "is", "in", "not", "like", "between", "order", "group",
        "having", "union", "except", "intersect", "join", "inner", "left", "right", "full", "cross", "outer", "on", "into", "collate", "over",
        "escape", "for", "option", "with",
    ]

    /// Words after which a table’s name comes.
    private static let tableStarters: Set<String> = ["from", "join", "into", "update", "table", "references", "apply", "merge", "using"]

    /// Whether a keyword that isn’t reserved is used as a name at `position`.
    private func isName(at position: Int) -> Bool {
        let previous = list.word(position - 1)
        let word = list.word(position) ?? ""
        // A column’s name before its type in a table’s definition.
        if let next = list.word(position + 1), TSQLVocabulary.typeNames.contains(next), isTypePosition(position + 1) { return true }
        // MERGE’s WHEN [NOT] MATCHED [BY TARGET | SOURCE].
        if word == "matched", previous == "when" || previous == "not" { return false }
        if word == "target" || word == "source", previous == "by", list.isWord(position - 2, "matched") { return false }
        // Options: WITH (NOLOCK), OPTION (RECOMPILE), SET NOCOUNT ON.
        if let open = enclosingParenthesis(of: position), ["with", "option"].contains(list.word(open - 1) ?? "") { return false }
        if previous == "set", !list.isMark(position + 1, "=") { return false }
        if let previous, Self.tableStarters.contains(previous) { return true }
        if previous == "as" { return !list.isWord(position - 2, "execute") && !list.isWord(position - 2, "exec") }
        let starts = list.isMark(position - 1, ",") || list.isMark(position - 1, "(") || list.token(position - 1)?.kind == .operator
            || (previous.map(Self.operandStarters.contains) ?? false)
        guard starts else { return false }
        guard let next = list.token(position + 1) else { return true }
        if list.isMark(position + 1, ",") || list.isMark(position + 1, ")") || list.isMark(position + 1, ";") || next.kind == .operator { return true }
        return list.word(position + 1).map(Self.operandFollowers.contains) ?? false
    }
}

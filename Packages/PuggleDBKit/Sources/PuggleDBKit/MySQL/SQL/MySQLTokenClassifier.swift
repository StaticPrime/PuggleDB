import Foundation

/// Colors MySQL text: tells keywords, functions, types, names, variables and parameters apart by where they’re written.
///
/// - A reserved word is always a keyword. Another keyword (`status`, `name`, `date`, `end`…) is a name where it’s used as
///   one: after a dot or before one, as a table after FROM, JOIN, INTO, UPDATE or TABLE, as an alias after AS, as a
///   column before its type, or as an operand (between a comma, an operator or a clause’s keyword and the end of an
///   operand).
/// - A built-in function’s name before `(` is a function (`IF (…) THEN` that starts a statement is a keyword), and so is
///   a qualified name right before `(` (`shop.total(`).
/// - A data type is a type after CAST’s AS, as CONVERT’s second argument, after RETURNS, after a declared variable or a
///   routine’s parameter, and as a column’s type in CREATE TABLE and ALTER TABLE’s ADD, MODIFY and CHANGE.
/// - `@name` and `@@name` are variables, and so are a stored program’s parameters and declared variables in its body;
///   `?` and `:name` are parameters.
/// - Comments and the markers of `/*! … */` comments and hints are comments; a hint’s names are keywords.
/// - `DELIMITER` lines and `\G` are directives; delimiters are punctuation.
struct MySQLTokenClassifier {
    private let list: MySQLTokenList
    /// The `(` each position is inside, by position; -1 outside parentheses.
    private let enclosing: [Int]
    /// The variables each stored program’s statement declares (its parameters and DECLAREs), by statement index, in lower
    /// case.
    private let declared: [Int: Set<String>]

    private init(_ list: MySQLTokenList) {
        self.list = list
        var enclosing = [Int](repeating: -1, count: list.count)
        var open: [Int] = []
        for position in 0..<list.count {
            if list.isMark(position, ")") { _ = open.popLast() }
            enclosing[position] = open.last ?? -1
            if list.isMark(position, "(") { open.append(position) }
            if list.isMark(position, ";"), list.statementIndex(of: position) == nil { open = [] }
        }
        self.enclosing = enclosing
        var declared: [Int: Set<String>] = [:]
        for (index, span) in list.split.statements.enumerated() where span.isProgram {
            let names = Self.declaredVariables(in: list.statements[index], list: list)
            if !names.isEmpty { declared[index] = names }
        }
        self.declared = declared
    }

    /// The tokens of `split` with their kinds, comments and directives included, white space left out.
    static func tokens(in split: MySQLSplit) -> [RelationalToken] {
        let list = MySQLTokenList(split)
        let classifier = MySQLTokenClassifier(list)
        var kinds = [RelationalTokenKind?](repeating: nil, count: split.source.tokens.count)
        for position in 0..<list.count { kinds[list.significant[position]] = classifier.kind(at: position) }
        return split.source.tokens.enumerated().map { index, token in
            RelationalToken(kind: kinds[index] ?? Self.otherKind(token, source: split.source), range: token.range)
        }
    }

    /// The kind of a token that isn’t code: a comment, a marker, a hint’s word, a directive or a delimiter.
    private static func otherKind(_ token: MySQLToken, source: MySQLSource) -> RelationalTokenKind {
        switch token.kind {
        case .comment, .conditionalStart, .hintStart, .commentEnd: return .comment
        case .directive: return .directive
        case .delimiter: return .punctuation
        case .word:
            if let word = source.word(token), MySQLVocabulary.hintNames.contains(word) { return .keyword }
            return .identifier
        case .quotedName: return .quotedIdentifier
        case .string, .nationalString: return .string
        case .number, .hexLiteral, .bitLiteral: return .number
        case .userVariable, .systemVariable: return .variable
        case .placeholder, .namedParameter: return .parameter
        case .operator: return .operator
        case .introducer: return .keyword
        case .punctuation, .unknown: return .punctuation
        }
    }

    /// The variables a stored program’s statement declares: its parameters (a procedure’s or function’s) and the names
    /// its body’s DECLARE statements give (not cursors, conditions or handlers).
    static func declaredVariables(in positions: Range<Int>, list: MySQLTokenList) -> Set<String> {
        var names: Set<String> = []
        // The parameters: the first name of each item in the parentheses after a procedure’s or function’s name.
        if let routine = positions.first(where: { list.isWord($0, "procedure") || list.isWord($0, "function") }),
           let open = (routine..<positions.upperBound).first(where: { list.isMark($0, "(") }), open < positions.upperBound {
            let close = list.closing(open, limit: positions.upperBound)
            var itemStart = true
            var depth = 0
            for position in (open + 1)..<close {
                if list.isMark(position, "(") { depth += 1 } else if list.isMark(position, ")") { depth -= 1 }
                if depth == 0, list.isMark(position, ",") {
                    itemStart = true
                    continue
                }
                guard itemStart, depth == 0 else { continue }
                if let word = list.word(position), ["in", "out", "inout"].contains(word) { continue }
                itemStart = false
                if let name = list.name(position) { names.insert(name.lowercased()) }
            }
        }
        // DECLARE name [, name] type: not DECLARE … CURSOR, CONDITION or HANDLER.
        for position in positions where list.isWord(position, "declare") {
            var current = position + 1
            var found: [String] = []
            while current < positions.upperBound, let name = list.name(current) {
                found.append(name.lowercased())
                guard list.isMark(current + 1, ",") else { break }
                current += 2
            }
            let next = list.word(current + 1) ?? ""
            if !found.isEmpty, !["cursor", "condition", "handler"].contains(next), !["continue", "exit", "undo"].contains(list.word(position + 1) ?? "") {
                names.formUnion(found)
            }
        }
        return names
    }

    // MARK: Kinds

    private func kind(at position: Int) -> RelationalTokenKind {
        guard let token = list.token(position) else { return .punctuation }
        switch token.kind {
        case .word: return wordKind(at: position)
        case .quotedName: return isDeclared(position) ? .variable : .quotedIdentifier
        case .string, .nationalString: return .string
        case .introducer: return .keyword
        case .number, .hexLiteral, .bitLiteral: return .number
        case .userVariable, .systemVariable: return .variable
        case .placeholder, .namedParameter: return .parameter
        case .operator: return .operator
        case .punctuation, .unknown, .delimiter: return .punctuation
        case .comment, .conditionalStart, .hintStart, .commentEnd: return .comment
        case .directive: return .directive
        }
    }

    private func wordKind(at position: Int) -> RelationalTokenKind {
        guard let word = list.word(position) else { return .identifier }
        let afterDot = list.isMark(position - 1, ".") && list.touches(position - 1, position)
        let calls = list.isMark(position + 1, "(")
        if afterDot {
            return calls ? .function : .identifier
        }
        let isMariaDB = list.split.source.mode.isMariaDB
        if MySQLVocabulary.typeNames.contains(word) || isMariaDB && MariaDBVocabulary.typeNames.contains(word), isTypePosition(position) { return .type }
        if calls, MySQLVocabulary.functionsByName[word] != nil || isMariaDB && MariaDBVocabulary.functionsByName[word] != nil, !startsStatementInBody(position),
           !["into", "table", "references", "view", "procedure", "function", "trigger", "event", "index", "key", "exists"].contains(list.word(position - 1) ?? "") {
            return .function
        }
        if list.isMark(position + 1, "."), list.touches(position, position + 1) { return .identifier }
        if isDeclared(position) { return .variable }
        if MySQLVocabulary.reservedKeywords.contains(word) { return .keyword }
        guard MySQLVocabulary.keywords.contains(word) || MySQLVocabulary.typeNames.contains(word)
                || isMariaDB && (MariaDBVocabulary.keywords.contains(word) || MariaDBVocabulary.typeNames.contains(word)) else { return .identifier }
        return isName(at: position) ? .identifier : .keyword
    }

    /// Whether a word is a stored program’s parameter or declared variable, used in its statement.
    private func isDeclared(_ position: Int) -> Bool {
        guard !declared.isEmpty, let statement = list.statementIndex(of: position), let names = declared[statement], let name = list.name(position) else { return false }
        if list.isMark(position + 1, "(") || list.isMark(position - 1, ".") { return false }
        return names.contains(name.lowercased())
    }

    /// Whether the word at `position` (IF, CASE…) starts a statement in a stored program’s body: after `;`, BEGIN, THEN,
    /// ELSE, DO, LOOP or REPEAT.
    private func startsStatementInBody(_ position: Int) -> Bool {
        guard let statement = list.statementIndex(of: position), list.split.statements[statement].isProgram else { return false }
        if list.isMark(position - 1, ";") { return true }
        return ["begin", "then", "else", "do", "loop", "repeat"].contains(list.word(position - 1) ?? "")
    }

    // MARK: Types

    /// Whether a built-in type’s name at `position` names a type here.
    private func isTypePosition(_ position: Int) -> Bool {
        let previous = position - 1
        guard let before = list.token(previous) else { return false }
        if before.kind == .introducer { return false }
        switch list.word(previous) {
        case "returns", "returning":
            return true
        case "as":
            if let open = enclosingParenthesis(of: position), let function = list.word(open - 1) { return ["cast", "char", "weight_string"].contains(function) }
            return false
        default:
            break
        }
        if list.isMark(previous, ","), let open = enclosingParenthesis(of: position), list.isWord(open - 1, "convert"), commaCount(from: open, to: previous) == 1 {
            return true
        }
        // A declared variable’s type: DECLARE name [, name] type.
        if list.isName(previous) {
            var start = previous
            while list.isMark(start - 1, ","), list.isName(start - 2) { start -= 2 }
            if list.isWord(start - 1, "declare") { return true }
        }
        // A column’s or a parameter’s type, right after its name.
        guard list.isName(previous) else { return false }
        let start = previous - 1
        if let word = list.word(start), ["add", "column", "modify", "in", "out", "inout"].contains(word) { return true }
        // CHANGE [COLUMN] old new type.
        if list.isName(start), list.isWord(start - 1, "change") || (list.isWord(start - 1, "column") && list.isWord(start - 2, "change")) { return true }
        guard list.isMark(start, "(") || list.isMark(start, ","), let open = enclosingParenthesis(of: position) else { return false }
        return isDefinitionList(open)
    }

    /// How many commas at the top level of the parentheses at `open` come before `position`.
    private func commaCount(from open: Int, to position: Int) -> Int {
        var count = 0
        var depth = 0
        for current in (open + 1)..<position {
            if list.isMark(current, "(") { depth += 1 } else if list.isMark(current, ")") { depth -= 1 } else if depth == 0, list.isMark(current, ",") { count += 1 }
        }
        return count + (list.isMark(position, ",") ? 1 : 0)
    }

    /// The `(` that holds `position`, if any.
    private func enclosingParenthesis(of position: Int) -> Int? {
        guard enclosing.indices.contains(position), enclosing[position] >= 0 else { return nil }
        return enclosing[position]
    }

    /// Whether the `(` at `open` starts a list of definitions: a table’s columns (after CREATE TABLE’s name) or a
    /// routine’s parameters (after a procedure’s or function’s name), or ALTER TABLE’s ADD (…).
    private func isDefinitionList(_ open: Int) -> Bool {
        var before = open - 1
        if list.isWord(before, "add") { return true }
        // Back over a dotted name.
        while before >= 0, list.isName(before) {
            before -= 1
            guard list.isMark(before, ".") else { break }
            before -= 1
        }
        if list.isWord(before, "exists"), list.isWord(before - 1, "not"), list.isWord(before - 2, "if") { before -= 3 }
        return ["table", "procedure", "function"].contains(list.word(before) ?? "")
    }

    // MARK: Names

    /// Words before which an operand starts.
    private static let operandStarters: Set<String> = [
        "select", "distinct", "where", "and", "or", "not", "on", "by", "having", "when", "then", "else", "return", "between", "like", "in", "xor",
        "set", "values", "using",
    ]

    /// Words that may follow a finished operand.
    private static let operandFollowers: Set<String> = [
        "from", "as", "and", "or", "where", "then", "when", "else", "end", "asc", "desc", "is", "in", "not", "like", "between", "order", "group",
        "having", "union", "except", "intersect", "join", "inner", "left", "right", "cross", "straight_join", "natural", "outer", "on", "into",
        "collate", "over", "escape", "for", "limit", "offset", "window", "regexp", "rlike", "xor", "div", "mod", "using", "sounds", "member",
    ]

    /// Words after which a table’s name comes.
    private static let tableStarters: Set<String> = ["from", "join", "into", "update", "table", "references", "straight_join", "describe", "desc"]

    /// Whether a keyword that isn’t reserved is used as a name at `position`.
    private func isName(at position: Int) -> Bool {
        let previous = list.word(position - 1)
        // A column’s name before its type in a table’s definition.
        if let next = list.word(position + 1), MySQLVocabulary.typeNames.contains(next), isTypePosition(position + 1) { return true }
        if let previous, Self.tableStarters.contains(previous) { return true }
        if previous == "as" {
            if let open = enclosingParenthesis(of: position), ["cast", "char"].contains(list.word(open - 1) ?? "") { return false }
            return true
        }
        let starts = list.isMark(position - 1, ",") || list.isMark(position - 1, "(") || list.token(position - 1)?.kind == .operator
            || (previous.map(Self.operandStarters.contains) ?? false)
        guard starts else { return false }
        // `SET NAMES`, `SET TRANSACTION`, `SET SESSION`: SET’s own words.
        if previous == "set", !list.isMark(position + 1, "="), !list.isMark(position + 1, ":=") { return false }
        guard let next = list.token(position + 1) else { return true }
        if list.isMark(position + 1, ",") || list.isMark(position + 1, ")") || list.isMark(position + 1, ";") || next.kind == .operator { return true }
        if list.statementIndex(of: position) != list.statementIndex(of: position + 1) { return true }
        return list.word(position + 1).map(Self.operandFollowers.contains) ?? false
    }
}

import Foundation

/// Reads one expression's text into the expression tree, looking up its `#name` and `:value` placeholders in the
/// request's maps and noting which it used.
///
/// It reads DynamoDB's grammar
/// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Expressions.OperatorsAndFunctions.html,
/// Expressions.UpdateExpressions.html, Expressions.ProjectionExpressions.html):
/// - conditions: OR binds loosest, then AND, then NOT, then comparisons, BETWEEN, IN, functions and parentheses; AND
///   and OR chains nest to the left; parentheses directly around parentheses are refused as DynamoDB refuses them;
/// - keywords (AND, OR, NOT, BETWEEN, IN, SET, REMOVE, ADD, DELETE) in any case; function names in lower case only;
/// - bare names are a letter then letters, digits and underscores, and may not be reserved words; placeholders are `#`
///   or `:` then letters, digits and underscores; list indexes are `0` or digits without a leading zero;
/// - `size` only as an operand of a condition, `if_not_exists` and `list_append` only in a SET action's value, at most
///   one `+` or `-` in a SET action, each update clause once.
///
/// Limits that don't depend on the text's shape (operators, IN operands, depth, value types) are checked on the tree by
/// `DynamoDBExpressionValidator`.
struct DynamoDBExpressionParser {
    typealias Token = DynamoDBExpressionToken
    typealias Failure = DynamoDBExpressionError

    let kind: DynamoDBExpressionKind
    let text: String
    let names: [String: String]
    let values: [String: DynamoDBValue]
    private let tokens: [Token]
    private var position = 0
    /// The `#name` placeholders the text used.
    private(set) var usedNames: Set<String> = []
    /// The `:value` placeholders the text used.
    private(set) var usedValues: Set<String> = []
    /// How deeply the parenthesized conditions, NOTs and function arguments being read are nested.
    private var nesting = 0

    /// The condition functions, which a condition uses as a whole condition.
    static let conditionFunctions: Set<String> = [
        "attribute_exists", "attribute_not_exists", "attribute_type", "begins_with", "contains",
    ]
    /// The words a condition reads as keywords, never as names.
    static let conditionKeywords: Set<String> = ["AND", "OR", "NOT", "BETWEEN", "IN"]
    /// The functions an update expression's SET values use.
    static let updateFunctions: Set<String> = ["if_not_exists", "list_append"]

    init(kind: DynamoDBExpressionKind, text: String, names: [String: String], values: [String: DynamoDBValue]) {
        self.kind = kind
        self.text = text
        self.names = names
        self.values = values
        tokens = DynamoDBExpressionLexer.tokens(text)
    }

    // MARK: Entry points

    /// The text as a condition, filter or key condition.
    mutating func parseCondition() throws(Failure) -> DynamoDBCondition {
        try refuseEmpty()
        let condition = try disjunction().condition
        try expectEnd()
        return condition
    }

    /// The text as an update expression.
    mutating func parseUpdate() throws(Failure) -> DynamoDBUpdate {
        try refuseEmpty()
        var actions: [DynamoDBUpdate.Action] = []
        var seen: Set<DynamoDBUpdate.Clause> = []
        while current.kind != .end {
            guard let clause = clauseKeyword(current) else { throw syntaxError() }
            if seen.contains(clause) {
                throw Failure(
                    .repeatedClause, kind: kind,
                    detail: "The \"\(clause.rawValue)\" section can only be used once in an update expression;",
                    range: current.range
                )
            }
            seen.insert(clause)
            advance()
            repeat {
                actions.append(try action(in: clause))
            } while take(.comma)
            guard current.kind == .end || clauseKeyword(current) != nil else { throw syntaxError() }
        }
        return DynamoDBUpdate(actions)
    }

    /// The text as a projection expression.
    mutating func parseProjection() throws(Failure) -> DynamoDBProjectionPaths {
        try refuseEmpty()
        var paths = [try path()]
        while take(.comma) { paths.append(try path()) }
        try expectEnd()
        return DynamoDBProjectionPaths(paths)
    }

    // MARK: Conditions

    /// A condition, and whether it is one parenthesized condition and nothing more.
    private typealias Parsed = (condition: DynamoDBCondition, parenthesized: Bool)

    private mutating func disjunction() throws(Failure) -> Parsed {
        var left = try conjunction()
        while current.isKeyword("OR") {
            advance()
            let right = try conjunction()
            left = (.or(left.condition, right.condition), false)
        }
        return left
    }

    private mutating func conjunction() throws(Failure) -> Parsed {
        var left = try negation()
        while current.isKeyword("AND") {
            advance()
            let right = try negation()
            left = (.and(left.condition, right.condition), false)
        }
        return left
    }

    private mutating func negation() throws(Failure) -> Parsed {
        guard current.isKeyword("NOT") else { return try primary() }
        advance()
        try enter()
        defer { nesting -= 1 }
        return (.not(try negation().condition), false)
    }

    private mutating func primary() throws(Failure) -> Parsed {
        if current.kind == .openParenthesis {
            let open = current
            advance()
            try enter()
            defer { nesting -= 1 }
            let inner = try disjunction()
            if inner.parenthesized {
                throw Failure(
                    .redundantParentheses, kind: kind, detail: "The expression has redundant parentheses;",
                    range: open.range
                )
            }
            try expect(.closeParenthesis)
            return (inner.condition, true)
        }
        if current.kind == .identifier, peek.kind == .openParenthesis, current.text != "size" {
            let name = current
            guard Self.conditionFunctions.contains(name.text) else {
                if Self.updateFunctions.contains(name.text) { throw misplacedFunction(name) }
                throw unknownFunction(name)
            }
            return (try conditionFunction(), false)
        }
        let start = current
        let left = try operand()
        return (try comparison(after: left, startingAt: start), false)
    }

    /// What follows a condition's first operand: a comparator and an operand, BETWEEN, or IN.
    private mutating func comparison(after left: DynamoDBOperand, startingAt start: Token) throws(Failure) -> DynamoDBCondition {
        if case .comparator(let comparator) = current.kind {
            advance()
            return .comparison(left, comparator, try operand())
        }
        if current.isKeyword("BETWEEN") {
            advance()
            let lower = try operand()
            guard current.isKeyword("AND") else { throw syntaxError() }
            advance()
            return .between(left, lower: lower, upper: try operand())
        }
        if current.isKeyword("IN") {
            advance()
            try expect(.openParenthesis)
            var list = [try operand()]
            while take(.comma) { list.append(try operand()) }
            try expect(.closeParenthesis)
            return .in(left, list)
        }
        // `size(path)` standing alone where a condition belongs.
        if case .size = left, isConditionBoundary(current) {
            throw misplacedFunction(start)
        }
        throw syntaxError()
    }

    /// attribute_exists, attribute_not_exists, attribute_type, begins_with or contains, with its arguments.
    private mutating func conditionFunction() throws(Failure) -> DynamoDBCondition {
        let name = current
        advance()
        let arguments = try argumentList(of: name)
        switch name.text {
        case "attribute_exists":
            try requireCount(1, arguments, of: name)
            return .attributeExists(try requirePath(arguments[0].operand, of: name, at: arguments[0].start))
        case "attribute_not_exists":
            try requireCount(1, arguments, of: name)
            return .attributeNotExists(try requirePath(arguments[0].operand, of: name, at: arguments[0].start))
        case "attribute_type":
            try requireCount(2, arguments, of: name)
            return .attributeType(
                try requirePath(arguments[0].operand, of: name, at: arguments[0].start), arguments[1].operand
            )
        case "begins_with":
            try requireCount(2, arguments, of: name)
            return .beginsWith(arguments[0].operand, arguments[1].operand)
        default:
            try requireCount(2, arguments, of: name)
            return .contains(arguments[0].operand, arguments[1].operand)
        }
    }

    // MARK: Operands

    /// An operand: a path, a `:value`, or a function the expression's kind allows as an operand (`size` in
    /// conditions; `if_not_exists` and `list_append` in updates).
    private mutating func operand() throws(Failure) -> DynamoDBOperand {
        switch current.kind {
        case .valuePlaceholder:
            return .value(try value())
        case .identifier where peek.kind == .openParenthesis:
            let name = current
            let allowed: Set<String> = kind == .update ? Self.updateFunctions : ["size"]
            guard allowed.contains(name.text) else {
                if Self.conditionFunctions.contains(name.text) || Self.updateFunctions.contains(name.text)
                    || name.text == "size" {
                    throw misplacedFunction(name)
                }
                throw unknownFunction(name)
            }
            advance()
            let arguments = try argumentList(of: name)
            switch name.text {
            case "size":
                try requireCount(1, arguments, of: name)
                return .size(try requirePath(arguments[0].operand, of: name, at: arguments[0].start))
            case "if_not_exists":
                try requireCount(2, arguments, of: name)
                return .ifNotExists(
                    try requirePath(arguments[0].operand, of: name, at: arguments[0].start), arguments[1].operand
                )
            default:
                try requireCount(2, arguments, of: name)
                return .listAppend(arguments[0].operand, arguments[1].operand)
            }
        case .identifier, .namePlaceholder:
            return .path(try path())
        default:
            throw syntaxError()
        }
    }

    /// A function's arguments, from its opening parenthesis to its closing one, with where each starts.
    private mutating func argumentList(of name: Token) throws(Failure) -> [(operand: DynamoDBOperand, start: Token)] {
        try expect(.openParenthesis)
        try enter()
        defer { nesting -= 1 }
        var arguments: [(operand: DynamoDBOperand, start: Token)] = []
        if current.kind != .closeParenthesis {
            repeat {
                let start = current
                arguments.append((try operand(), start))
            } while take(.comma)
        }
        try expect(.closeParenthesis)
        return arguments
    }

    private func requireCount(
        _ count: Int, _ arguments: [(operand: DynamoDBOperand, start: Token)], of name: Token
    ) throws(Failure) {
        guard arguments.count != count else { return }
        throw Failure(
            .operandCount, kind: kind,
            detail: "Incorrect number of operands for operator or function; operator or function: \(name.text), "
                + "number of operands: \(arguments.count)",
            range: name.range
        )
    }

    private func requirePath(
        _ operand: DynamoDBOperand, of name: Token, at start: Token
    ) throws(Failure) -> DynamoDBAttributePath {
        if case .path(let path) = operand { return path }
        throw Failure(
            .pathRequired, kind: kind,
            detail: "Operator or function requires a document path; operator or function: \(name.text)",
            range: start.range
        )
    }

    /// A `:value` placeholder's value.
    private mutating func value() throws(Failure) -> DynamoDBValue {
        let token = current
        guard token.kind == .valuePlaceholder else { throw syntaxError() }
        guard let value = values[token.text] else {
            throw Failure(
                .undefinedValue, kind: kind,
                detail: "An expression attribute value used in expression is not defined; attribute value: \(token.text)",
                range: token.range
            )
        }
        usedValues.insert(token.text)
        advance()
        return value
    }

    // MARK: Paths

    /// A document path: a name, then `.name` and `[index]` steps.
    private mutating func path() throws(Failure) -> DynamoDBAttributePath {
        var elements: [DynamoDBAttributePath.Element] = [.name(try pathName())]
        while true {
            if take(.dot) {
                elements.append(.name(try pathName()))
            } else if current.kind == .openBracket {
                advance()
                elements.append(.index(try listIndex()))
                try expect(.closeBracket)
            } else {
                break
            }
        }
        // The first element is a name, so this always makes a path.
        return DynamoDBAttributePath(elements: elements) ?? DynamoDBAttributePath("")
    }

    /// One name in a path: a bare name that isn't reserved, or a `#name` placeholder's name.
    private mutating func pathName() throws(Failure) -> String {
        let token = current
        switch token.kind {
        case .namePlaceholder:
            guard let name = names[token.text] else {
                throw Failure(
                    .undefinedName, kind: kind,
                    detail: "An expression attribute name used in the document path is not defined; attribute name: "
                        + token.text,
                    range: token.range
                )
            }
            usedNames.insert(token.text)
            advance()
            return name
        case .identifier:
            if kind == .update, clauseKeyword(token) != nil { throw syntaxError() }
            if kind.isCondition, Self.conditionKeywords.contains(token.text.uppercased()) { throw syntaxError() }
            if DynamoDBReservedWords.contains(token.text) {
                throw Failure(
                    .reservedWord, kind: kind,
                    detail: "Attribute name is a reserved keyword; reserved keyword: \(token.text)", range: token.range
                )
            }
            advance()
            return token.text
        default:
            throw syntaxError()
        }
    }

    /// A list index: `0`, or digits without a leading zero.
    private mutating func listIndex() throws(Failure) -> Int {
        let token = current
        guard token.kind == .integer, token.text == "0" || !token.text.hasPrefix("0") else { throw syntaxError() }
        guard let index = Int(token.text), index <= Int(Int32.max) else {
            throw Failure(
                .invalidPath, kind: kind,
                detail: "List index is not within the allowable range; index: [\(token.text)]", range: token.range
            )
        }
        advance()
        return index
    }

    // MARK: Updates

    private mutating func action(in clause: DynamoDBUpdate.Clause) throws(Failure) -> DynamoDBUpdate.Action {
        let target = try path()
        switch clause {
        case .set:
            guard case .comparator(.equal) = current.kind else { throw syntaxError() }
            advance()
            let left = try operand()
            if take(.plus) { return .set(target, .plus(left, try operand())) }
            if take(.minus) { return .set(target, .minus(left, try operand())) }
            return .set(target, .operand(left))
        case .remove:
            return .remove(target)
        case .add:
            return .add(target, try value())
        case .delete:
            return .delete(target, try value())
        }
    }

    private func clauseKeyword(_ token: Token) -> DynamoDBUpdate.Clause? {
        guard token.kind == .identifier else { return nil }
        return DynamoDBUpdate.Clause(rawValue: token.text.uppercased())
    }

    // MARK: Tokens

    /// Goes one level deeper into parentheses, NOT or a function's arguments, refusing more levels than
    /// `DynamoDBExpressionValidator.maximumNesting`, so reading never recurses deeper than that.
    private mutating func enter() throws(Failure) {
        nesting += 1
        guard nesting > DynamoDBExpressionValidator.maximumNesting else { return }
        nesting -= 1
        var failure = DynamoDBExpressionValidator.tooDeep(kind: kind)
        failure.range = current.range
        throw failure
    }

    private var current: Token { tokens[position] }

    private var peek: Token { tokens[min(position + 1, tokens.count - 1)] }

    private mutating func advance() {
        if position < tokens.count - 1 { position += 1 }
    }

    private mutating func take(_ kind: Token.Kind) -> Bool {
        guard current.kind == kind else { return false }
        advance()
        return true
    }

    private mutating func expect(_ kind: Token.Kind) throws(Failure) {
        guard take(kind) else { throw syntaxError() }
    }

    private func expectEnd() throws(Failure) {
        guard current.kind == .end else { throw syntaxError() }
    }

    private func refuseEmpty() throws(Failure) {
        guard tokens.count == 1 else { return }
        throw Failure(.empty, kind: kind, detail: "The expression can not be empty;")
    }

    /// Whether `token` ends a condition: the end, AND, OR or a closing parenthesis.
    private func isConditionBoundary(_ token: Token) -> Bool {
        token.kind == .end || token.kind == .closeParenthesis || token.isKeyword("AND") || token.isKeyword("OR")
    }

    /// DynamoDB's syntax error at the current token: `Syntax error; token: "x", near: "a x b"`, where "near" is the
    /// text from the token before it to the token after it.
    private func syntaxError() -> Failure {
        let token = current
        let utf16 = Array(text.utf16)
        let from = position > 0 ? tokens[position - 1].range.lowerBound : token.range.lowerBound
        let to = position + 1 < tokens.count ? tokens[position + 1].range.upperBound : token.range.upperBound
        let near = String(decoding: utf16[from..<max(from, min(to, utf16.count))], as: UTF16.self)
        return Failure(
            .syntax, kind: kind, detail: "Syntax error; token: \"\(token.text)\", near: \"\(near)\"",
            range: token.range
        )
    }

    private func misplacedFunction(_ name: Token) -> Failure {
        let detail = kind == .update
            ? "The function is not allowed in an update expression; function: \(name.text)"
            : "The function is not allowed to be used this way in an expression; function: \(name.text)"
        return Failure(.misplacedFunction, kind: kind, detail: detail, range: name.range)
    }

    private func unknownFunction(_ name: Token) -> Failure {
        Failure(.unknownFunction, kind: kind, detail: "Invalid function name; function: \(name.text)", range: name.range)
    }
}

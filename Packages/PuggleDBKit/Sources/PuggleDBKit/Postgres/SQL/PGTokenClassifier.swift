import Foundation

/// The tokens of a text that isn't comments, with helpers for walking them: what the classifier, the statement tools,
/// the completer and the formatter read.
struct PGTokenList {
    let source: PGSource
    /// Indices into `source.tokens` of everything but comments, in order.
    let significant: [Int]
    /// The bare words, folded, by position (nil for other tokens), worked out once.
    private let words: [String?]

    init(_ source: PGSource) {
        self.source = source
        significant = source.tokens.indices.filter { source.tokens[$0].kind != .comment }
        words = significant.map { source.word(source.tokens[$0]) }
    }

    var count: Int { significant.count }

    /// The significant token at a position, nil past either end.
    func token(_ position: Int) -> PGToken? {
        significant.indices.contains(position) ? source.tokens[significant[position]] : nil
    }

    /// The bare word at a position, folded to lower case; nil when it's another kind of token.
    func word(_ position: Int) -> String? {
        words.indices.contains(position) ? words[position] : nil
    }

    func isWord(_ position: Int, _ word: String) -> Bool {
        source.isWord(token(position), word)
    }

    func isMark(_ position: Int, _ mark: String) -> Bool {
        source.isMark(token(position), mark)
    }

    /// A word or quoted name: what can be a name.
    func isName(_ position: Int) -> Bool {
        guard let token = token(position) else { return false }
        return token.kind == .word || token.kind == .quotedIdentifier
    }

    /// The position of the `)` or `]` that closes the one at `open`, or `limit` when it isn't closed before it.
    func closing(_ open: Int, limit: Int) -> Int {
        let close = isMark(open, "[") ? "]" : ")"
        let opening = isMark(open, "[") ? "[" : "("
        var depth = 0
        var position = open
        while position < limit {
            if isMark(position, opening) {
                depth += 1
            } else if isMark(position, close) {
                depth -= 1
                if depth == 0 { return position }
            }
            position += 1
        }
        return limit
    }

    /// The statements' positions: each range runs from a statement's first token through the semicolon that ends it.
    var statementRanges: [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        for position in 0..<count {
            guard let token = token(position) else { continue }
            if token.endsStatement || token.kind == .copyData {
                if position + 1 > start { ranges.append(start..<(position + 1)) }
                start = position + 1
            }
        }
        if start < count { ranges.append(start..<count) }
        return ranges
    }
}

/// Colors PostgreSQL text: tells keywords, functions, types and names apart by where they're written.
///
/// A type is colored after `::`, after CAST's AS, before a string it types (`DATE '2024-03-01'`), and where a
/// definition names one: a column's type in CREATE TABLE and ALTER TABLE, an attribute's in CREATE TYPE, a function's
/// arguments and RETURNS, a domain's base and PREPARE's parameters. A known function's name before `(` is a function.
/// A reserved keyword is always a keyword; an unreserved one (`name`, `type`, `data`, `value`…) is a name where the
/// words around it make it one: between an operator, comma, parenthesis or a clause's keyword and the end of an operand.
struct PGTokenClassifier {
    private let list: PGTokenList
    /// Kinds settled by the statement's structure, by position.
    private var settled: [PostgresSQL.TokenKind?]

    private init(_ list: PGTokenList) {
        self.list = list
        settled = Array(repeating: nil, count: list.count)
    }

    static func tokens(in text: String) -> [PostgresSQL.Token] {
        classify(PGTokenList(PGSource(text)))
    }

    /// Every token of the list's text (comments included) with its kind.
    static func classify(_ list: PGTokenList) -> [PostgresSQL.Token] {
        var classifier = PGTokenClassifier(list)
        for statement in list.statementRanges {
            classifier.settleStructure(in: statement)
        }
        var kinds = [PostgresSQL.TokenKind](repeating: .comment, count: list.source.tokens.count)
        for position in 0..<list.count {
            kinds[list.significant[position]] = classifier.kind(at: position)
        }
        return zip(list.source.tokens, kinds).map { PostgresSQL.Token(kind: $1, range: $0.range) }
    }

    /// The kinds of the significant tokens, by position.
    static func kinds(_ list: PGTokenList) -> [PostgresSQL.TokenKind] {
        var classifier = PGTokenClassifier(list)
        for statement in list.statementRanges {
            classifier.settleStructure(in: statement)
        }
        return (0..<list.count).map { classifier.kind(at: $0) }
    }

    // MARK: Kinds

    private func kind(at position: Int) -> PostgresSQL.TokenKind {
        if let settled = settled[position] { return settled }
        guard let token = list.token(position) else { return .punctuation }
        switch token.kind {
        case .word: return wordKind(at: position)
        case .quotedIdentifier: return .quotedIdentifier
        case .string, .dollarString, .copyData: return .string
        case .number: return .number
        case .operator: return .operator
        case .punctuation, .unknown: return .punctuation
        case .comment: return .comment
        case .positionalParameter, .namedParameter: return .parameter
        }
    }

    private func wordKind(at position: Int) -> PostgresSQL.TokenKind {
        guard let word = list.word(position) else { return .identifier }
        let callsFunction = list.isMark(position + 1, "(")
        if list.isMark(position - 1, ".") {
            return callsFunction && PGVocabulary.functionNames.contains(word) ? .function : .identifier
        }
        if callsFunction {
            if PGVocabulary.functionNames.contains(word) { return .function }
            return PGVocabulary.keywords.contains(word) ? .keyword : .identifier
        }
        guard PGVocabulary.keywords.contains(word) else { return .identifier }
        if PostgresSQL.quotedKeywords.contains(word) { return .keyword }
        return isName(word, at: position) ? .identifier : .keyword
    }

    /// Words that start an operand after them.
    private static let operandStarters: Set<String> = [
        "select", "distinct", "where", "and", "or", "not", "when", "then", "else", "having", "returning", "by", "on", "set", "as",
        "between", "with", "using", "like", "ilike",
    ]

    /// Words after which a relation's (or a new object's) name comes.
    private static let relationStarters: Set<String> = [
        "from", "join", "into", "update", "table", "only", "truncate", "view", "column", "index", "schema",
    ]

    /// Words that can follow a finished operand.
    private static let operandFollowers: Set<String> = [
        "from", "as", "and", "or", "is", "isnull", "notnull", "in", "not", "like", "ilike", "similar", "between", "asc", "desc", "nulls",
        "then", "when", "else", "end", "order", "group", "having", "limit", "offset", "fetch", "where", "union", "intersect", "except",
        "window", "for", "on", "using", "join", "inner", "left", "right", "full", "cross", "natural", "returning", "set", "collate",
        "escape", "into",
    ]

    /// Whether an unreserved keyword is used as a name here.
    private func isName(_ word: String, at position: Int) -> Bool {
        let previous = list.word(position - 1)
        let next = list.word(position + 1)
        // Phrases whose words read as names by the rules below: CREATE TABLE IF NOT EXISTS, SELECT … INTO TEMP t,
        // ON CONFLICT, ON DELETE SET NULL, AS IDENTITY, DO UPDATE SET, COPY … FROM STDIN, MERGE's WHEN MATCHED THEN
        // UPDATE, FOR UPDATE SKIP LOCKED.
        if word == "if", next == "not" || next == "exists" { return false }
        if ["temp", "temporary", "unlogged"].contains(word), previous == "into" { return false }
        if ["conflict", "delete", "update"].contains(word), previous == "on" { return false }
        if word == "identity", previous == "as" { return false }
        if word == "set", previous == "update" { return false }
        if word == "stdin" || word == "stdout" || word == "matched" { return false }
        if word == "skip", next == "locked" { return false }
        if ["update", "insert", "delete"].contains(word), previous == "then" { return false }
        guard list.token(position - 1) != nil else { return false }
        if list.isMark(position - 1, "("), list.isWord(position - 2, "extract") { return false }
        let afterRelationWord = previous.map(Self.relationStarters.contains) ?? false
        let starts = list.isMark(position - 1, "(") || list.isMark(position - 1, ",")
            || (list.token(position - 1)?.kind == .operator && !list.isMark(position - 1, "::"))
            || afterRelationWord || (previous.map(Self.operandStarters.contains) ?? false)
        guard starts else { return false }
        guard let following = list.token(position + 1) else { return true }
        if [",", ")", "]", ";", "[", "."].contains(where: { list.isMark(position + 1, $0) }) || following.endsStatement { return true }
        if afterRelationWord {
            return following.kind == .word || following.kind == .quotedIdentifier || list.isMark(position + 1, "(")
        }
        if following.kind == .operator { return true }
        return next.map(Self.operandFollowers.contains) ?? false
    }

    // MARK: Structure

    /// Finds the types and the names of columns a statement defines.
    private mutating func settleStructure(in statement: Range<Int>) {
        let end = statement.upperBound
        for position in statement {
            if list.isMark(position, "::") {
                settleType(at: position + 1, end: end)
            } else if let word = list.word(position) {
                if (word == "cast" || word == "treat"), list.isMark(position + 1, "(") {
                    settleCastType(open: position + 1, end: end)
                } else if PGVocabulary.typeWords.contains(word), settled[position] == nil, !list.isMark(position - 1, "."),
                          !list.isMark(position - 1, "::") {
                    // A type before the string it types: DATE '2024-03-01', INTERVAL '7 days'.
                    let extent = typeExtent(at: position, end: end)
                    if let after = list.token(extent.end), after.kind == .string, extent.end > position {
                        settleType(at: position, end: end)
                    }
                }
            }
        }
        switch list.word(statement.lowerBound) {
        case "create": settleCreate(statement)
        case "alter": settleAlter(statement)
        case "prepare": settlePrepare(statement)
        case "explain", "vacuum", "analyze", "analyse":
            if list.isMark(statement.lowerBound + 1, "(") { settleOptions(open: statement.lowerBound + 1, end: end) }
        case "copy":
            if let with = statement.first(where: { list.isWord($0, "with") && list.isMark($0 + 1, "(") }) { settleOptions(open: with + 1, end: end) }
        case "grant", "revoke":
            // The privileges before ON (or the roles before TO and FROM) are keywords where they're ones.
            for position in (statement.lowerBound + 1)..<end {
                guard let word = list.word(position) else { continue }
                if ["on", "to", "from"].contains(word) { break }
                if PGVocabulary.keywords.contains(word) { settled[position] = .keyword }
            }
        default: break
        }
    }

    /// An option list's names and words (`(ANALYZE, BUFFERS, FORMAT JSON)`, `(FORMAT csv, HEADER)`) are keywords.
    private mutating func settleOptions(open: Int, end: Int) {
        let close = list.closing(open, limit: end)
        for position in (open + 1)..<max(close, open + 1) where list.token(position)?.kind == .word {
            settled[position] = .keyword
        }
    }

    /// The type in `CAST(value AS type)`: after the last AS directly inside the parentheses.
    private mutating func settleCastType(open: Int, end: Int) {
        let close = list.closing(open, limit: end)
        var depth = 0
        var lastAs: Int?
        for position in (open + 1)..<max(close, open + 1) {
            if list.isMark(position, "(") || list.isMark(position, "[") { depth += 1 }
            if list.isMark(position, ")") || list.isMark(position, "]") { depth -= 1 }
            if depth == 0, list.isWord(position, "as") { lastAs = position }
        }
        if let lastAs { settleType(at: lastAs + 1, end: close) }
    }

    private mutating func settleCreate(_ statement: Range<Int>) {
        let end = statement.upperBound
        var position = statement.lowerBound + 1
        while let word = list.word(position), ["or", "replace", "global", "local", "temp", "temporary", "unlogged"].contains(word) {
            position += 1
        }
        guard let object = list.word(position) else { return }
        position += 1
        switch object {
        case "table":
            if list.isWord(position, "if"), list.isWord(position + 1, "not"), list.isWord(position + 2, "exists") { position += 3 }
            position = afterName(position)
            if list.isMark(position, "(") { settleDefinitions(open: position, end: end) }
        case "type":
            position = afterName(position)
            if list.isWord(position, "as"), list.isMark(position + 1, "(") { settleDefinitions(open: position + 1, end: end) }
        case "function", "procedure":
            position = afterName(position)
            if list.isMark(position, "(") {
                let close = list.closing(position, limit: end)
                settleArguments(open: position, close: close)
                position = close + 1
            }
            var depth = 0
            while position < end {
                if list.isMark(position, "(") { depth += 1 }
                if list.isMark(position, ")") { depth -= 1 }
                if depth == 0, list.isWord(position, "returns") {
                    if list.isWord(position + 1, "setof") {
                        settleType(at: position + 2, end: end)
                    } else if list.isWord(position + 1, "table"), list.isMark(position + 2, "(") {
                        settleDefinitions(open: position + 2, end: end)
                    } else {
                        settleType(at: position + 1, end: end)
                    }
                    break
                }
                position += 1
            }
        case "domain":
            position = afterName(position)
            if list.isWord(position, "as") { position += 1 }
            settleType(at: position, end: end)
        default:
            break
        }
    }

    private mutating func settleAlter(_ statement: Range<Int>) {
        let end = statement.upperBound
        guard list.isWord(statement.lowerBound + 1, "table") || (list.isWord(statement.lowerBound + 1, "foreign")
                                                                  && list.isWord(statement.lowerBound + 2, "table")) else { return }
        var depth = 0
        for position in statement {
            if list.isMark(position, "(") { depth += 1 }
            if list.isMark(position, ")") { depth -= 1 }
            guard depth == 0 else { continue }
            if list.isWord(position, "add") {
                var column = position + 1
                if list.isWord(column, "column") { column += 1 }
                if list.isWord(column, "if"), list.isWord(column + 1, "not"), list.isWord(column + 2, "exists") { column += 3 }
                guard list.isName(column), !(list.word(column).map(PGVocabulary.tableConstraintWords.contains) ?? false) else { continue }
                settled[column] = list.token(column)?.kind == .quotedIdentifier ? .quotedIdentifier : .identifier
                settleType(at: column + 1, end: end)
            } else if list.isWord(position, "type"), position > statement.lowerBound + 2 {
                settleType(at: position + 1, end: end)
            }
        }
    }

    /// `PREPARE name (type, …) AS …`.
    private mutating func settlePrepare(_ statement: Range<Int>) {
        let open = afterName(statement.lowerBound + 1)
        guard list.isMark(open, "(") else { return }
        let close = list.closing(open, limit: statement.upperBound)
        for start in elementStarts(open: open, close: close) {
            settleType(at: start, end: close)
        }
    }

    /// A column list (CREATE TABLE, CREATE TYPE … AS, RETURNS TABLE): each element is a name and its type, or a table
    /// constraint.
    private mutating func settleDefinitions(open: Int, end: Int) {
        let close = list.closing(open, limit: end)
        for start in elementStarts(open: open, close: close) {
            if let word = list.word(start), PGVocabulary.tableConstraintWords.contains(word) { continue }
            guard list.isName(start) else { continue }
            settled[start] = list.token(start)?.kind == .quotedIdentifier ? .quotedIdentifier : .identifier
            settleType(at: start + 1, end: close)
        }
    }

    /// A function's arguments: `[IN | OUT | INOUT | VARIADIC] [name] type [DEFAULT …]`.
    private mutating func settleArguments(open: Int, close: Int) {
        let starts = elementStarts(open: open, close: close)
        for (index, start) in starts.enumerated() {
            var position = start
            if let word = list.word(position), ["in", "out", "inout", "variadic"].contains(word) { position += 1 }
            let elementEnd = index + 1 < starts.count ? starts[index + 1] - 1 : close
            let typeOnly = typeExtent(at: position, end: elementEnd).end
            let endsThere = typeOnly >= elementEnd || list.isWord(typeOnly, "default") || list.isMark(typeOnly, "=")
            if endsThere {
                settleType(at: position, end: elementEnd)
            } else if list.isName(position) {
                settled[position] = list.token(position)?.kind == .quotedIdentifier ? .quotedIdentifier : .identifier
                settleType(at: position + 1, end: elementEnd)
            }
        }
    }

    /// Where each comma-separated element directly inside the parentheses starts.
    private func elementStarts(open: Int, close: Int) -> [Int] {
        guard close > open + 1 else { return [] }
        var starts = [open + 1]
        var depth = 0
        for position in (open + 1)..<close {
            if list.isMark(position, "(") || list.isMark(position, "[") { depth += 1 }
            if list.isMark(position, ")") || list.isMark(position, "]") { depth -= 1 }
            if depth == 0, list.isMark(position, ","), position + 1 < close { starts.append(position + 1) }
        }
        return starts
    }

    /// The position after a name, qualified or not (`orders`, `sales."Order Lines"`).
    private func afterName(_ position: Int) -> Int {
        guard list.isName(position) else { return position }
        var next = position + 1
        while list.isMark(next, "."), list.isName(next + 1) { next += 2 }
        return next
    }

    /// Colors the type written at `position`.
    private mutating func settleType(at position: Int, end: Int) {
        let extent = typeExtent(at: position, end: end)
        for qualifier in extent.qualifiers {
            settled[qualifier] = list.token(qualifier)?.kind == .quotedIdentifier ? .quotedIdentifier : .identifier
        }
        for word in extent.words {
            settled[word] = .type
        }
    }

    /// The tokens of a type name written at `position`: its words (`double precision`, `timestamp(3) with time zone`,
    /// `interval day to second`, `public.mood`), the schema before it, and where it ends (after any modifiers and
    /// array brackets).
    func typeExtent(at position: Int, end: Int) -> (words: [Int], qualifiers: [Int], end: Int) {
        guard position < end, list.isName(position) else { return ([], [], position) }
        var parts = [position]
        var next = position + 1
        while next + 1 < end, list.isMark(next, "."), list.isName(next + 1) {
            parts.append(next + 1)
            next += 2
        }
        var words = [parts[parts.count - 1]]
        if parts.count == 1, let first = list.word(position) {
            switch first {
            case "double":
                if list.isWord(next, "precision") {
                    words.append(next)
                    next += 1
                }
            case "character", "char", "nchar", "bit", "national":
                if first == "national", list.isWord(next, "character") || list.isWord(next, "char") {
                    words.append(next)
                    next += 1
                }
                if list.isWord(next, "varying") {
                    words.append(next)
                    next += 1
                }
            case "time", "timestamp":
                if list.isMark(next, "(") { next = list.closing(next, limit: end) + 1 }
                if list.isWord(next, "with") || list.isWord(next, "without"), list.isWord(next + 1, "time"), list.isWord(next + 2, "zone") {
                    words += [next, next + 1, next + 2]
                    next += 3
                }
            case "interval":
                while let field = list.word(next), ["year", "month", "day", "hour", "minute", "second", "to"].contains(field) {
                    words.append(next)
                    next += 1
                }
            default:
                break
            }
        }
        if next < end, list.isMark(next, "(") { next = min(list.closing(next, limit: end) + 1, end) }
        while next < end, list.isMark(next, "[") { next = min(list.closing(next, limit: end) + 1, end) }
        return (words, Array(parts.dropLast()), next)
    }
}

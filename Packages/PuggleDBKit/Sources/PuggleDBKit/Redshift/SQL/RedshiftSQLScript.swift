import Foundation

/// A script split into statements as Amazon Redshift runs them: a statement ends at a semicolon outside strings
/// (dollar-quoted bodies among them), quoted names and comments. A procedure's or function's body is a string, so its
/// semicolons stay inside its CREATE. Parentheses don't hold a statement open: Redshift has no statement with a semicolon
/// inside parentheses, so an unclosed one doesn't swallow the statements after it.
struct RedshiftSQLScript {
    struct Statement: Hashable, Sendable {
        /// From its first token to its last, comments before and after it and its semicolon left out.
        var range: NSRange
        /// Its semicolon's location, when it has one.
        var semicolon: Int?
        /// The 1-based line it starts on.
        var line: Int
        /// The indexes of its tokens in the script's (`first...last`, comments between them included).
        var tokens: ClosedRange<Int>

        /// Where it ends, with its semicolon.
        var end: Int { semicolon.map { $0 + 1 } ?? NSMaxRange(range) }
    }

    let source: RedshiftSQLSource
    let statements: [Statement]
    /// Where each line starts, from line 1.
    private let lineStarts: [Int]

    init(_ text: String, reading: RedshiftSQLSource.Reading = .redshift) {
        self.init(source: RedshiftSQLSource(text, reading: reading))
    }

    init(source: RedshiftSQLSource) {
        self.source = source
        var starts = [0]
        let units = source.units
        for index in units.indices {
            if units[index] == 10 || (units[index] == 13 && (index + 1 == units.count || units[index + 1] != 10)) { starts.append(index + 1) }
        }
        lineStarts = starts
        var found: [Statement] = []
        var first: Int?
        var last: Int?
        for (index, token) in source.tokens.enumerated() where token.kind != .comment {
            if source.isMark(token, ";") {
                if let first, let last {
                    let start = source.tokens[first].location
                    found.append(Statement(range: NSRange(location: start, length: source.tokens[last].end - start), semicolon: token.location,
                                           line: Self.line(at: start, starts: starts), tokens: first...last))
                }
                first = nil
                last = nil
                continue
            }
            if first == nil { first = index }
            last = index
        }
        if let first, let last {
            let start = source.tokens[first].location
            found.append(Statement(range: NSRange(location: start, length: source.tokens[last].end - start), semicolon: nil,
                                   line: Self.line(at: start, starts: starts), tokens: first...last))
        }
        statements = found
    }

    /// The 1-based line of a location.
    func line(at location: Int) -> Int { Self.line(at: location, starts: lineStarts) }

    private static func line(at location: Int, starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= location { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }

    var sqlStatements: [SQLStatement] {
        statements.map { SQLStatement(range: $0.range, text: source.text($0.range), line: $0.line) }
    }

    /// The code tokens of a statement.
    func codeTokens(of statement: Statement) -> [RedshiftSQLSource.Token] {
        source.tokens[statement.tokens].filter { $0.kind != .comment }
    }

    /// The statement the cursor is in (its semicolon included), or the one just before it on its line with only spaces
    /// and a comment between, or the one just after it with only spaces between; nil elsewhere.
    func statementIndex(at location: Int) -> Int? {
        if let index = statements.firstIndex(where: { location >= $0.range.location && location <= $0.end }) { return index }
        if let index = statements.lastIndex(where: { $0.end <= location }) {
            let end = statements[index].end
            let between = source.text(NSRange(location: end, length: location - end))
            let onlyComments = source.tokens.filter { $0.end > end && $0.location < location }.allSatisfy { $0.kind == .comment }
            if onlyComments, !between.contains(where: \.isNewline) { return index }
        }
        if let index = statements.firstIndex(where: { $0.range.location >= location }) {
            let between = source.text(NSRange(location: location, length: statements[index].range.location - location))
            if between.allSatisfy({ $0 == " " || $0 == "\t" }) { return index }
        }
        return nil
    }

    // MARK: Parameters

    /// The parameters the script sends, in order, as token indexes: `$1` and `:name`, except in a PREPARE, whose `$1`
    /// are its own.
    var parameterIndexes: [Int] {
        var indexes: [Int] = []
        for statement in statements {
            let code = codeTokens(of: statement)
            if let first = code.first, source.isWord(first, "prepare") { continue }
            indexes += statement.tokens.filter { source.tokens[$0].kind == .parameter }
        }
        return indexes
    }

    /// The parameters' names, in the order the console asks for them: `$1` up to the highest position used, then each
    /// `:name` once, in order of first use (names compared ignoring case).
    var parameterNames: [String] {
        let texts = parameterIndexes.map { source.text(of: source.tokens[$0]) }
        let highest = texts.compactMap { $0.hasPrefix("$") ? Int($0.dropFirst()) : nil }.max() ?? 0
        var named: [String] = []
        for text in texts where text.hasPrefix(":") {
            if !named.contains(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) { named.append(text) }
        }
        return (0..<highest).map { "$\($0 + 1)" } + named
    }

    /// The SQL to send and its parameters in the order Redshift numbers them, from values by name: `$1`, `$2`… as
    /// written, with the values given for them, then each `:name` written as the next number after the highest `$n`
    /// (the same name, the same number). A value is looked up by the name as written, then without its `$` or `:`, then
    /// ignoring case; nil (NULL) when none was given. Each goes as text, for Redshift to convert where it's used.
    func prepared(values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        let indexes = parameterIndexes
        let whole = source.text(NSRange(location: 0, length: source.units.count))
        guard !indexes.isEmpty else { return (whole, []) }
        func value(_ name: String) -> String? {
            if let given = values[name] { return given }
            let bare = String(name.dropFirst())
            if let given = values[bare] { return given }
            let match = values.first { $0.key.caseInsensitiveCompare(name) == .orderedSame || $0.key.caseInsensitiveCompare(bare) == .orderedSame }
            return match?.value ?? nil
        }
        let texts = indexes.map { source.text(of: source.tokens[$0]) }
        let highest = texts.compactMap { $0.hasPrefix("$") ? Int($0.dropFirst()) : nil }.max() ?? 0
        var parameters = (0..<highest).map { RelationalParameter(value: value("$\($0 + 1)")) }
        var numbers: [String: Int] = [:]
        var sql = ""
        var position = 0
        for (index, text) in zip(indexes, texts) where text.hasPrefix(":") {
            let key = text.lowercased()
            let number: Int
            if let known = numbers[key] {
                number = known
            } else {
                number = highest + numbers.count + 1
                numbers[key] = number
                parameters.append(RelationalParameter(name: text, value: value(text)))
            }
            let token = source.tokens[index]
            sql += source.text(NSRange(location: position, length: token.location - position)) + "$\(number)"
            position = token.end
        }
        sql += source.text(NSRange(location: position, length: source.units.count - position))
        return (sql, parameters)
    }

    // MARK: Filter clauses

    /// Why a filter's WHERE or ORDER BY text can't go into a statement as it is (the problem nearest its start), with its
    /// range: a quote, body or comment that isn't closed, a comment to the line's end, a semicolon, or a parenthesis or
    /// bracket that doesn't pair up; nil when it may.
    static func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        let source = RedshiftSQLSource(text)
        var problems: [(message: String, range: NSRange)] = []
        var open: [RedshiftSQLSource.Token] = []
        for token in source.tokens {
            if token.isUnterminated {
                problems.append(unclosed(token, in: source))
                continue
            }
            if token.kind == .comment, !source.text(of: token).hasPrefix("/*") {
                problems.append(("A comment that runs to the line’s end would hide the rest of the statement: write /* … */ instead.", token.range))
            } else if source.isMark(token, ";") {
                problems.append(("A semicolon would end the statement here.", token.range))
            } else if source.isMark(token, "(") || source.isMark(token, "[") {
                open.append(token)
            } else if source.isMark(token, ")") || source.isMark(token, "]") {
                let closer = source.text(of: token)
                let what = closer == ")" ? "parenthesis" : "bracket"
                if let opener = open.popLast() {
                    if (source.text(of: opener) == "(") != (closer == ")") { problems.append(("This \(what) doesn’t match.", token.range)) }
                } else {
                    problems.append(("This \(what) closes nothing.", token.range))
                }
            }
        }
        for token in open {
            problems.append(("This \(source.text(of: token) == "(" ? "parenthesis" : "bracket") isn’t closed.", token.range))
        }
        return problems.min { $0.range.location < $1.range.location }
    }

    /// What a quote, body or comment that runs to the end needs, with the range of its opening.
    private static func unclosed(_ token: RedshiftSQLSource.Token, in source: RedshiftSQLSource) -> (message: String, range: NSRange) {
        let text = source.text(of: token)
        switch token.kind {
        case .comment:
            return ("This comment isn’t closed: it needs */ at its end.", NSRange(location: token.location, length: 2))
        case .quoted:
            return ("This quoted name isn’t closed: it needs a \" at its end.", NSRange(location: token.location, length: 1))
        default:
            if source.isDollarQuoted(token) {
                let tag = String(text.dropFirst().prefix { $0 != "$" })
                return ("This dollar-quoted string isn’t closed: it needs $\(tag)$ at its end.", NSRange(location: token.location, length: tag.utf16.count + 2))
            }
            let opening = NSRange(location: token.location, length: source.units[token.location] == 39 ? 1 : 2)
            if text.contains("\\'") {
                return ("This string isn’t closed: Redshift reads \\' as a quote inside a string, so write \\\\ for a backslash.", opening)
            }
            return ("This string isn’t closed: it needs a ' at its end.", opening)
        }
    }
}

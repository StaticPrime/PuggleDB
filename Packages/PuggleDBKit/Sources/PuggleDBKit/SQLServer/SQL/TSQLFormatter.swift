import Foundation

/// Lays T-SQL out to read.
///
/// - Keywords in capitals; names, functions, types, literals and comments as written.
/// - Each statement on lines of its own; one blank line kept where the script had blank lines between statements.
/// - A query’s clauses on lines of their own: SELECT, INTO, FROM and each JOIN or APPLY, WHERE, GROUP BY, HAVING, ORDER BY,
///   OFFSET, FOR, OPTION, UNION and its kind; INSERT’s VALUES, SELECT and OUTPUT; UPDATE’s SET; MERGE’s USING, ON and each
///   WHEN; a WITH’s common table expressions. AND and OR of a WHERE or HAVING start lines of their own (not BETWEEN’s
///   AND); long select lists, SET lists and several VALUES rows go an item to a line.
/// - Subqueries indented inside their parentheses, and a table’s columns one to a line.
/// - Blocks, TRY … CATCH, IF … ELSE and WHILE indented; a procedure’s, function’s, trigger’s or view’s AS on a line of
///   its own before its body.
/// - `GO` lines and SQLCMD commands kept as they are, on lines of their own.
///
/// Text with an unfinished string, name or comment, or unbalanced parentheses, comes back as it was, and so does any
/// layout that wouldn’t read back as the same tokens.
struct TSQLFormatter {
    private let source: TSQLSource
    private let list: TSQLTokenList
    /// The color of every source token, for telling keywords from names.
    private let kinds: [RelationalTokenKind]
    private var writer = Writer()
    /// The next source token (comment, directive or T-SQL) not written yet.
    private var nextSourceToken = 0
    /// The last T-SQL token written, by position.
    private var lastWritten: Int?
    /// A line comment or a directive was just written: what follows starts a line.
    private var mustBreak = false

    /// The width past which lists go an item to a line.
    private static let width = 80

    /// `sql` laid out, or as it was when it can’t be laid out safely.
    static func format(_ sql: String) -> String {
        let source = TSQLSource(sql)
        guard !source.tokens.contains(where: \.isUnterminated), isBalanced(source) else { return sql }
        var formatter = TSQLFormatter(source)
        let formatted = formatter.run()
        guard formatter.matches(formatted) else { return sql }
        return formatted
    }

    private init(_ source: TSQLSource) {
        self.source = source
        list = TSQLTokenList(source)
        kinds = TSQLTokenClassifier.tokens(in: source.text(NSRange(location: 0, length: source.units.count))).map(\.kind)
    }

    private static func isBalanced(_ source: TSQLSource) -> Bool {
        var depth = 0
        for token in source.tokens {
            if source.isMark(token, "(") { depth += 1 }
            if source.isMark(token, ")") {
                depth -= 1
                if depth < 0 { return false }
            }
        }
        return depth == 0
    }

    // MARK: Statements

    private mutating func run() -> String {
        let parser = TSQLStatementParser(list: list)
        for batch in list.batches {
            for statement in parser.statements(in: batch) {
                begin(statement, indent: 0)
                self.statement(statement, indent: 0)
            }
        }
        flush(upTo: source.tokens.count, indent: 0)
        var text = writer.finish()
        if let last = source.units.last, last == 0x0A || last == 0x0D { text += "\n" }
        return text
    }

    /// Before a statement: the comments and directives ahead of it, and a blank line where the script had one (not right
    /// after BEGIN, TRY, CATCH or AS).
    private mutating func begin(_ statement: TSQLStatement, indent: Int) {
        let position = statement.positions.lowerBound
        flush(upTo: list.significant[position], indent: indent)
        let afterOpening = lastWritten.map { ["begin", "try", "catch", "as"].contains(list.word($0) ?? "") } ?? true
        if writer.hasContent, !afterOpening, hasBlankLine(before: position) { writer.blankLine() }
    }

    /// Whether the script had a blank line right before the token at `position`.
    private func hasBlankLine(before position: Int) -> Bool {
        guard let token = list.token(position) else { return false }
        let index = list.significant[position]
        guard index > 0 else { return false }
        return hasBlankBefore(token.range.location, after: source.tokens[index - 1].end)
    }

    private mutating func statement(_ statement: TSQLStatement, indent: Int, sameLine: Bool = false) {
        if !sameLine { newLine(indent) }
        switch statement.kind {
        case .simple, .label:
            simple(statement, indent: indent)
        case .block:
            let body = statement.children.first?.positions.lowerBound ?? statement.endPosition ?? statement.positions.upperBound
            inline(statement.positions.lowerBound..<body, indent: indent)
            children(statement.children, indent: indent + 1)
            if let end = statement.endPosition {
                newLine(indent)
                inline(end..<statement.positions.upperBound, indent: indent)
            }
        case .tryCatch:
            let start = statement.positions.lowerBound
            inline(start..<(start + 2), indent: indent)
            children(statement.children, indent: indent + 1)
            if let tryEnd = statement.tryEndPosition {
                newLine(indent)
                inline(tryEnd..<(statement.elsePosition ?? statement.endPosition ?? statement.positions.upperBound), indent: indent)
            }
            if let catchStart = statement.elsePosition {
                newLine(indent)
                inline(catchStart..<(catchStart + 2), indent: indent)
                children(statement.otherChildren, indent: indent + 1)
                if let end = statement.endPosition {
                    newLine(indent)
                    inline(end..<statement.positions.upperBound, indent: indent)
                }
            } else if statement.tryEndPosition == nil {
                inline((start + 2)..<statement.positions.upperBound, indent: indent)
            }
        case .conditional, .loop:
            let start = statement.positions.lowerBound
            let condition = statement.condition ?? (start + 1)..<(start + 1)
            inline(start..<condition.upperBound, indent: indent)
            if let body = statement.children.first { branch(body, indent: indent) }
            if let elsePosition = statement.elsePosition {
                newLine(indent)
                emit(elsePosition, indent: indent)
                if let body = statement.otherChildren.first {
                    if body.kind == .conditional {
                        self.statement(body, indent: indent, sameLine: true)
                    } else {
                        branch(body, indent: indent)
                    }
                }
            }
            let covered = max(statement.otherChildren.last?.positions.upperBound ?? 0, statement.children.last?.positions.upperBound ?? 0, condition.upperBound,
                              (statement.elsePosition ?? 0) + 1)
            if covered < statement.positions.upperBound { inline(covered..<statement.positions.upperBound, indent: indent) }
        case .module:
            module(statement, indent: indent)
        }
    }

    /// An IF’s, ELSE’s or WHILE’s statement: a block starts a line at the same indent, anything else one deeper.
    private mutating func branch(_ body: TSQLStatement, indent: Int) {
        let isBlock = body.kind == .block || body.kind == .tryCatch
        statement(body, indent: isBlock ? indent : indent + 1)
    }

    private mutating func children(_ statements: [TSQLStatement], indent: Int) {
        for child in statements {
            begin(child, indent: indent)
            statement(child, indent: indent)
        }
    }

    /// A procedure, function, trigger or view: its header, AS on a line of its own, and its body.
    private mutating func module(_ statement: TSQLStatement, indent: Int) {
        let start = statement.positions.lowerBound
        guard let body = statement.bodyStart, !statement.children.isEmpty else {
            inline(start..<statement.positions.upperBound, indent: indent)
            return
        }
        let isSchema = list.word(start + 1) == "schema" || list.word(start + 3) == "schema"
        let headerEnd = isSchema ? body : body - 1
        inline(start..<headerEnd, indent: indent)
        if !isSchema {
            newLine(indent)
            emit(body - 1, indent: indent)
        }
        children(statement.children, indent: indent)
    }

    // MARK: Simple statements

    /// A statement laid out by its clauses.
    private mutating func simple(_ statement: TSQLStatement, indent: Int) {
        let range = statement.positions
        let keyword = statement.mainKeyword ?? statement.keyword
        switch statement.keyword {
        case "select", "insert", "update", "delete", "merge", "with":
            query(range, indent: indent, keyword: keyword)
        case "create" where list.isWord(range.lowerBound + 1, "table"):
            tableDefinition(range, indent: indent)
        case "declare" where range.contains(where: { list.isWord($0, "table") }):
            tableDefinition(range, indent: indent)
        default:
            if list.isMark(range.lowerBound, "("), list.isWord(range.lowerBound + 1, "select") {
                query(range, indent: indent, keyword: "select")
            } else {
                inline(range, indent: indent)
            }
        }
    }

    /// The words that start a clause of a query on a line of its own, by the query’s kind.
    private static let clauseWords: Set<String> = [
        "from", "where", "group", "having", "order", "option", "union", "except", "intersect", "into", "values", "output", "set", "using", "when",
        "offset", "window",
    ]

    /// The words of a join, which starts a line of its own.
    private static let joinWords: Set<String> = ["join", "inner", "left", "right", "full", "cross", "outer"]

    /// A query (SELECT, INSERT, UPDATE, DELETE, MERGE, with any common table expressions), its clauses on lines of their
    /// own, subqueries indented.
    private mutating func query(_ range: Range<Int>, indent: Int, keyword: String) {
        var position = range.lowerBound
        var clause = list.word(position) ?? ""
        var caseDepth = 0
        var betweenPending = false
        var previousWord: String?
        var seenFrom = false
        let kind = keyword
        while position < range.upperBound {
            let word = list.word(position)
            if list.isMark(position, "(") {
                let close = list.closing(position, limit: range.upperBound)
                parenthesized(position, close: close, indent: indent)
                position = min(close + 1, range.upperBound)
                previousWord = nil
                continue
            }
            if let word {
                if word == "case" { caseDepth += 1 }
                if word == "end", caseDepth > 0 { caseDepth -= 1 }
            }
            if let word, caseDepth == 0, position > range.lowerBound {
                var breakIndent: Int?
                switch word {
                case "from":
                    // DELETE FROM t and a FROM right after SELECT’s list keep their place; other FROMs start clauses.
                    if !(kind == "delete" && previousWord == "delete") && !(previousWord == "top") {
                        breakIndent = indent
                        seenFrom = true
                    }
                case "where", "group", "having", "option", "output", "using", "offset", "window":
                    breakIndent = indent
                case "order":
                    breakIndent = list.isWord(position + 1, "by") ? indent : nil
                case "union", "except", "intersect":
                    breakIndent = indent
                case "into":
                    breakIndent = (kind == "select" || kind == "with") && !seenFrom ? indent : nil
                case "values":
                    breakIndent = previousWord == "default" || kind == "merge" ? nil : indent
                case "set":
                    breakIndent = previousWord == "update" ? nil : indent
                case "when":
                    breakIndent = kind == "merge" ? indent : nil
                case "on":
                    breakIndent = kind == "merge" && clause == "using" ? indent : nil
                case "select", "insert", "update", "delete", "merge", "exec", "execute":
                    // A query after a set operator, an INSERT’s rows, a WITH’s main statement, MERGE’s action.
                    if previousWord == "then" {
                        breakIndent = indent + 1
                    } else if ["union", "all", "except", "intersect"].contains(previousWord ?? "") {
                        breakIndent = indent
                    } else if word == "select" || word == "exec" || word == "execute" || clause == "with" || list.isMark(position - 1, ")") {
                        breakIndent = indent
                    }
                case "for":
                    breakIndent = ["xml", "json", "browse"].contains(list.word(position + 1) ?? "") ? indent : nil
                case "and", "or":
                    if betweenPending, word == "and" {
                        betweenPending = false
                    } else if ["where", "having"].contains(clause) {
                        breakIndent = indent + 1
                    }
                default:
                    if Self.joinWords.contains(word), !Self.joinWords.contains(previousWord ?? ""), isJoinStart(position) {
                        breakIndent = indent
                    }
                }
                if word == "between" { betweenPending = true }
                if let breakIndent {
                    newLine(breakIndent)
                    if Self.clauseWords.contains(word) || ["select", "insert", "update", "delete", "merge"].contains(word) { clause = word }
                }
            }
            emit(position, indent: indent)
            // Common table expressions start lines of their own.
            if clause == "with", caseDepth == 0, list.isMark(position, ","), position + 1 < range.upperBound {
                newLine(indent)
                position += 1
                previousWord = nil
                continue
            }
            // Several VALUES rows go a row to a line.
            if word == "values", kind != "merge", let end = listEnd(after: position, in: range), position + 1 < end,
               ((position + 1)..<end).contains(where: { list.isMark($0, ",") && list.isMark($0 + 1, "(") }) || isLong((position + 1)..<end) {
                position = itemsPerLine((position + 1)..<end, indent: indent + 1)
                previousWord = nil
                continue
            }
            // A long list after SELECT, SET or ORDER BY goes an item to a line.
            if let word, caseDepth == 0, ["select", "set", "by"].contains(word) || (word == "distinct" && previousWord == "select") {
                if word == "by", !["order", "group"].contains(previousWord ?? "") {
                    // PARTITION BY and the like stay inline.
                } else if word == "select", list.isWord(position + 1, "distinct") || list.isWord(position + 1, "top") {
                    // The list starts after DISTINCT or TOP.
                } else if let end = listEnd(after: position, in: range), isLong(position + 1..<end) {
                    position = itemsPerLine(position + 1..<end, indent: indent + 1)
                    previousWord = nil
                    continue
                }
            }
            if word == "top", list.isMark(position + 1, "(") {
                let close = list.closing(position + 1, limit: range.upperBound)
                inline((position + 1)..<min(close + 1, range.upperBound), indent: indent)
                position = close + 1
                previousWord = "top"
                if list.isWord(position, "percent") || list.isWord(position, "with") {
                    continue
                }
                if let end = listEnd(after: position - 1, in: range), position < end, isLong(position..<end) {
                    position = itemsPerLine(position..<end, indent: indent + 1)
                    previousWord = nil
                }
                continue
            }
            previousWord = word ?? (list.isMark(position, ")") ? ")" : nil)
            position += 1
        }
    }

    /// Whether a join word at `position` starts a join (not `LEFT(…)`).
    private func isJoinStart(_ position: Int) -> Bool {
        var current = position
        while let word = list.word(current), Self.joinWords.contains(word) {
            if word == "join" { return true }
            current += 1
        }
        return list.isWord(current, "apply")
    }

    /// Where a list starting after `position` ends: at the next clause word, at depth 0.
    private func listEnd(after position: Int, in range: Range<Int>) -> Int? {
        var current = position + 1
        var caseDepth = 0
        while current < range.upperBound {
            if list.isMark(current, "(") {
                current = list.closing(current, limit: range.upperBound) + 1
                continue
            }
            if list.isMark(current, ";") { return current }
            if let word = list.word(current) {
                if word == "case" { caseDepth += 1 }
                if word == "end", caseDepth > 0 { caseDepth -= 1 }
                if caseDepth == 0, Self.clauseWords.contains(word) || Self.joinWords.contains(word) || word == "select" { return current }
            }
            current += 1
        }
        return range.upperBound
    }

    /// Writes a list an item to a line (breaking after each comma at depth 0), and returns where it ends.
    private mutating func itemsPerLine(_ range: Range<Int>, indent: Int) -> Int {
        var position = range.lowerBound
        newLine(indent)
        while position < range.upperBound {
            if list.isMark(position, "(") {
                let close = list.closing(position, limit: range.upperBound)
                parenthesized(position, close: close, indent: indent)
                position = min(close + 1, range.upperBound)
                continue
            }
            emit(position, indent: indent)
            if list.isMark(position, ","), position + 1 < range.upperBound { newLine(indent) }
            position += 1
        }
        return range.upperBound
    }

    /// Whether a stretch is too long for one line.
    private func isLong(_ range: Range<Int>) -> Bool {
        guard !range.isEmpty else { return false }
        var length = 0
        for position in range {
            length += (list.token(position)?.range.length ?? 0) + 1
            if length > Self.width { return true }
        }
        return false
    }

    /// Parentheses: a subquery indented inside them, several VALUES rows a row to a line, anything else on the line.
    private mutating func parenthesized(_ open: Int, close: Int, indent: Int) {
        let first = open + 1
        if list.isWord(first, "select") || (list.isWord(first, "with") && TSQLStatementParser(list: list).startsCommonTableExpression(at: first)) {
            emit(open, indent: indent)
            newLine(indent + 1)
            query(first..<close, indent: indent + 1, keyword: list.word(first) ?? "select")
            newLine(indent)
            if close < list.count { emit(close, indent: indent) }
            return
        }
        inline(open..<min(close + 1, list.count), indent: indent)
    }

    /// A CREATE TABLE’s or a table variable’s columns, one to a line.
    private mutating func tableDefinition(_ range: Range<Int>, indent: Int) {
        guard let open = range.first(where: { list.isMark($0, "(") }) else {
            inline(range, indent: indent)
            return
        }
        let close = list.closing(open, limit: range.upperBound)
        inline(range.lowerBound..<(open + 1), indent: indent)
        newLine(indent + 1)
        var position = open + 1
        while position < close {
            if list.isMark(position, "(") {
                let inner = list.closing(position, limit: close)
                inline(position..<min(inner + 1, close), indent: indent + 1)
                position = inner + 1
                continue
            }
            emit(position, indent: indent + 1)
            if list.isMark(position, ","), position + 1 < close { newLine(indent + 1) }
            position += 1
        }
        newLine(indent)
        if close < range.upperBound {
            inline(close..<range.upperBound, indent: indent)
        }
    }

    /// Tokens on the current line, subqueries still indented.
    private mutating func inline(_ range: Range<Int>, indent: Int) {
        var position = range.lowerBound
        while position < range.upperBound {
            if list.isMark(position, "("), list.isWord(position + 1, "select") {
                let close = list.closing(position, limit: range.upperBound)
                parenthesized(position, close: close, indent: indent)
                position = min(close + 1, range.upperBound)
                continue
            }
            emit(position, indent: indent)
            position += 1
        }
    }

    // MARK: Tokens

    /// Starts a line at `indent`, unless the current one is still empty; comments on the line so far stay on it.
    private mutating func newLine(_ indent: Int) {
        flushTrailingComments()
        writer.startLine(indent: indent)
        mustBreak = false
    }

    /// Writes the comments that follow the last token on its line in the script.
    private mutating func flushTrailingComments() {
        while nextSourceToken < source.tokens.count, nextSourceToken > 0 {
            let token = source.tokens[nextSourceToken]
            guard token.kind == .comment, writer.hasContent, !writer.isLineEmpty,
                  !containsLineBreak(from: source.tokens[nextSourceToken - 1].end, to: token.range.location) else { return }
            writer.append(source.text(of: token), space: true)
            nextSourceToken += 1
        }
    }

    /// Writes the T-SQL token at `position`, after the comments and directives before it.
    private mutating func emit(_ position: Int, indent: Int) {
        let index = list.significant[position]
        flush(upTo: index, indent: indent)
        if mustBreak {
            // A statement carries on one level deeper after a comment that ended its line.
            writer.startLine(indent: writer.currentIndent == indent ? indent + 1 : writer.currentIndent)
            mustBreak = false
        }
        let token = source.tokens[index]
        var text = source.text(of: token)
        if token.kind == .word, kinds[index] == .keyword { text = text.uppercased() }
        writer.append(text, space: lastWritten.map { space(between: $0, and: position) } ?? false)
        lastWritten = position
        nextSourceToken = index + 1
    }

    /// Writes the comments and directives from the next unwritten source token up to `index`.
    private mutating func flush(upTo index: Int, indent: Int) {
        while nextSourceToken < index {
            let token = source.tokens[nextSourceToken]
            defer { nextSourceToken += 1 }
            guard token.kind == .comment || token.kind == .directive else { continue }
            let text = source.text(of: token)
            if token.kind == .directive {
                writer.startLine(indent: 0)
                // GO in capitals, like the keywords.
                writer.append(token.isGo ? "GO" + text.dropFirst(2) : text, space: false)
                mustBreak = true
                continue
            }
            // A comment on the line of what came before stays there; one on a line of its own keeps a line of its own.
            let previousEnd = nextSourceToken > 0 ? source.tokens[nextSourceToken - 1].end : 0
            let onItsOwnLine = nextSourceToken == 0 || containsLineBreak(from: previousEnd, to: token.range.location) || !writer.hasContent
            if onItsOwnLine {
                if writer.hasContent, hasBlankBefore(token.range.location, after: previousEnd) { writer.blankLine() }
                if !writer.isLineEmpty { writer.startLine(indent: indent) }
                writer.append(text, space: false)
            } else {
                writer.append(text, space: true)
            }
            let isLineComment = text.hasPrefix("--")
            // What follows a comment that ends its line in the script starts a line too.
            let next = nextSourceToken + 1 < source.tokens.count ? source.tokens[nextSourceToken + 1].range.location : source.units.count
            mustBreak = isLineComment || containsLineBreak(from: token.end, to: next)
        }
    }

    private func containsLineBreak(from start: Int, to end: Int) -> Bool {
        guard start < end else { return false }
        return source.units[start..<min(end, source.units.count)].contains { $0 == 0x0A || $0 == 0x0D }
    }

    private func hasBlankBefore(_ location: Int, after end: Int) -> Bool {
        guard end < location else { return false }
        return source.units[end..<location].reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) } >= 2
    }

    /// Whether a space goes between two T-SQL tokens on a line.
    private func space(between first: Int, and second: Int) -> Bool {
        if list.isMark(first, "(") || list.isMark(first, ".") || list.isMark(first, "::") || list.isMark(first, "{") { return false }
        if list.isMark(second, ")") || list.isMark(second, ",") || list.isMark(second, ";") || list.isMark(second, ".") || list.isMark(second, "::")
            || list.isMark(second, "}") {
            return false
        }
        if list.isMark(second, ":") || list.isMark(first, ":") { return sourceHasSpace(first, second) }
        if isUnary(first) { return false }
        if list.isMark(second, "(") {
            guard let previous = list.token(first) else { return false }
            switch previous.kind {
            case .word:
                let index = list.significant[first]
                if list.isWord(first, "table") { return true }
                if kinds[index] == .function || kinds[index] == .type { return false }
                let word = list.word(first) ?? ""
                if TSQLVocabulary.functionKeywords.contains(word) || TSQLVocabulary.typeNames.contains(word) { return sourceHasSpace(first, second) }
                // Reserved keywords take a space before `(`: IN (…), VALUES (…), OVER (…); others keep the script’s.
                if kinds[index] == .keyword, TSQLVocabulary.reservedKeywords.contains(word) { return true }
                return sourceHasSpace(first, second)
            case .bracketed, .quoted, .variable, .sqlcmdVariable:
                return sourceHasSpace(first, second)
            default:
                return true
            }
        }
        return true
    }

    /// Whether the script had white space between two tokens.
    private func sourceHasSpace(_ first: Int, _ second: Int) -> Bool {
        guard let a = list.token(first), let b = list.token(second) else { return true }
        return a.end < b.range.location
    }

    /// Whether the `-`, `+` or `~` at `position` is a sign rather than an operator between two values.
    private func isUnary(_ position: Int) -> Bool {
        guard list.isMark(position, "-") || list.isMark(position, "+") || list.isMark(position, "~") else { return false }
        guard let previous = list.token(position - 1) else { return true }
        switch previous.kind {
        case .operator: return true
        case .punctuation: return !list.isMark(position - 1, ")") && !list.isMark(position - 1, "}")
        case .word:
            let word = list.word(position - 1) ?? ""
            return kinds[list.significant[position - 1]] == .keyword && !TSQLVocabulary.valueKeywords.contains(word) && word != "null" && word != "end"
        default: return false
        }
    }

    // MARK: Checking

    /// Whether the laid-out text reads back as the same tokens, keywords aside from their case.
    private func matches(_ formatted: String) -> Bool {
        let output = TSQLSource(formatted)
        guard output.tokens.count == source.tokens.count else { return false }
        for (index, (original, laidOut)) in zip(source.tokens, output.tokens).enumerated() {
            guard original.kind == laidOut.kind, original.directive.map(Self.directiveKind) == laidOut.directive.map(Self.directiveKind) else { return false }
            var text = source.text(of: original)
            if original.kind == .word, kinds[index] == .keyword { text = text.uppercased() }
            if original.kind == .directive {
                guard text.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(output.text(of: laidOut).trimmingCharacters(in: .whitespaces)) == .orderedSame
                else { return false }
            } else if text != output.text(of: laidOut) {
                return false
            }
        }
        return true
    }

    private static func directiveKind(_ directive: TSQLToken.Directive) -> Int {
        switch directive {
        case .go: 0
        case .command: 1
        case .shell: 2
        }
    }
}

// MARK: Writer

/// Lines of laid-out text being written.
private struct Writer {
    private var lines: [String] = []
    private var line = ""
    private var indent = 0
    private var blankPending = false

    /// Whether anything was written.
    var hasContent: Bool { !lines.isEmpty || !line.isEmpty }
    /// Whether the current line is still empty.
    var isLineEmpty: Bool { line.isEmpty }
    /// The indent the current line has, or will have.
    var currentIndent: Int { indent }

    /// Ends the current line (when it has anything) and makes the next one start at `indent`.
    mutating func startLine(indent: Int) {
        if !line.isEmpty {
            lines.append(line)
            line = ""
        }
        self.indent = indent
    }

    /// Puts one blank line before what’s written next.
    mutating func blankLine() {
        if hasContent { blankPending = true }
    }

    /// Writes text on the current line: after a space, or first on the line after its indent.
    mutating func append(_ text: String, space: Bool) {
        if line.isEmpty {
            if blankPending, !lines.isEmpty, lines.last?.isEmpty == false {
                lines.append("")
            }
            blankPending = false
            line = String(repeating: "    ", count: indent) + text
        } else {
            line += (space ? " " : "") + text
        }
    }

    /// The text, its trailing spaces gone.
    mutating func finish() -> String {
        startLine(indent: 0)
        return lines.map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }.joined(separator: "\n")
    }
}

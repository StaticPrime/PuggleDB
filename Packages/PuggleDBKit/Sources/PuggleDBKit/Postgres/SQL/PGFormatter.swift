import Foundation

/// Lays SQL out to read: keywords in upper case, each clause of a query on a line of its own (SELECT, FROM and each
/// JOIN, WHERE, GROUP BY, HAVING, ORDER BY, LIMIT, UNION, INSERT INTO, VALUES, UPDATE, SET, DELETE FROM, RETURNING,
/// ON CONFLICT, WITH), AND and OR of a condition starting lines of their own, a long select list or SET one item to a
/// line, several VALUES rows a row to a line, sub-queries indented inside their parentheses, and a CREATE TABLE's
/// columns one to a line. Statements other than queries keep to one line, keywords in upper case and spacing evened
/// out. Names, literals, types and comments keep their text, and dollar-quoted bodies and COPY's data are left as
/// they are. Text with an unfinished string, quoted name or comment, or unbalanced parentheses, comes back as it was,
/// and so does any formatting that wouldn't read back as the same tokens.
struct PGFormatter {
    private let source: PGSource
    private let list: PGTokenList
    private let kinds: [PostgresSQL.TokenKind]
    /// Comments by the significant position they come before.
    private var comments: [Int: [PGToken]] = [:]
    /// Comments on the line of the significant position they follow.
    private var trailingComments: [Int: [PGToken]] = [:]
    /// Where the statement being laid out starts.
    private var statementStart = 0
    private var writer = Writer()

    static func format(_ sql: String) -> String {
        let source = PGSource(sql)
        guard !source.tokens.contains(where: \.isUnterminated), isBalanced(source) else { return sql }
        var formatter = PGFormatter(source: source)
        let formatted = formatter.run()
        // Only spacing and the case of keywords may change.
        guard sameTokens(source, PGSource(formatted)) else { return sql }
        return formatted
    }

    private init(source: PGSource) {
        self.source = source
        list = PGTokenList(source)
        kinds = PGTokenClassifier.kinds(list)
    }

    // MARK: Statements

    private mutating func run() -> String {
        var output: [String] = []
        var tokenIndex = 0
        let tokens = source.tokens
        var previousEnd: Int?
        /// Comments up to `location`: on the line of what came before when they started there, else lines of their own.
        func comments(before location: Int) -> [String] {
            var lines: [String] = []
            while tokenIndex < tokens.count, tokens[tokenIndex].end <= location {
                let comment = tokens[tokenIndex]
                tokenIndex += 1
                guard comment.kind == .comment else { continue }
                let text = source.text(of: comment)
                if let previousEnd, !hasLineBreak(from: previousEnd, to: comment.range.location), lines.isEmpty, !output.isEmpty {
                    output[output.count - 1] += " " + text
                } else {
                    lines.append(text)
                }
                previousEnd = comment.end
            }
            return lines
        }
        for range in list.statementRanges {
            guard let first = list.token(range.lowerBound), let lastToken = list.token(range.upperBound - 1) else { continue }
            let leading = comments(before: first.range.location)
            // COPY's data goes on the lines right after its statement.
            if !output.isEmpty, first.kind != .copyData { output.append("") }
            output += leading
            self.comments = [:]
            trailingComments = [:]
            var pending: [PGToken] = []
            for position in range {
                guard let token = list.token(position) else { continue }
                while tokenIndex < tokens.count, tokens[tokenIndex].range.location < token.range.location {
                    let comment = tokens[tokenIndex]
                    tokenIndex += 1
                    guard comment.kind == .comment else { continue }
                    // A comment on the line of the token before it goes with that token.
                    if pending.isEmpty, position > range.lowerBound, let previous = list.token(position - 1),
                       !hasLineBreak(from: previous.end, to: comment.range.location) {
                        trailingComments[position - 1, default: []].append(comment)
                    } else {
                        pending.append(comment)
                    }
                }
                if tokenIndex < tokens.count, tokens[tokenIndex].range == token.range { tokenIndex += 1 }
                if !pending.isEmpty {
                    self.comments[position] = pending
                    pending = []
                }
            }
            if lastToken.kind == .copyData || range.contains(where: { list.token($0)?.kind == .copyData }) {
                output.append(source.text(NSRange(location: first.range.location, length: lastToken.end - first.range.location)))
            } else {
                writer = Writer()
                statementStart = range.lowerBound
                statement(range)
                output.append(writer.text)
            }
            previousEnd = lastToken.end
        }
        // Comments after the last statement.
        output += comments(before: source.units.count)
        var text = output.joined(separator: "\n")
        if let last = source.units.last, last == 0x0A || last == 0x0D { text += "\n" }
        return text
    }

    private func hasLineBreak(from start: Int, to end: Int) -> Bool {
        start < end && source.units[start..<end].contains { $0 == 0x0A || $0 == 0x0D }
    }

    /// One statement: a query laid out clause by clause, a CREATE TABLE with its columns one to a line, anything else
    /// on one line.
    private mutating func statement(_ range: Range<Int>) {
        let first = list.word(range.lowerBound)
        let isQuery = list.isMark(range.lowerBound, "(")
            || ["select", "with", "values", "table", "insert", "update", "delete", "merge", "explain"].contains(first ?? "")
            || (first == "create" && Array(range).contains { list.isWord($0, "view") || (list.isWord($0, "as") && isQueryStart($0 + 1)) })
        block(range, indent: 0, laidOut: isQuery, startsLine: false)
    }

    // MARK: Blocks

    /// Tokens laid out from `range`. Laid out, a clause starts a line at `indent`; otherwise they run on.
    private mutating func block(_ range: Range<Int>, indent: Int, laidOut: Bool, startsLine: Bool) {
        var position = range.lowerBound
        var clause: String?
        var cases = 0
        var betweens = 0
        while position < range.upperBound {
            if list.isMark(position, "(") || list.isMark(position, "[") {
                let close = min(list.closing(position, limit: range.upperBound), range.upperBound - 1)
                parentheses(position, close, indent: indent, laidOut: laidOut)
                position = close + 1
                continue
            }
            let word = list.word(position)
            if word == "case" { cases += 1 }
            if word == "end", cases > 0 { cases -= 1 }
            if laidOut, cases == 0, let length = clauseLength(at: position, in: range, clause: clause) {
                if position > range.lowerBound || startsLine { writer.newline(indent) }
                for offset in 0..<length { emit(position + offset) }
                clause = list.word(position).map { $0 == "left" || $0 == "right" || $0 == "inner" || $0 == "full" || $0 == "cross" || $0 == "natural" ? "join" : $0 }
                position += length
                betweens = 0
                switch clause {
                case "select":
                    position = selectList(from: position, in: range, indent: indent)
                case "set":
                    position = list(from: position, in: range, indent: indent, joinedLimit: 70)
                case "values":
                    position = valueRows(from: position, in: range, indent: indent)
                default:
                    break
                }
                continue
            }
            if word == "between" { betweens += 1 }
            if laidOut, cases == 0, let clause, ["where", "having", "on", "join", "when"].contains(clause), word == "and" || word == "or" {
                if word == "and", betweens > 0 {
                    betweens -= 1
                } else {
                    writer.newline(indent + 1)
                }
            }
            if laidOut, word == "case", let end = caseEnd(position, range: range), whenCount(position, end) >= 2 {
                caseBlock(position, end, indent: writer.indent)
                cases -= 1
                position = end + 1
                continue
            }
            emit(position)
            position += 1
        }
    }

    /// The parentheses from `open` to `close`: a sub-query indented on lines of its own, a CREATE TABLE's columns
    /// one to a line, anything else on the line.
    private mutating func parentheses(_ open: Int, _ close: Int, indent: Int, laidOut: Bool) {
        let lineIndent = writer.indent
        emit(open)
        guard close > open else { return }
        let inner = (open + 1)..<close
        if list.isMark(open, "("), isQueryStart(open + 1) {
            block(inner, indent: lineIndent + 1, laidOut: true, startsLine: true)
            writer.newline(lineIndent)
        } else if list.isMark(open, "("), isTableDefinition(open) {
            for element in elements(inner) {
                writer.newline(lineIndent + 1)
                block(element, indent: lineIndent + 1, laidOut: false, startsLine: false)
                if element.upperBound < close { emit(element.upperBound) }
            }
            writer.newline(lineIndent)
        } else {
            block(inner, indent: indent, laidOut: false, startsLine: false)
        }
        if close < list.count, list.isMark(close, ")") || list.isMark(close, "]") { emit(close) }
    }

    /// A select list on SELECT's line, or one item to a line when it's long or holds a sub-query.
    private mutating func selectList(from start: Int, in range: Range<Int>, indent: Int) -> Int {
        var position = start
        while let word = list.word(position), word == "distinct" || word == "all" {
            emit(position)
            position += 1
            if word == "distinct", list.isWord(position, "on"), list.isMark(position + 1, "(") {
                emit(position)
                let close = list.closing(position + 1, limit: range.upperBound)
                parentheses(position + 1, close, indent: indent, laidOut: false)
                position = close + 1
            }
        }
        let end = clauseEnd(from: position, in: range)
        return items(position..<end, indent: indent, joinedLimit: 72)
    }

    private mutating func list(from start: Int, in range: Range<Int>, indent: Int, joinedLimit: Int) -> Int {
        items(start..<clauseEnd(from: start, in: range), indent: indent, joinedLimit: joinedLimit)
    }

    /// Comma-separated items on the line when they fit, else one to a line.
    private mutating func items(_ range: Range<Int>, indent: Int, joinedLimit: Int) -> Int {
        guard !range.isEmpty else { return range.upperBound }
        let elements = self.elements(range)
        let flat = render(range)
        if flat.count <= joinedLimit, !flat.contains("\n"), !elements.contains(where: { containsBlock($0) }) {
            block(range, indent: indent, laidOut: false, startsLine: false)
        } else {
            for element in elements {
                writer.newline(indent + 1)
                block(element, indent: indent + 1, laidOut: true, startsLine: false)
                if element.upperBound < range.upperBound { emit(element.upperBound) }
            }
        }
        return range.upperBound
    }

    /// VALUES' rows: one on the line, several a row to a line.
    private mutating func valueRows(from start: Int, in range: Range<Int>, indent: Int) -> Int {
        let end = clauseEnd(from: start, in: range)
        let rows = elements(start..<end)
        if rows.count <= 1 {
            block(start..<end, indent: indent, laidOut: false, startsLine: false)
        } else {
            for row in rows {
                writer.newline(indent + 1)
                block(row, indent: indent + 1, laidOut: false, startsLine: false)
                if row.upperBound < end { emit(row.upperBound) }
            }
        }
        return end
    }

    /// A CASE with several WHENs: each WHEN and the ELSE on a line of its own, END under CASE.
    private mutating func caseBlock(_ start: Int, _ end: Int, indent: Int) {
        emit(start)
        var position = start + 1
        var depth = 0
        var nested = 0
        while position < end {
            if list.isMark(position, "(") { depth += 1 }
            if list.isMark(position, ")") { depth -= 1 }
            if list.isWord(position, "case") { nested += 1 }
            if list.isWord(position, "end") { nested -= 1 }
            if depth == 0, nested == 0, list.isWord(position, "when") || list.isWord(position, "else") { writer.newline(indent + 1) }
            emit(position)
            position += 1
        }
        writer.newline(indent)
        emit(end)
    }

    // MARK: Reading the structure

    /// How many words start a clause at `position` (1 for WHERE, 2 for ORDER BY, 3 for LEFT OUTER JOIN), or nil.
    private func clauseLength(at position: Int, in range: Range<Int>, clause: String?) -> Int? {
        guard let word = list.word(position) else { return nil }
        let previous = list.word(position - 1)
        let isFirst = position == range.lowerBound
        let statementWord = list.word(range.lowerBound)
        switch word {
        case "select":
            return 1
        case "from":
            return previous == "distinct" || previous == "delete" ? nil : 1
        case "where", "having", "window", "returning", "limit", "fetch":
            return 1
        case "offset":
            return clause == "limit" ? nil : 1
        case "values":
            return previous == "default" || statementWord == "merge" ? nil : 1
        case "group", "order":
            return list.isWord(position + 1, "by") ? 2 : nil
        case "union", "intersect", "except":
            return list.isWord(position + 1, "all") || list.isWord(position + 1, "distinct") ? 2 : 1
        case "join":
            return 1
        case "inner", "cross", "natural", "left", "right", "full":
            var length = 1
            while let next = list.word(position + length), ["outer", "inner", "left", "right", "full", "cross"].contains(next) { length += 1 }
            return list.isWord(position + length, "join") ? length + 1 : nil
        case "insert", "merge":
            return list.isWord(position + 1, "into") ? 2 : nil
        case "delete":
            return list.isWord(position + 1, "from") ? 2 : nil
        case "update":
            return isFirst || list.isMark(position - 1, ")") ? 1 : nil
        case "set":
            guard statementWord != "merge" else { return nil }
            return previous == "update" || statementWord == "update" || list.isMark(position - 1, ")") ? 1 : nil
        case "using":
            return (statementWord == "delete" || statementWord == "merge") && clause != "join" ? 1 : nil
        case "on":
            return list.isWord(position + 1, "conflict") ? 2 : nil
        case "for":
            return ["update", "share", "no", "key"].contains(list.word(position + 1) ?? "") ? 1 : nil
        case "with":
            return isFirst || list.isMark(position - 1, "(") ? (list.isWord(position + 1, "recursive") ? 2 : 1) : nil
        case "when":
            return statementWord == "merge" ? 1 : nil
        default:
            return nil
        }
    }

    /// Where a clause's list ends: at the next clause at its level.
    private func clauseEnd(from start: Int, in range: Range<Int>) -> Int {
        var depth = 0
        var position = start
        while position < range.upperBound {
            if list.isMark(position, "(") || list.isMark(position, "[") { depth += 1 }
            if list.isMark(position, ")") || list.isMark(position, "]") { depth -= 1 }
            if depth == 0, position > start, clauseLength(at: position, in: range, clause: nil) != nil,
               !(list.isWord(position, "set") && !list.isWord(range.lowerBound, "update")) {
                return position
            }
            if depth < 0 { return position }
            position += 1
        }
        return range.upperBound
    }

    /// The comma-separated elements of a range, split outside parentheses.
    private func elements(_ range: Range<Int>) -> [Range<Int>] {
        var elements: [Range<Int>] = []
        var start = range.lowerBound
        var depth = 0
        for position in range {
            if list.isMark(position, "(") || list.isMark(position, "[") { depth += 1 }
            if list.isMark(position, ")") || list.isMark(position, "]") { depth -= 1 }
            if depth == 0, list.isMark(position, ",") {
                elements.append(start..<position)
                start = position + 1
            }
        }
        elements.append(start..<range.upperBound)
        return elements.filter { !$0.isEmpty }
    }

    private func isQueryStart(_ position: Int) -> Bool {
        guard let word = list.word(position) else { return false }
        return ["select", "with", "values", "table", "insert", "update", "delete"].contains(word)
            && !(word == "values" && list.isMark(position - 1, "(") && list.isWord(position - 2, "in"))
    }

    /// Whether parentheses hold a new table's columns: `CREATE … TABLE [IF NOT EXISTS] name (`.
    private func isTableDefinition(_ open: Int) -> Bool {
        var position = open - 1
        while list.isMark(position - 1, "."), list.isName(position - 2) { position -= 2 }
        guard list.isName(position) else { return false }
        if list.isWord(position - 1, "exists"), list.isWord(position - 2, "not"), list.isWord(position - 3, "if") { position -= 3 }
        return list.isWord(position - 1, "table") && list.isWord(statementStart, "create")
    }

    /// Whether a range holds a sub-query or a CASE with several WHENs, which take lines of their own.
    private func containsBlock(_ range: Range<Int>) -> Bool {
        for position in range {
            if list.isMark(position, "("), isQueryStart(position + 1) { return true }
            if list.isWord(position, "case"), let end = caseEnd(position, range: range), whenCount(position, end) >= 2 { return true }
        }
        return false
    }

    private func caseEnd(_ start: Int, range: Range<Int>) -> Int? {
        var nested = 0
        for position in start..<range.upperBound {
            if list.isWord(position, "case") { nested += 1 }
            if list.isWord(position, "end") {
                nested -= 1
                if nested == 0 { return position }
            }
        }
        return nil
    }

    private func whenCount(_ start: Int, _ end: Int) -> Int {
        var nested = 0
        var count = 0
        for position in (start + 1)..<end {
            if list.isWord(position, "case") { nested += 1 }
            if list.isWord(position, "end") { nested -= 1 }
            if nested == 0, list.isWord(position, "when") { count += 1 }
        }
        return count
    }

    /// A range written on one line, to see whether it fits.
    private func render(_ range: Range<Int>) -> String {
        var copy = self
        copy.writer = Writer()
        copy.block(range, indent: 0, laidOut: false, startsLine: false)
        return copy.writer.text
    }

    // MARK: Writing tokens

    private mutating func emit(_ position: Int) {
        guard let token = list.token(position) else { return }
        for comment in comments[position] ?? [] {
            let text = source.text(of: comment)
            writer.append(text, space: !writer.lineIsEmpty)
            if source.isLineComment(comment) { writer.breaksLine = true }
        }
        comments[position] = nil
        var text = source.text(of: token)
        let kind = position < kinds.count ? kinds[position] : .punctuation
        if kind == .keyword { text = text.uppercased() }
        writer.append(text, space: space(before: position, kind: kind))
        writer.previous = Writer.Previous(position: position, kind: kind, text: text, isUnary: isUnary(position))
        for comment in trailingComments[position] ?? [] {
            let text = source.text(of: comment)
            writer.append(text, space: true)
            if source.isLineComment(comment) { writer.breaksLine = true }
        }
        trailingComments[position] = nil
    }

    /// Whether a space goes before the token at `position`.
    private func space(before position: Int, kind: PostgresSQL.TokenKind) -> Bool {
        guard let previous = writer.previous, !writer.lineIsEmpty else { return false }
        let text = list.token(position).map(source.text) ?? ""
        if [",", ";", ")", "]", ".", "::"].contains(text) && (kind == .punctuation || kind == .operator) { return false }
        if [".", "::", "(", "["].contains(previous.text) && (previous.kind == .punctuation || previous.kind == .operator) { return false }
        if previous.isUnary { return false }
        if text == "[" && kind == .punctuation {
            return previous.kind == .keyword && previous.text != "ARRAY"
        }
        if text == "(" && kind == .punctuation {
            switch previous.kind {
            case .function, .type: return false
            case .identifier, .quotedIdentifier:
                // A table's column list, not a call: INSERT INTO t (…), REFERENCES t (…), CREATE TABLE t (…).
                var start = previous.position
                while list.isMark(start - 1, "."), list.isName(start - 2) { start -= 2 }
                return ["into", "table", "references", "on", "view", "exists", "index", "type"].contains(list.word(start - 1) ?? "")
            case .keyword: return !["ARRAY", "ROW"].contains(previous.text)
            default: return true
            }
        }
        return true
    }

    /// A + or - that signs what follows rather than adding or subtracting.
    private func isUnary(_ position: Int) -> Bool {
        guard list.isMark(position, "-") || list.isMark(position, "+") else { return false }
        guard let previous = list.token(position - 1) else { return true }
        switch previous.kind {
        case .operator: return true
        case .punctuation: return ["(", ",", "["].contains(source.text(of: previous))
        case .word: return position - 1 < kinds.count && kinds[position - 1] == .keyword
        default: return false
        }
    }

    // MARK: Checks

    private static func isBalanced(_ source: PGSource) -> Bool {
        var depth = 0
        for token in source.tokens where token.kind == .punctuation {
            let text = source.text(of: token)
            if text == "(" || text == "[" { depth += 1 }
            if text == ")" || text == "]" { depth -= 1 }
            if depth < 0 { return false }
        }
        return depth == 0
    }

    /// Whether two texts are the same tokens: the same kinds and text, words in any case.
    private static func sameTokens(_ left: PGSource, _ right: PGSource) -> Bool {
        guard left.tokens.count == right.tokens.count else { return false }
        for (a, b) in zip(left.tokens, right.tokens) {
            guard a.kind == b.kind else { return false }
            if a.kind == .word {
                guard left.word(a) == right.word(b) else { return false }
            } else if a.kind == .comment {
                guard left.text(of: a).trimmingCharacters(in: .whitespaces) == right.text(of: b).trimmingCharacters(in: .whitespaces) else { return false }
            } else {
                guard left.text(of: a) == right.text(of: b) else { return false }
            }
        }
        return true
    }
}

/// Lines being written, two spaces to an indent.
private struct Writer {
    struct Previous {
        var position: Int
        var kind: PostgresSQL.TokenKind
        var text: String
        var isUnary: Bool
    }

    private var lines: [String] = []
    private var line = ""
    private(set) var indent = 0
    var previous: Previous?
    /// A `--` comment ended the line.
    var breaksLine = false

    var lineIsEmpty: Bool { line.isEmpty }

    mutating func newline(_ indent: Int) {
        if !line.isEmpty { lines.append(String(repeating: "  ", count: self.indent) + line) }
        line = ""
        self.indent = indent
        breaksLine = false
    }

    mutating func append(_ text: String, space: Bool) {
        if breaksLine { newline(indent) }
        if !line.isEmpty, space { line += " " }
        line += text
    }

    var text: String {
        var all = lines
        if !line.isEmpty { all.append(String(repeating: "  ", count: indent) + line) }
        return all.joined(separator: "\n")
    }
}

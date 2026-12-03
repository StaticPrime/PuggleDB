import Foundation

/// Lays MySQL out to read.
///
/// - Keywords in capitals; names, functions, types, literals and comments as written.
/// - Each statement on lines of its own, ended by its delimiter as written; one blank line kept where the script had
///   blank lines between statements; `DELIMITER` lines kept as they are, on lines of their own.
/// - A query’s clauses on lines of their own: SELECT, FROM and each JOIN, WHERE, GROUP BY, HAVING, WINDOW, ORDER BY,
///   LIMIT, UNION, INTERSECT and EXCEPT, INTO, FOR UPDATE; INSERT’s and REPLACE’s VALUES, SELECT and ON DUPLICATE KEY
///   UPDATE; UPDATE’s SET; a WITH’s common table expressions. AND and OR of a WHERE or HAVING start lines of their own (not
///   BETWEEN’s AND); a long select list goes an item to a line, and several VALUES rows a row to a line.
/// - Subqueries indented inside their parentheses, and a table’s columns one to a line.
/// - A stored program’s body on lines of its own after its header: its BEGIN … END blocks, IF, CASE, LOOP, WHILE and
///   REPEAT indented, each statement in it on a line of its own.
///
/// Text with an unfinished string, name or comment, or unbalanced parentheses, comes back as it was, and so does any
/// layout that wouldn’t read back as the same tokens.
struct MySQLFormatter {
    /// A level of a statement: the statement itself, or a pair of parentheses in it.
    private struct Level {
        /// The indent its clauses start lines at.
        var indent: Int
        /// Its clauses start lines of their own: a query, or a subquery’s parentheses.
        var isQuery: Bool
        /// It’s laid out on lines of its own: the statement, a subquery, a table’s definitions. Other parentheses (a
        /// function’s arguments, a list) run on.
        var isBlock: Bool
        /// A table’s columns and constraints, one to a line.
        var isDefinitions = false
        /// The clause being written, by its first keyword.
        var clause = ""
        /// BETWEENs still waiting for their AND.
        var betweens = 0
        /// Items of a long select list, or several VALUES rows, go a line each: from the first’s position to the end.
        var items: Range<Int>?
        /// Where its first token is, by position.
        var start: Int
        /// It’s a pair of parentheses, not the statement.
        var isParenthesis = false
    }

    private let split: MySQLSplit
    private let list: MySQLTokenList
    /// The color of every source token, for telling keywords from names.
    private let kinds: [RelationalTokenKind]
    /// The position of each source token in the code tokens; -1 for one that isn’t code.
    private let positions: [Int]
    private var writer = Writer()
    private var levels: [Level] = []
    /// The indent the next code token must start a line at, when something before asked for one.
    private var pendingBreak: Int?
    /// A line comment (or a comment on a line of its own) was just written: what follows starts a line.
    private var mustBreak = false
    /// Where the last token written ended in the original text.
    private var lastEnd: Int?
    /// The last token written was a comment or a marker, not code.
    private var lastWasOther = false
    /// The last code token written, by position.
    private var lastCode: Int?
    /// The last code token written was a unary operator.
    private var lastWasUnary = false
    /// The last block whose `)` was written, by that `)`’s position.
    private var lastClosedBlock: Int?
    /// The statement’s first word.
    private var statementWord = ""
    /// Where the statement’s code tokens end, by position.
    private var statementEnd = 0
    /// The statement’s stored program, when it defines one.
    private var tracker: MySQLProgramTracker?

    /// The width past which a select list goes an item to a line.
    private static let width = 80

    /// The words a statement that’s laid out as a query starts with.
    private static let queryWords: Set<String> = ["select", "with", "values", "table", "insert", "replace", "update", "delete", "explain", "describe", "desc"]

    /// `sql` laid out, or as it was when it can’t be laid out safely.
    static func format(_ sql: String, mode: MySQLSyntaxMode) -> String {
        let split = MySQLSplit(sql, mode: mode)
        guard !split.source.tokens.contains(where: \.isUnterminated), isBalanced(split) else { return sql }
        var formatter = MySQLFormatter(split)
        let formatted = formatter.run()
        guard sameTokens(split, MySQLSplit(formatted, mode: mode)) else { return sql }
        return formatted
    }

    private init(_ split: MySQLSplit) {
        self.split = split
        list = MySQLTokenList(split)
        kinds = MySQLTokenClassifier.tokens(in: split).map(\.kind)
        var positions = [Int](repeating: -1, count: split.source.tokens.count)
        for (position, index) in list.significant.enumerated() { positions[index] = position }
        self.positions = positions
    }

    /// Whether every parenthesis and comment marker is closed, and none closes what isn’t open.
    private static func isBalanced(_ split: MySQLSplit) -> Bool {
        var depth = 0
        var inComment = false
        for token in split.source.tokens {
            switch token.kind {
            case .conditionalStart, .hintStart:
                inComment = true
            case .commentEnd:
                inComment = false
            default:
                guard MySQLTokenList.isCode(token) else { continue }
                if split.source.isMark(token, "(") { depth += 1 }
                if split.source.isMark(token, ")") {
                    depth -= 1
                    if depth < 0 { return false }
                }
            }
        }
        return depth == 0 && !inComment
    }

    /// Whether the laid-out text reads back as the original’s tokens: the same kinds and texts, keywords in any case,
    /// comments without their trailing spaces.
    private static func sameTokens(_ original: MySQLSplit, _ formatted: MySQLSplit) -> Bool {
        guard original.source.tokens.count == formatted.source.tokens.count, original.statements.count == formatted.statements.count else { return false }
        for (a, b) in zip(original.source.tokens, formatted.source.tokens) {
            guard a.kind == b.kind else { return false }
            let left = original.source.text(of: a)
            let right = formatted.source.text(of: b)
            if left == right { continue }
            if a.kind == .word, left.uppercased() == right { continue }
            if a.kind == .comment, left.trimmingCharacters(in: .whitespaces) == right.trimmingCharacters(in: .whitespaces) { continue }
            return false
        }
        return true
    }

    // MARK: The script

    private mutating func run() -> String {
        let tokens = split.source.tokens
        var index = 0
        var number = 0
        while index < tokens.count {
            if number < split.statements.count, split.statements[number].tokens.lowerBound == index {
                let span = split.statements[number]
                startItem(at: index)
                statement(number)
                index = span.tokens.upperBound
                if let terminator = span.terminator {
                    while index < terminator {
                        loose(index)
                        index += 1
                    }
                    terminate(with: terminator)
                    index = terminator + 1
                }
                number += 1
                continue
            }
            loose(index)
            index += 1
        }
        var text = writer.finish()
        if let last = split.source.units.last, MySQLLexer.isLineBreak(last) { text += "\n" }
        return text
    }

    /// Starts a statement or a line of the script’s own: on a new line, after a blank one where the script had one.
    private mutating func startItem(at index: Int) {
        guard writer.hasContent else { return }
        let token = split.source.tokens[index]
        if let lastEnd, blankLines(from: lastEnd, to: token.range.location) { writer.blankLine() }
        writer.newLine(indent: 0)
        mustBreak = false
    }

    /// A token between statements: a comment, a `DELIMITER` line, a stray semicolon.
    private mutating func loose(_ index: Int) {
        let token = split.source.tokens[index]
        let text = split.source.text(of: token)
        let isLineComment = token.kind == .comment && !split.source.isBlockComment(token)
        if token.kind == .directive, text.first?.isLetter == true {
            startItem(at: index)
            writer.write(text, space: false)
            mustBreak = true
        } else if writer.hasContent, !mustBreak, let lastEnd, !hasLineBreak(from: lastEnd, to: token.range.location) {
            writer.write(text, space: lastEnd != token.range.location)
            mustBreak = isLineComment
        } else {
            startItem(at: index)
            writer.write(text, space: false)
            mustBreak = isLineComment
        }
        lastEnd = token.end
        lastWasOther = true
    }

    /// A statement’s delimiter, `;`, `\G` or `\g`: a semicolon right after it, the others after a space where the script
    /// had one.
    private mutating func terminate(with index: Int) {
        let token = split.source.tokens[index]
        if mustBreak {
            writer.newLine(indent: 0)
            mustBreak = false
        }
        let touches = lastEnd == token.range.location
        writer.write(split.source.text(of: token), space: token.kind != .punctuation && !touches)
        lastEnd = token.end
    }

    // MARK: A statement

    private mutating func statement(_ number: Int) {
        let span = split.statements[number]
        let range = list.statements[number]
        var start = range.lowerBound
        while start < range.upperBound, list.isMark(start, "(") { start += 1 }
        let first = list.word(start) ?? ""
        statementWord = list.word(range.lowerBound) ?? ""
        statementEnd = range.upperBound
        tracker = span.isProgram ? MySQLProgramTracker() : nil
        levels = [Level(indent: 0, isQuery: Self.queryWords.contains(first) && !span.isProgram, isBlock: true, start: range.lowerBound)]
        pendingBreak = nil
        mustBreak = false
        lastCode = nil
        lastWasUnary = false
        lastWasOther = false
        lastClosedBlock = nil
        for index in span.tokens {
            if positions[index] >= 0 {
                code(positions[index])
            } else {
                other(index)
            }
        }
    }

    /// A comment, a comment’s marker or a hint’s word inside a statement: a comment on the line of what comes before it
    /// when it was there in the script, else on a line of its own.
    private mutating func other(_ index: Int) {
        let token = split.source.tokens[index]
        var text = split.source.text(of: token)
        if token.kind == .comment {
            if mustBreak || lastEnd.map({ hasLineBreak(from: $0, to: token.range.location) }) ?? false {
                writer.newLine(indent: currentIndent)
                writer.write(text, space: false)
                mustBreak = true
            } else {
                writer.write(text, space: true)
                mustBreak = !split.source.isBlockComment(token)
            }
        } else {
            if mustBreak {
                writer.newLine(indent: currentIndent)
                mustBreak = false
            }
            if token.kind == .word, kinds[index] == .keyword { text = text.uppercased() }
            // A hint’s parentheses and commas sit as they do in a call.
            let previous = lastEnd.flatMap { $0 > 0 ? split.source.text(NSRange(location: $0 - 1, length: 1)) : nil } ?? ""
            let tight = token.isInHint && token.kind != .commentEnd
                && (previous == "(" || text == ")" || text == "," || text == "." || previous == "." || (text == "(" && lastEnd == token.range.location))
            writer.write(text, space: !tight)
        }
        lastEnd = token.end
        lastWasOther = true
    }

    /// The indent a line inside the statement starts at, as things stand.
    private var currentIndent: Int {
        guard let level = levels.last else { return 0 }
        return level.isBlock ? level.indent : writer.lineIndent
    }

    // MARK: Code

    private mutating func code(_ position: Int) {
        guard let token = list.token(position) else { return }
        let word = list.word(position)
        var lineBreak: Int?
        // After a line comment the statement goes on below it.
        let continues = mustBreak
        mustBreak = false
        if var tracker {
            let starts = tracker.startsStatement
            let depth = tracker.depth
            let inCase = tracker.isInCaseStatement
            tracker.feed(MySQLProgramTracker.Input(token, units: split.source.units))
            self.tracker = tracker
            let isBodyStart = tracker.bodyStart == tracker.count - 1
            if isBodyStart || (starts && !list.isMark(position - 1, ":")) {
                var indent = isBodyStart ? 0 : depth
                if starts, let word, ["end", "else", "elseif", "until"].contains(word) || (word == "when" && inCase) { indent -= 1 }
                indent = max(indent, 0)
                lineBreak = indent
                levels = [Level(indent: indent, isQuery: Self.queryWords.contains(word ?? ""), isBlock: true, start: position)]
                pendingBreak = nil
            } else if word == "when", inCase {
                lineBreak = max(depth - 1, 0)
            }
        }
        if list.isMark(position, ")") {
            closeParenthesis(position, continues: continues)
            return
        }
        if lineBreak == nil { lineBreak = pendingBreak }
        pendingBreak = nil
        if lineBreak == nil { lineBreak = clauseBreak(position) }
        if lineBreak == nil, continues { lineBreak = currentIndent + (levels.last?.isBlock == true ? 1 : 0) }
        if let lineBreak {
            writer.newLine(indent: lineBreak)
            write(position, space: false)
        } else {
            write(position, space: needsSpace(before: position))
        }
        afterWriting(position)
    }

    private mutating func write(_ position: Int, space: Bool) {
        guard let token = list.token(position) else { return }
        let index = list.significant[position]
        var text = split.source.text(of: token)
        if token.kind == .word, kinds[index] == .keyword { text = text.uppercased() }
        let unary = isUnary(position)
        writer.write(text, space: space)
        lastEnd = token.end
        lastWasUnary = unary
        lastCode = position
        lastWasOther = false
    }

    /// Whether a space goes between what was written last and the code token at `position`.
    private func needsSpace(before position: Int) -> Bool {
        guard writer.hasLineContent else { return false }
        if list.isMark(position, ",") || list.isMark(position, ";") || list.isMark(position, ")") || list.isMark(position, ".") { return false }
        guard let previous = lastCode, !lastWasOther else { return true }
        if list.isMark(previous, ".") || list.isMark(previous, "(") || list.isMark(previous, "@") || list.isMark(position, "@") { return false }
        // A label’s colon.
        if list.isMark(position, ":") { return false }
        if lastWasUnary { return false }
        // A function’s or a table’s parentheses, and an introducer’s literal, stay as close as they were.
        if list.isMark(position, "("), let before = list.token(previous), before.kind == .word || before.kind == .quotedName || list.isMark(previous, ")") {
            return !list.touches(previous, position)
        }
        if list.token(previous)?.kind == .introducer { return !list.touches(previous, position) }
        return true
    }

    /// Whether the operator at `position` is unary: `-`, `+`, `~` or `!` where an operand starts.
    private func isUnary(_ position: Int) -> Bool {
        guard list.token(position)?.kind == .operator, ["-", "+", "~", "!"].contains(where: { list.isMark(position, $0) }) else { return false }
        guard let previous = lastCode, previous < position, let before = list.token(previous) else { return true }
        if before.kind == .operator || list.isMark(previous, "(") || list.isMark(previous, ",") { return true }
        return before.kind == .word && kinds[list.significant[previous]] == .keyword && !["end", "null", "true", "false"].contains(list.word(previous) ?? "")
    }

    // MARK: Clauses

    /// The indent a clause keyword at `position` starts a line at; nil when it runs on.
    private mutating func clauseBreak(_ position: Int) -> Int? {
        guard var level = levels.last, level.isBlock, !level.isDefinitions else { return nil }
        if let items = level.items, position == items.lowerBound { return level.indent + 1 }
        guard let word = list.word(position), position > level.start else { return nil }
        let previous = list.word(position - 1) ?? ""
        if !level.isQuery {
            // A query inside a statement that isn’t one: CREATE VIEW … AS SELECT, CREATE TABLE … SELECT.
            guard word == "select" || word == "with", levels.count == 1, tracker == nil else { return nil }
            level.isQuery = true
            levels[levels.count - 1] = level
        }
        switch word {
        case "select":
            if ["explain", "describe", "desc", "analyze"].contains(previous) { return nil }
            if list.isMark(position - 2, "="), list.isWord(position - 3, "format") { return nil }
            return level.indent
        case "from":
            return ["delete", "low_priority", "quick", "ignore"].contains(previous) ? nil : level.indent
        case "where", "having", "window", "limit", "union", "intersect", "except":
            return level.indent
        case "group", "order":
            return list.isWord(position + 1, "by") ? level.indent : nil
        case "into":
            return ["insert", "replace", "low_priority", "delayed", "high_priority", "ignore"].contains(previous) ? nil : level.indent
        case "values", "value":
            guard ["insert", "replace"].contains(statementWord), let before = list.token(position - 1), before.kind != .operator,
                  !list.isMark(position - 1, "("), !list.isMark(position - 1, ",") else { return nil }
            return level.indent
        case "set":
            return ["update", "insert", "replace"].contains(statementWord) && !["character", "char"].contains(previous) ? level.indent : nil
        case "on":
            return list.isWord(position + 1, "duplicate") ? level.indent : nil
        case "for":
            return list.isWord(position + 1, "update") || list.isWord(position + 1, "share") ? level.indent : nil
        case "lock":
            return list.isWord(position + 1, "in") ? level.indent : nil
        case "join", "straight_join":
            return ["inner", "cross", "left", "right", "outer", "natural"].contains(previous) ? nil : level.indent
        case "inner", "cross", "left", "right", "natural":
            guard previous != "natural" else { return nil }
            let next = list.word(position + 1) ?? ""
            return next == "join" || next == "outer" || (word == "natural" && ["left", "right", "inner"].contains(next)) ? level.indent : nil
        case "and", "or", "xor":
            guard level.clause == "where" || level.clause == "having", level.betweens == 0 else { return nil }
            return level.indent + 1
        default:
            return nil
        }
    }

    /// Notes what the token at `position` starts: a clause, a list that goes an item to a line, parentheses.
    private mutating func afterWriting(_ position: Int) {
        guard var level = levels.last else { return }
        if let word = list.word(position) {
            switch word {
            case "between":
                level.betweens += 1
            case "and":
                if level.betweens > 0 { level.betweens -= 1 }
            case "select":
                level.clause = "select"
                if level.isQuery, level.isBlock { level.items = longSelectList(after: position) }
            case "values", "value":
                level.clause = "values"
                if level.isQuery, level.isBlock, ["insert", "replace"].contains(statementWord), !list.isMark(position + 1, "(") || !list.touches(position, position + 1) {
                    level.items = rows(after: position)
                }
            case "from", "where", "having", "group", "order", "limit", "window", "set", "into", "union", "intersect", "except", "with":
                if level.isQuery { level.clause = word }
                if let items = level.items, position >= items.upperBound { level.items = nil }
            case "on":
                if level.isQuery, list.isWord(position + 1, "duplicate") { level.clause = word }
            default:
                break
            }
            levels[levels.count - 1] = level
            return
        }
        if list.isMark(position, ",") {
            if level.isDefinitions {
                pendingBreak = level.indent
            } else if let items = level.items, items.contains(position) {
                pendingBreak = level.indent + 1
            } else if level.isQuery, level.clause == "with", lastClosedBlock == position - 1 {
                pendingBreak = level.indent
            }
            return
        }
        if list.isMark(position, "(") { openParenthesis(position) }
    }

    /// The positions of a long select list’s items, from its first to its end; nil when it fits on a line.
    private func longSelectList(after position: Int) -> Range<Int>? {
        var start = position + 1
        let modifiers: Set<String> = ["distinct", "all", "distinctrow", "high_priority", "straight_join", "sql_small_result", "sql_big_result",
                                      "sql_buffer_result", "sql_no_cache", "sql_calc_found_rows"]
        while let word = list.word(start), modifiers.contains(word) { start += 1 }
        let enders: Set<String> = ["from", "into", "where", "group", "having", "order", "limit", "union", "intersect", "except", "window", "for", "lock"]
        var end = start
        var depth = 0
        var length = writer.lineIndent * 4 + 6
        while end < statementEnd {
            if list.isMark(end, "(") {
                depth += 1
            } else if list.isMark(end, ")") {
                if depth == 0 { break }
                depth -= 1
            } else if depth == 0, list.isMark(end, ";") || (list.word(end).map(enders.contains) ?? false) {
                break
            }
            // Each token and the space before it, as it’s written on one line.
            let spaced = !(list.isMark(end, ",") || list.isMark(end, ")") || list.isMark(end, ".") || list.isMark(end - 1, "(") || list.isMark(end - 1, ".")
                || (end > start && list.touches(end - 1, end) && (list.isMark(end, "(") || list.token(end - 1)?.kind == .introducer)))
            length += (list.token(end)?.range.length ?? 0) + (spaced ? 1 : 0)
            end += 1
        }
        guard length > Self.width, end > start else { return nil }
        return start..<end
    }

    /// The positions of several VALUES rows, from the first to the clause’s end; nil for one row.
    private func rows(after position: Int) -> Range<Int>? {
        var current = position + 1
        var count = 0
        while current < statementEnd {
            if list.isWord(current, "row") { current += 1 }
            guard list.isMark(current, "(") else { break }
            count += 1
            current = list.closing(current, limit: statementEnd) + 1
            guard list.isMark(current, ",") else { break }
            current += 1
        }
        return count >= 2 ? (position + 1)..<current : nil
    }

    // MARK: Parentheses

    private mutating func openParenthesis(_ position: Int) {
        let indent = writer.lineIndent
        if isDefinitionList(position) {
            levels.append(Level(indent: indent + 1, isQuery: false, isBlock: true, isDefinitions: true, start: position + 1, isParenthesis: true))
            pendingBreak = indent + 1
        } else if let next = list.word(position + 1), ["select", "with", "values", "table"].contains(next) {
            levels.append(Level(indent: indent + 1, isQuery: true, isBlock: true, start: position + 1, isParenthesis: true))
            pendingBreak = indent + 1
        } else {
            levels.append(Level(indent: indent, isQuery: false, isBlock: false, start: position + 1, isParenthesis: true))
        }
    }

    /// A `)`: a block’s on a line of its own, another right after what it closes (or below a line comment before it).
    private mutating func closeParenthesis(_ position: Int, continues: Bool) {
        guard levels.count > 1, let level = levels.last, level.isParenthesis else {
            if continues { writer.newLine(indent: currentIndent) }
            write(position, space: false)
            return
        }
        levels.removeLast()
        if level.isBlock {
            writer.newLine(indent: max(level.indent - 1, 0))
            write(position, space: false)
            lastClosedBlock = position
        } else {
            if continues { writer.newLine(indent: level.indent + 1) }
            write(position, space: false)
        }
        pendingBreak = nil
    }

    /// Whether the `(` at `position` holds a table’s definitions: right after CREATE [TEMPORARY] TABLE [IF NOT EXISTS]
    /// and the table’s name.
    private func isDefinitionList(_ position: Int) -> Bool {
        guard statementWord == "create", levels.count == 1, tracker == nil else { return false }
        var before = position - 1
        guard list.isName(before) else { return false }
        while before >= 0, list.isName(before) {
            before -= 1
            guard list.isMark(before, ".") else { break }
            before -= 1
        }
        if list.isWord(before, "exists"), list.isWord(before - 1, "not"), list.isWord(before - 2, "if") { before -= 3 }
        return list.isWord(before, "table")
    }

    // MARK: Lines

    private func hasLineBreak(from start: Int, to end: Int) -> Bool {
        start < end && split.source.units[start..<end].contains(where: MySQLLexer.isLineBreak)
    }

    /// Whether the text between two offsets holds a blank line.
    private func blankLines(from start: Int, to end: Int) -> Bool {
        guard start < end else { return false }
        var breaks = 0
        var previous: UInt16 = 0
        for unit in split.source.units[start..<end] {
            if MySQLLexer.isLineBreak(unit), !(unit == 0x0A && previous == 0x0D) { breaks += 1 }
            previous = unit
        }
        return breaks >= 2
    }
}

/// The lines the formatter writes.
private struct Writer {
    private var lines: [String] = []
    private var current = ""
    /// The indent the line being written starts at.
    private(set) var lineIndent = 0

    /// Whether anything was written.
    var hasContent: Bool { !lines.isEmpty || !current.isEmpty }

    /// Whether the line being written holds anything.
    var hasLineContent: Bool { !current.isEmpty }

    /// Ends the line being written (when it holds anything) and starts one at `indent`.
    mutating func newLine(indent: Int) {
        if !current.isEmpty { lines.append(current) }
        current = ""
        lineIndent = indent
    }

    /// Ends the line being written and adds a blank line, once.
    mutating func blankLine() {
        if !current.isEmpty {
            lines.append(current)
            current = ""
        }
        if let last = lines.last, !last.isEmpty { lines.append("") }
    }

    /// Writes `text` on the line, after a space when asked and the line isn’t empty.
    mutating func write(_ text: String, space: Bool) {
        if current.isEmpty {
            current = String(repeating: " ", count: lineIndent * 4) + text
        } else {
            current += (space ? " " : "") + text
        }
    }

    /// Everything written.
    mutating func finish() -> String {
        if !current.isEmpty { lines.append(current) }
        current = ""
        return lines.joined(separator: "\n")
    }
}

import Foundation

extension MongoShell {
    /// The statements of a script, for Run Statement at Cursor: the app runs the one containing the cursor.
    ///
    /// A statement ends at a top-level `;`, or at the end of a line where its brackets are balanced, it's complete
    /// JavaScript, and the next line doesn't continue it (a line starting with `.`, `)`, `]`, `}`, `,`, an operator, or
    /// `else`/`catch`/`finally`). Strings, template literals, regex literals and comments never split one. Shell command
    /// lines (`use shop`, `show dbs`, `it`, `help`, `exit`) are statements of their own. Comments between statements
    /// belong to none.
    public static func statements(in script: String) -> [ShellStatement] {
        ShellScript(script).parts.map(\.statement)
    }
}

/// A script split into statements, each JavaScript or a shell command.
struct ShellScript {
    struct Part {
        var statement: ShellStatement
        /// Nil for JavaScript.
        var command: ShellCommand?
        /// The statement's UTF-16 offset in the script, and its 1-based column on its first line.
        var column: Int
    }

    let units: [UInt16]
    let lines: LineTable
    private(set) var parts: [Part] = []

    init(_ script: String) {
        units = Array(script.utf16)
        lines = LineTable(units)
        var lexer = JavaScriptLexer(units)
        let tokens = lexer.run().filter { $0.kind != .comment }
        split(tokens)
    }

    // MARK: Splitting

    private mutating func split(_ tokens: [JavaScriptTokenizer.Token]) {
        var start: Int?
        var depth = 0
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if token.kind == .shellCommand {
                if let first = start { close(tokens, first, index - 1) }
                start = nil
                var last = index
                // A trailing `;` on the same line belongs to the command.
                if index + 1 < tokens.count, text(tokens[index + 1]) == ";", !lineBreak(between: token, and: tokens[index + 1]) { last = index + 1 }
                let commandText = text(token)
                append(from: token.range.location, to: NSMaxRange(tokens[last].range), command: ShellCommand.parse(commandText))
                index = last + 1
                continue
            }
            if start == nil { start = index }
            depth = max(depth + Self.depthChange(of: token, text: text(token)), 0)
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            if depth == 0, let first = start {
                if text(token) == ";" {
                    if let next, continuesAfterSemicolon(next, statementStart: tokens[first]) {
                        index += 1
                        continue
                    }
                    close(tokens, first, index)
                    start = nil
                } else if let next, lineBreak(between: token, and: next), endsHere(tokens, first, index, next: next) {
                    close(tokens, first, index)
                    start = nil
                }
            }
            index += 1
        }
        if let first = start, first < tokens.count { close(tokens, first, tokens.count - 1) }
    }

    /// Whether the statement from `first` to `last` ends at the line break after `last`.
    private func endsHere(_ tokens: [JavaScriptTokenizer.Token], _ first: Int, _ last: Int, next: JavaScriptTokenizer.Token) -> Bool {
        let token = tokens[last]
        if continues(next, statementStart: tokens[first]) || leavesOpen(token) { return false }
        // A string left open at the end of its line can't be finished by the next one.
        if token.kind == .string || token.kind == .queryOperator, !isClosedString(token) { return true }
        let statement = String(decoding: units[tokens[first].range.location..<NSMaxRange(token.range)], as: UTF16.self)
        if case .incomplete = ShellSyntaxCheck.check(statement) { return false }
        return true
    }

    private mutating func close(_ tokens: [JavaScriptTokenizer.Token], _ first: Int, _ last: Int) {
        guard first <= last else { return }
        append(from: tokens[first].range.location, to: NSMaxRange(tokens[last].range), command: nil)
    }

    private mutating func append(from start: Int, to end: Int, command: ShellCommand?) {
        let range = NSRange(location: start, length: end - start)
        let position = lines.position(of: start)
        let statement = ShellStatement(range: range, text: String(decoding: units[start..<end], as: UTF16.self), line: position.line)
        parts.append(Part(statement: statement, command: command, column: position.column))
    }

    // MARK: Tokens

    private func text(_ token: JavaScriptTokenizer.Token) -> String {
        String(decoding: units[token.range.location..<NSMaxRange(token.range)], as: UTF16.self)
    }

    private func lineBreak(between token: JavaScriptTokenizer.Token, and next: JavaScriptTokenizer.Token) -> Bool {
        lines.position(of: NSMaxRange(token.range)).line < lines.position(of: next.range.location).line
    }

    /// `(`, `[`, `{` and a template's `${` open; their closers close.
    private static func depthChange(of token: JavaScriptTokenizer.Token, text: String) -> Int {
        switch token.kind {
        case .punctuation:
            switch text {
            case "(", "[", "{": return 1
            case ")", "]", "}": return -1
            default: return 0
            }
        case .template:
            return (text.hasSuffix("${") ? 1 : 0) - (text.hasPrefix("}") ? 1 : 0)
        default:
            return 0
        }
    }

    /// A token that can't end a statement: an operator still waiting for its right side, a `.`, a `,`, or a keyword
    /// that needs what follows.
    private func leavesOpen(_ token: JavaScriptTokenizer.Token) -> Bool {
        let text = text(token)
        switch token.kind {
        case .operator: return text != "++" && text != "--"
        case .punctuation: return [".", "?.", ",", ":", "(", "[", "{", "..."].contains(text)
        case .keyword:
            return ["new", "typeof", "delete", "void", "in", "instanceof", "of", "else", "do", "var", "let", "const", "function",
                    "class", "extends", "case", "throw", "async", "await", "yield"].contains(text)
        case .template: return text.hasSuffix("${")
        default: return false
        }
    }

    /// A line starting with this token goes on with the statement before it.
    private func continues(_ next: JavaScriptTokenizer.Token, statementStart: JavaScriptTokenizer.Token) -> Bool {
        let text = text(next)
        switch next.kind {
        case .operator: return !["!", "~", "++", "--"].contains(text)
        case .punctuation: return [".", "?.", ")", "]", "}", ",", ":"].contains(text)
        case .keyword: return continuesAfterSemicolon(next, statementStart: statementStart) || ["in", "instanceof", "of"].contains(text)
        case .template: return text.hasPrefix("}")
        default: return false
        }
    }

    /// `if (a) b; else c`, `try {} catch {}`, `do x(); while (y)`: words that go on with the statement before them even
    /// after its `;`.
    private func continuesAfterSemicolon(_ next: JavaScriptTokenizer.Token, statementStart: JavaScriptTokenizer.Token) -> Bool {
        guard next.kind == .keyword else { return false }
        switch text(next) {
        case "else", "catch", "finally": return true
        case "while": return text(statementStart) == "do"
        default: return false
        }
    }

    private func isClosedString(_ token: JavaScriptTokenizer.Token) -> Bool {
        guard token.range.length >= 2 else { return false }
        let first = units[token.range.location]
        let last = units[NSMaxRange(token.range) - 1]
        guard first == last else { return false }
        // `"abc\"` ends with an escaped quote: count the backslashes before it.
        var backslashes = 0
        var index = NSMaxRange(token.range) - 2
        while index > token.range.location, units[index] == 0x5C {
            backslashes += 1
            index -= 1
        }
        return backslashes.isMultiple(of: 2)
    }
}

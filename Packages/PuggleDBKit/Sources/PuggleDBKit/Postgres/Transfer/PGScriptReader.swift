import Foundation

/// One piece of a SQL script.
enum PGScriptItem: Hashable, Sendable {
    /// A statement as written, from its first word to its `;` (comments before it left out).
    case statement(String, line: Int)
    /// `COPY … FROM STDIN`: its data follows in the script, read with `copyData(maxBytes:)` until that returns nil.
    case copyFromStdin(String, line: Int)
    /// A backslash command for PostgreSQL's own command-line client (`\connect shop`), which PuggleDB doesn't run.
    case command(String, line: Int)
}

/// Reads a SQL script a statement at a time from bytes that arrive in chunks, so a dump of any size is never held at
/// once: `COPY … FROM STDIN` data in particular is handed out a chunk at a time.
///
/// A statement ends at a `;` that isn't inside a string (`'…'`, `E'…'` with its backslash escapes, `U&'…'`), a quoted
/// name, a comment (`--`, nested `/* */`), a dollar-quoted body (`$$…$$`, `$tag$…$tag$`), parentheses, or a function's
/// `BEGIN ATOMIC … END` body. A line starting with a backslash is a command for PostgreSQL's own command-line client;
/// in the middle of a statement, `\g` ends the statement. After a `COPY … FROM STDIN` statement its data runs from the
/// next line to a line holding `\.` (or the end of the script); anything after the statement's `;` on its own line is
/// read after the data, as PostgreSQL's own client reads it. `SET standard_conforming_strings = off` makes backslashes
/// escapes in every string, as it does on the server.
struct PGScriptReader {
    private var window: ByteWindow
    /// Text from the end of a `COPY … FROM STDIN` line, read once its data is done.
    private var pending: [UInt8] = []
    private var pendingIndex = 0
    private var pendingLine = 0
    private var line = 1
    private var lastWasCR = false
    private var inCopyData = false
    /// Items found while reading a statement (a backslash command in its middle), handed out before it.
    private var queued: [PGScriptItem] = []
    private(set) var standardConformingStrings = true

    init(_ source: any ChunkSource) {
        window = ByteWindow(source)
    }

    var consumed: Int64 { window.consumed }
    var total: Int64? { window.total }

    // MARK: Bytes

    private mutating func peek(_ offset: Int = 0) throws -> UInt8? {
        let fromPending = pending.count - pendingIndex
        if offset < fromPending { return pending[pendingIndex + offset] }
        return try window.peek(offset - fromPending)
    }

    /// The line the next byte is on.
    private var currentLine: Int { pendingIndex < pending.count ? pendingLine : line }

    /// Takes the next byte, counting lines (`\n`, `\r\n` or `\r`).
    @discardableResult
    private mutating func take() throws -> UInt8? {
        if pendingIndex < pending.count {
            let byte = pending[pendingIndex]
            pendingIndex += 1
            if pendingIndex == pending.count {
                pending = []
                pendingIndex = 0
            }
            return byte
        }
        guard let byte = try window.peek() else { return nil }
        window.advance()
        switch byte {
        case UInt8(ascii: "\n"):
            if !lastWasCR { line += 1 }
            lastWasCR = false
        case UInt8(ascii: "\r"):
            line += 1
            lastWasCR = true
        default:
            lastWasCR = false
        }
        return byte
    }

    /// Letters, digits, `_`, `$` and any byte of a non-ASCII character: what names and keywords are made of.
    private static func isWordByte(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) || PGTypeTraits.isDigit(byte)
            || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$") || byte >= 0x80
    }

    private static func isWordStart(_ byte: UInt8) -> Bool {
        isWordByte(byte) && !PGTypeTraits.isDigit(byte) && byte != UInt8(ascii: "$")
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") || byte == 0x0B || byte == 0x0C
    }

    // MARK: Statements

    private struct Statement {
        var bytes: [UInt8] = []
        var line = 0
        var parenDepth = 0
        var beginDepth = 0
        /// Its first words, upper case, as far as they tell what it is.
        var words: [String] = []
        /// The word before the current one at the top level, for `FROM STDIN` and `TO STDOUT`.
        var previousTopWord = ""
        var copyFromStdin = false
        var copyToStdout = false
        /// It creates a function or procedure, whose `BEGIN ATOMIC` body holds semicolons.
        var isRoutine = false

        var isEmpty: Bool { bytes.isEmpty }
    }

    /// The next item, or nil at the end of the script.
    mutating func next() throws -> PGScriptItem? {
        if !queued.isEmpty { return queued.removeFirst() }
        if inCopyData {
            while try copyData(maxBytes: 1 << 20) != nil {}
        }
        var statement = Statement()
        while let byte = try peek() {
            if statement.isEmpty {
                // Before a statement: white space, comments, lone semicolons and backslash commands.
                if Self.isSpace(byte) || byte == UInt8(ascii: ";") {
                    try take()
                    continue
                }
                if byte == UInt8(ascii: "-"), try peek(1) == UInt8(ascii: "-") {
                    try skipLineComment()
                    continue
                }
                if byte == UInt8(ascii: "/"), try peek(1) == UInt8(ascii: "*") {
                    _ = try readBlockComment()
                    continue
                }
                if byte == UInt8(ascii: "\\") {
                    let line = currentLine
                    return .command(try readCommand(), line: line)
                }
                statement.line = currentLine
            }
            switch byte {
            case UInt8(ascii: ";") where statement.parenDepth == 0 && statement.beginDepth == 0:
                try take()
                statement.bytes.append(byte)
                return try finish(statement)
            case UInt8(ascii: "("):
                statement.parenDepth += 1
                statement.bytes.append(try take()!)
            case UInt8(ascii: ")"):
                statement.parenDepth = max(statement.parenDepth - 1, 0)
                statement.bytes.append(try take()!)
            case UInt8(ascii: "'"):
                let escapes = !standardConformingStrings || Self.endsWithEPrefix(statement.bytes)
                try readQuoted(UInt8(ascii: "'"), backslashEscapes: escapes, into: &statement.bytes)
            case UInt8(ascii: "\""):
                try readQuoted(UInt8(ascii: "\""), backslashEscapes: false, into: &statement.bytes)
            case UInt8(ascii: "-") where try peek(1) == UInt8(ascii: "-"):
                try readLineComment(into: &statement.bytes)
            case UInt8(ascii: "/") where try peek(1) == UInt8(ascii: "*"):
                statement.bytes += try readBlockComment()
            case UInt8(ascii: "$"):
                if let tag = try dollarTag() {
                    try readDollarQuoted(tag, into: &statement.bytes)
                } else {
                    statement.bytes.append(try take()!)
                }
            case UInt8(ascii: "\\"):
                // A backslash command in the middle of a statement: `\g` sends the statement; others are skipped.
                let line = currentLine
                let command = try readCommand()
                if command.hasPrefix("\\g") { return try finish(statement) }
                queued.append(.command(command, line: line))
            default:
                if Self.isWordStart(byte) {
                    let word = try readWord(into: &statement.bytes)
                    note(word, in: &statement)
                } else {
                    statement.bytes.append(try take()!)
                }
            }
        }
        // The script ends without a `;`.
        if statement.isEmpty { return queued.isEmpty ? nil : queued.removeFirst() }
        return try finish(statement)
    }

    /// The statement as an item: a copy's data, when it has some, follows it.
    private mutating func finish(_ statement: Statement) throws -> PGScriptItem? {
        var text = String(decoding: statement.bytes, as: UTF8.self)
        // Scalar by scalar: a mark after a space is a letter to the server.
        while text.unicodeScalars.last?.properties.isWhitespace == true { text.unicodeScalars.removeLast() }
        guard !text.isEmpty else { return try next() }
        if statement.copyFromStdin {
            try startCopyData()
            return .copyFromStdin(text, line: statement.line)
        }
        if statement.words.first == "SET", let value = Self.settingValue(text) {
            switch value {
            case "off", "false", "no", "0": standardConformingStrings = false
            case "on", "true", "yes", "1", "default": standardConformingStrings = true
            default: break
            }
        }
        if !queued.isEmpty {
            queued.append(.statement(text, line: statement.line))
            return queued.removeFirst()
        }
        return .statement(text, line: statement.line)
    }

    /// The value a `SET [SESSION | LOCAL] standard_conforming_strings { = | TO } value` statement gives, lower case and
    /// unquoted; nil for any other statement. By its words, as the server reads it: the name may be quoted, in any case.
    private static func settingValue(_ text: String) -> String? {
        let source = PGSource(text)
        var tokens = source.tokens.filter { $0.kind != .comment }[...]
        guard source.isWord(tokens.popFirst(), "set") else { return nil }
        if source.isWord(tokens.first, "session") || source.isWord(tokens.first, "local") { tokens.removeFirst() }
        guard let name = tokens.popFirst().flatMap(source.name),
              PGSource.folded(ArraySlice(name.utf16)).unicodeScalars.elementsEqual("standard_conforming_strings".unicodeScalars),
              source.isMark(tokens.first, "=") || source.isWord(tokens.first, "to"), tokens.count >= 2 else { return nil }
        return source.text(of: tokens[tokens.startIndex + 1]).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    }

    /// Keeps track of what a statement is, from its words.
    private func note(_ word: String, in statement: inout Statement) {
        let upper = word.uppercased()
        if statement.words.count < 6 { statement.words.append(upper) }
        let words = statement.words
        if words.count <= 4, words.first == "CREATE" {
            let rest = words.dropFirst().filter { $0 != "OR" && $0 != "REPLACE" }
            if rest.first == "FUNCTION" || rest.first == "PROCEDURE" { statement.isRoutine = true }
        }
        // As PostgreSQL's own client reads them: only outside parentheses, so a parameter named `begin` doesn't count.
        if statement.isRoutine, statement.parenDepth == 0 {
            switch upper {
            case "BEGIN", "CASE":
                if upper == "BEGIN" || statement.beginDepth > 0 { statement.beginDepth += 1 }
            case "END":
                if statement.beginDepth > 0 { statement.beginDepth -= 1 }
            default: break
            }
        }
        if words.first == "COPY", statement.parenDepth == 0 {
            if statement.previousTopWord == "FROM", upper == "STDIN" { statement.copyFromStdin = true }
            if statement.previousTopWord == "TO", upper == "STDOUT" { statement.copyToStdout = true }
            statement.previousTopWord = upper
        }
    }

    private mutating func readWord(into bytes: inout [UInt8]) throws -> String {
        var word: [UInt8] = []
        while let byte = try peek(), Self.isWordByte(byte) {
            word.append(byte)
            try take()
        }
        bytes += word
        return String(decoding: word, as: UTF8.self)
    }

    /// Whether the statement so far ends with a lone `E` or `e`: the prefix of an escape string.
    private static func endsWithEPrefix(_ bytes: [UInt8]) -> Bool {
        guard let last = bytes.last, last | 0x20 == UInt8(ascii: "e") else { return false }
        guard bytes.count >= 2 else { return true }
        return !isWordByte(bytes[bytes.count - 2])
    }

    /// A string or quoted name, its quote doubled inside it (and with `backslashEscapes`, a backslash escaping the
    /// next character). Unclosed, it runs to the end of the script.
    private mutating func readQuoted(_ quote: UInt8, backslashEscapes: Bool, into bytes: inout [UInt8]) throws {
        bytes.append(try take()!)
        while let byte = try take() {
            bytes.append(byte)
            if backslashEscapes, byte == UInt8(ascii: "\\") {
                if let escaped = try take() { bytes.append(escaped) }
                continue
            }
            if byte == quote {
                guard try peek() == quote else { return }
                bytes.append(try take()!)
            }
        }
    }

    /// `$tag$` or `$$` at the next position, or nil when the `$` starts something else (`$1`).
    private mutating func dollarTag() throws -> [UInt8]? {
        var tag: [UInt8] = [UInt8(ascii: "$")]
        var offset = 1
        while let byte = try peek(offset) {
            if byte == UInt8(ascii: "$") {
                tag.append(byte)
                return tag
            }
            guard offset == 1 ? Self.isWordStart(byte) : Self.isWordByte(byte) && byte != UInt8(ascii: "$") else { return nil }
            tag.append(byte)
            offset += 1
        }
        return nil
    }

    private mutating func readDollarQuoted(_ tag: [UInt8], into bytes: inout [UInt8]) throws {
        for _ in tag { bytes.append(try take()!) }
        while let byte = try peek() {
            if byte == UInt8(ascii: "$") {
                var matches = true
                for (offset, expected) in tag.enumerated() where try peek(offset) != expected {
                    matches = false
                    break
                }
                if matches {
                    for _ in tag { bytes.append(try take()!) }
                    return
                }
            }
            bytes.append(try take()!)
        }
    }

    private mutating func skipLineComment() throws {
        while let byte = try peek(), byte != UInt8(ascii: "\n"), byte != UInt8(ascii: "\r") { try take() }
    }

    private mutating func readLineComment(into bytes: inout [UInt8]) throws {
        while let byte = try peek(), byte != UInt8(ascii: "\n"), byte != UInt8(ascii: "\r") { bytes.append(try take()!) }
    }

    /// A block comment with the ones nested in it. Unclosed, it runs to the end of the script.
    private mutating func readBlockComment() throws -> [UInt8] {
        var bytes: [UInt8] = []
        var depth = 0
        while let byte = try peek() {
            if byte == UInt8(ascii: "/"), try peek(1) == UInt8(ascii: "*") {
                depth += 1
                bytes += [try take()!, try take()!]
                continue
            }
            if byte == UInt8(ascii: "*"), try peek(1) == UInt8(ascii: "/") {
                depth -= 1
                bytes += [try take()!, try take()!]
                if depth == 0 { break }
                continue
            }
            bytes.append(try take()!)
        }
        return bytes
    }

    /// A backslash command, to the end of its line.
    private mutating func readCommand() throws -> String {
        var bytes: [UInt8] = []
        while let byte = try peek(), byte != UInt8(ascii: "\n"), byte != UInt8(ascii: "\r") { bytes.append(try take()!) }
        var text = String(decoding: bytes, as: UTF8.self)
        while text.last?.isWhitespace == true { text.removeLast() }
        return text
    }

    // MARK: Copy data

    /// Skips the rest of the `COPY` line (kept to read after the data when it holds more than white space and a
    /// comment) and its line break, so the data starts on the next line.
    private mutating func startCopyData() throws {
        var rest: [UInt8] = []
        let restLine = currentLine
        while let byte = try peek(), byte != UInt8(ascii: "\n"), byte != UInt8(ascii: "\r") { rest.append(try take()!) }
        if try peek() == UInt8(ascii: "\r") {
            try take()
            if try peek() == UInt8(ascii: "\n") { try take() }
        } else if try peek() == UInt8(ascii: "\n") {
            try take()
        }
        let meaningful = String(decoding: rest, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        if !meaningful.isEmpty, !meaningful.hasPrefix("--") {
            // With its line break, so a comment at its end doesn't take in the line after the data.
            pending = rest + [UInt8(ascii: "\n")]
            pendingIndex = 0
            pendingLine = restLine
        }
        inCopyData = true
    }

    /// The next chunk of a copy's data (whole lines, up to about `maxBytes`), or nil once its `\.` line (or the end
    /// of the script) is reached.
    mutating func copyData(maxBytes: Int) throws -> [UInt8]? {
        guard inCopyData else { return nil }
        var chunk: [UInt8] = []
        // Pending text belongs after the data, so the data is read from the script itself.
        let saved = (pending, pendingIndex)
        pending = []
        pendingIndex = 0
        defer {
            if pending.isEmpty {
                pending = saved.0
                pendingIndex = saved.1
            }
        }
        while chunk.count < maxBytes {
            guard try peek() != nil else {
                inCopyData = false
                break
            }
            if try peek() == UInt8(ascii: "\\"), try peek(1) == UInt8(ascii: "."), try [nil, UInt8(ascii: "\n"), UInt8(ascii: "\r")].contains(peek(2)) {
                try take()
                try take()
                if try peek() == UInt8(ascii: "\r") { try take() }
                if try peek() == UInt8(ascii: "\n") { try take() }
                inCopyData = false
                break
            }
            while let byte = try take() {
                chunk.append(byte)
                if byte == UInt8(ascii: "\n") { break }
                if byte == UInt8(ascii: "\r") {
                    if try peek() == UInt8(ascii: "\n") { chunk.append(try take()!) }
                    break
                }
            }
        }
        return chunk.isEmpty && !inCopyData ? nil : chunk
    }
}

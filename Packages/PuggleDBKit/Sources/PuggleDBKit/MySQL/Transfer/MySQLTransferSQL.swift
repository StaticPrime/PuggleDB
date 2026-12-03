import Foundation

/// The bits of MySQL’s SQL the transfers write themselves, so dumps, loads and copies don’t depend on how the console
/// quotes: backtick names, literals, the session settings around loads, and the few rewrites a dump or a copy makes to
/// what `SHOW CREATE` gives.
enum MySQLTransferSQL {
    // MARK: Names and literals

    /// `` `name` ``, with backticks doubled.
    static func quote(_ name: String) -> String {
        MySQLQuoting.name(name)
    }

    /// `` `database`.`name` `` (the name alone without a database).
    static func qualifiedName(_ object: RelationalObjectRef) -> String {
        MySQLQuoting.name(object.name, in: object.database)
    }

    /// A string literal that reads the same whether or not backslashes are escapes (`NO_BACKSLASH_ESCAPES`): `'text'`
    /// with quotes doubled, or for text holding a backslash or a control character, its UTF-8 bytes in hex with a
    /// character set (`_utf8mb4 X'…'`).
    static func literal(_ text: String) -> String {
        MySQLQuoting.portableString(text)
    }

    /// A string value as a dump writes it, for a session whose `sql_mode` keeps backslash escapes (a dump’s header sets
    /// one): quotes doubled, and backslashes, NUL, line breaks and Ctrl-Z escaped, so each statement stays on one line.
    static func dataLiteral(_ text: String) -> String {
        var result = "'"
        result.reserveCapacity(text.utf8.count + 2)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "'": result += "''"
            case "\\": result += "\\\\"
            case "\0": result += "\\0"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\u{1A}": result += "\\Z"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "'"
    }

    /// Hex digits the server wrote (`HEX(…)`) as a literal of those bytes: `0x0A1B`, or `''` for none.
    static func hexLiteral(_ digits: String) -> String {
        digits.isEmpty ? "''" : "0x" + digits
    }

    /// Binary digits the server wrote (`BIN(…)`) as a bit-value literal: `b'101'`.
    static func bitLiteral(_ digits: String) -> String {
        "b'" + (digits.isEmpty ? "0" : digits) + "'"
    }

    /// Whether text is a number MySQL reads as one without quotes: an optional sign, digits with an optional point, and
    /// an optional exponent.
    static func isNumber(_ text: String) -> Bool {
        var bytes = Array(text.utf8)[...]
        if let first = bytes.first, first == UInt8(ascii: "-") || first == UInt8(ascii: "+") { bytes = bytes.dropFirst() }
        var digits = 0
        var sawPoint = false
        while let byte = bytes.first {
            if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                digits += 1
            } else if byte == UInt8(ascii: "."), !sawPoint {
                sawPoint = true
            } else {
                break
            }
            bytes = bytes.dropFirst()
        }
        guard digits > 0 else { return false }
        if let byte = bytes.first, byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E") {
            bytes = bytes.dropFirst()
            if let sign = bytes.first, sign == UInt8(ascii: "-") || sign == UInt8(ascii: "+") { bytes = bytes.dropFirst() }
            guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else { return false }
            return true
        }
        return bytes.isEmpty
    }

    /// A size in words: "1.5 KB" under a megabyte, "17.2 MB" from one.
    static func size(_ bytes: Int) -> String {
        guard bytes < 1 << 20 else { return TransferText.megabytes(bytes) }
        let kilobytes = Double(bytes) / 1024
        return kilobytes.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US"))) + " KB"
    }

    /// Bytes as upper-case hex digits.
    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for byte in bytes {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    // MARK: Session settings

    /// `sql_mode` with a mode added (once).
    static func sqlMode(_ mode: String, adding flag: String) -> String {
        var parts = modeParts(mode)
        if !parts.contains(where: { $0.caseInsensitiveCompare(flag) == .orderedSame }) { parts.append(flag) }
        return parts.joined(separator: ",")
    }

    /// `sql_mode` without the modes named (in any case).
    static func sqlMode(_ mode: String, removing flags: Set<String>) -> String {
        let upper = Set(flags.map { $0.uppercased() })
        return modeParts(mode).filter { !upper.contains($0.uppercased()) }.joined(separator: ",")
    }

    /// Whether `sql_mode` holds a mode.
    static func sqlMode(_ mode: String, has flag: String) -> Bool {
        modeParts(mode).contains { $0.caseInsensitiveCompare(flag) == .orderedSame }
    }

    /// Whether `sql_mode` has the server refuse a value a column can’t hold (in an InnoDB table), rather than change it.
    static func isStrict(_ mode: String) -> Bool {
        ["STRICT_TRANS_TABLES", "STRICT_ALL_TABLES", "TRADITIONAL"].contains { sqlMode(mode, has: $0) }
    }

    private static func modeParts(_ mode: String) -> [String] {
        mode.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The statements that let INSERTs keep an AUTO_INCREMENT column’s value 0 (rather than numbering the row), and
    /// those that put `sql_mode` back: the session’s mode is kept in `@<variable>` meanwhile.
    static func keepingZeroIdentity(variable: String) -> (enable: [String], disable: [String]) {
        (["SET @\(variable) = @@SESSION.sql_mode, SESSION sql_mode = CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'NO_AUTO_VALUE_ON_ZERO')"],
         ["SET SESSION sql_mode = @\(variable)"])
    }

    /// Puts a session that reads definitions and rows in settings of its own, whatever the connection’s: names quoted with
    /// backticks (no ANSI_QUOTES), CHAR values unpadded, TIMESTAMP values and defaults in UTC.
    static let plainSession = "SET SESSION sql_mode = '', time_zone = '+00:00', sql_quote_show_create = 1"

    /// Start a transaction whose reads, of every InnoDB table, are all of one moment, whatever the session’s own isolation
    /// (`SET TRANSACTION` is for the next transaction only, so nothing may come between the two).
    static let startSnapshot = ["SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY"]
    /// The server ended the whole transaction to break a deadlock (ER_LOCK_DEADLOCK).
    static let deadlock = 1213
    /// A lock wait timed out (ER_LOCK_WAIT_TIMEOUT): the statement is undone, or with `innodb_rollback_on_timeout` the whole
    /// transaction.
    static let lockTimeout = 1205

    /// Whether the server rolled the whole transaction back with an error. The error’s packet doesn’t say: a deadlock always
    /// does, a lock wait that timed out only where `innodb_rollback_on_timeout` is on.
    static func endsTransaction(_ number: Int?, rollsBackOnTimeout: Bool) -> Bool {
        number == deadlock || (number == lockTimeout && rollsBackOnTimeout)
    }

    /// A read refused because the table’s structure changed after the snapshot (ER_TABLE_DEF_CHANGED).
    static let changedTable = 1412
    /// A read of a table that isn’t there (ER_NO_SUCH_TABLE): dropped or renamed since it was listed.
    static let missingTable = 1146

    /// Has the session refuse a value a column can’t hold, rather than change it with a warning.
    static let refusingChangedValues = "SET SESSION sql_mode = CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'STRICT_ALL_TABLES')"
    /// Has the session keep an AUTO_INCREMENT column’s value 0, for a connection of its own that’s closed afterwards.
    static let keepingZeroIdentityForGood = "SET SESSION sql_mode = CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'NO_AUTO_VALUE_ON_ZERO')"

    // MARK: Comments

    /// Text as a `--` comment holds it: on one line, every line break (a name may hold one) made a space, so nothing in it
    /// can end the comment and run as SQL.
    static func commentText(_ text: String) -> String {
        text.components(separatedBy: .newlines).joined(separator: " ")
    }

    // MARK: Statements

    /// A delimiter for a statement written between `DELIMITER` lines: the first of `;;`, `$$`, `//`… that the
    /// statement’s text doesn’t hold anywhere.
    static func delimiter(for statement: String) -> String {
        // Byte by byte, as a splitter looks for it: a mark after a semicolon doesn’t hide it.
        let bytes = Array(statement.utf8)
        for candidate in [";;", "$$", "//", ";;;", "$$$", "///", "@@@@"] where !bytes.contains(Array(candidate.utf8)) {
            return candidate
        }
        var candidate = "$$$$"
        while bytes.contains(Array(candidate.utf8)) { candidate += "$" }
        return candidate
    }

    /// A statement as a script holds it: with `;` after it, or between `DELIMITER` lines when its text holds a `;` (a
    /// routine’s, trigger’s or event’s body), so a DELIMITER-aware splitter reads it whole. What ends the text before its
    /// delimiter is the first of these that PuggleDB’s own splitter reads back as that one statement: nothing, a line break
    /// (after a comment at its end), or a comment holding a quote (after a string that ends only in the `sql_mode` the body
    /// was made in, NO_BACKSLASH_ESCAPES, and is still open to a splitter that takes `\` as an escape).
    static func scriptStatement(_ statement: String, compound: Bool = false) -> String {
        let text = trimmedStatement(statement)
        guard compound || MySQLQuoting.contains(";", in: text) else { return text + ";\n" }
        let delimiter = delimiter(for: text)
        func script(_ ending: String) -> String { "DELIMITER " + delimiter + "\n" + text + ending + delimiter + "\nDELIMITER ;\n" }
        for ending in ["", "\n", " /*'*/", " /*\"*/", " /*`*/"] {
            let script = script(ending)
            if let read = try? MySQLDialect(server: nil).batches(in: script), read.count == 1, isWhole(read[0].text, of: text + ending) { return script }
        }
        return script("")
    }

    /// Whether a statement read from a script is all of `text`, the comments and white space at its end aside (a splitter
    /// leaves them out).
    private static func isWhole(_ read: String, of text: String) -> Bool {
        guard text.utf8.starts(with: read.utf8), !read.isEmpty else { return false }
        return MySQLTransferTokens(String(decoding: text.utf8.dropFirst(read.utf8.count), as: UTF8.self)).significant.isEmpty
    }

    /// The statement without the white space and semicolons around it.
    static func trimmedStatement(_ statement: String) -> String {
        var text = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// The first word of a statement, in upper case, after white space and comments: "CREATE", "DROP".
    static func firstWord(of statement: String) -> String {
        let tokens = MySQLTransferTokens(statement)
        return tokens.words.first.map { tokens.text(of: $0).uppercased() } ?? ""
    }

    /// The statement without its `DEFINER = user` clause, which the server would refuse to someone without the right to
    /// name another definer (and whose account may not be on the server a dump is restored on); whoever runs it becomes
    /// the definer. Only the clause before the object’s keyword is removed, never a view’s `SQL SECURITY DEFINER`.
    static func removingDefiner(_ statement: String) -> String {
        let tokens = MySQLTransferTokens(statement)
        let objectWords: Set<String> = ["VIEW", "PROCEDURE", "FUNCTION", "TRIGGER", "EVENT", "TABLE"]
        var index = 0
        let significant = tokens.significant
        while index < significant.count {
            let token = significant[index]
            let word = tokens.text(of: token).uppercased()
            if token.kind == .word, objectWords.contains(word) { return statement }
            if token.kind == .word, word == "DEFINER", index + 1 < significant.count, tokens.text(of: significant[index + 1]) == "=" {
                var end = index + 2
                guard end < significant.count else { return statement }
                // The user: CURRENT_USER or CURRENT_USER(), or a name (quoted or not) with an optional @host.
                if tokens.text(of: significant[end]).uppercased() == "CURRENT_USER" {
                    if end + 2 < significant.count, tokens.text(of: significant[end + 1]) == "(", tokens.text(of: significant[end + 2]) == ")" { end += 2 }
                } else if end + 2 < significant.count, tokens.text(of: significant[end + 1]) == "@" {
                    end += 2
                }
                return tokens.removing(from: token.start, to: significant[end].end)
            }
            index += 1
        }
        return statement
    }

    /// A trigger’s statement without `FOLLOWS other` or `PRECEDES other` after `FOR EACH ROW`: a dump makes a table’s
    /// triggers in the order they fire, which keeps that order without naming a trigger that may not be made yet.
    static func removingTriggerOrder(_ statement: String) -> String {
        let tokens = MySQLTransferTokens(statement)
        let significant = tokens.significant
        var index = 0
        while index + 2 < significant.count {
            let words = (0..<3).map { tokens.text(of: significant[index + $0]).uppercased() }
            if words == ["FOR", "EACH", "ROW"] {
                let next = index + 3
                guard next + 1 < significant.count else { return statement }
                let word = tokens.text(of: significant[next]).uppercased()
                guard word == "FOLLOWS" || word == "PRECEDES" else { return statement }
                return tokens.removing(from: significant[next].start, to: significant[next + 1].end)
            }
            index += 1
        }
        return statement
    }
}

/// A MySQL statement split into tokens, enough to find clauses in what `SHOW CREATE` writes: words, quoted names and
/// strings, comments, white space and single symbols, by their UTF-8 byte ranges.
struct MySQLTransferTokens {
    enum Kind: Equatable {
        case word, quoted, string, comment, space, symbol
    }

    struct Token: Equatable {
        var kind: Kind
        var start: Int
        var end: Int
    }

    let bytes: [UInt8]
    private(set) var tokens: [Token] = []

    init(_ text: String) {
        bytes = Array(text.utf8)
        var index = 0
        while index < bytes.count {
            let start = index
            let byte = bytes[index]
            let kind: Kind
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                while index < bytes.count, [UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r")].contains(bytes[index]) { index += 1 }
                kind = .space
            case UInt8(ascii: "`"):
                index = Self.endOfQuote(bytes, from: index, quote: byte, escapes: false)
                kind = .quoted
            case UInt8(ascii: "'"), UInt8(ascii: "\""):
                index = Self.endOfQuote(bytes, from: index, quote: byte, escapes: true)
                kind = .string
            case UInt8(ascii: "#"):
                while index < bytes.count, bytes[index] != UInt8(ascii: "\n") { index += 1 }
                kind = .comment
            case UInt8(ascii: "-") where index + 2 < bytes.count && bytes[index + 1] == UInt8(ascii: "-") && [UInt8(ascii: " "), UInt8(ascii: "\t")].contains(bytes[index + 2]):
                while index < bytes.count, bytes[index] != UInt8(ascii: "\n") { index += 1 }
                kind = .comment
            case UInt8(ascii: "/") where index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "*"):
                index += 2
                while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) { index += 1 }
                index = min(index + 2, bytes.count)
                kind = .comment
            default:
                if Self.isWordByte(byte) {
                    while index < bytes.count, Self.isWordByte(bytes[index]) { index += 1 }
                    kind = .word
                } else {
                    index += 1
                    kind = .symbol
                }
            }
            tokens.append(Token(kind: kind, start: start, end: index))
        }
    }

    /// The tokens that aren’t white space or comments.
    var significant: [Token] { tokens.filter { $0.kind != .space && $0.kind != .comment } }

    /// The words, in order.
    var words: [Token] { tokens.filter { $0.kind == .word } }

    func text(of token: Token) -> String {
        String(decoding: bytes[token.start..<token.end], as: UTF8.self)
    }

    /// The text with bytes `start..<end` taken out, and the white space after them, so one space is left between
    /// what was on either side.
    func removing(from start: Int, to end: Int) -> String {
        var after = end
        while after < bytes.count, [UInt8(ascii: " "), UInt8(ascii: "\t")].contains(bytes[after]) { after += 1 }
        return String(decoding: bytes[..<start] + bytes[after...], as: UTF8.self)
    }

    /// Letters, digits, `_`, `$`, and every byte of a character outside ASCII.
    private static func isWordByte(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$") || byte >= 0x80
    }

    /// Where a quoted name or string that starts at `start` ends: after its closing quote (a doubled quote, or with
    /// `escapes` a backslash, doesn’t close it), or at the end of the text.
    private static func endOfQuote(_ bytes: [UInt8], from start: Int, quote: UInt8, escapes: Bool) -> Int {
        var index = start + 1
        while index < bytes.count {
            let byte = bytes[index]
            if escapes, byte == UInt8(ascii: "\\") {
                index += 2
                continue
            }
            if byte == quote {
                if index + 1 < bytes.count, bytes[index + 1] == quote {
                    index += 2
                    continue
                }
                return index + 1
            }
            index += 1
        }
        return bytes.count
    }
}

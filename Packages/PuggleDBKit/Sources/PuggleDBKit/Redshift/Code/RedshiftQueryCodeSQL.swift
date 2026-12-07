import Foundation

/// A Redshift statement's SQL as the drivers take it. Redshift reads it as PostgreSQL 8.0 did: a backslash inside a
/// `'…'` string escapes the next character (`'it\'s'`), quoted names double their quotes, block comments nest, and
/// `$tag$…$tag$` quotes a body. `$n` outside those is a parameter. Drivers that read the SQL before sending it (to find
/// their own placeholders, or to split it at semicolons) read strings as PostgreSQL does today, without backslash
/// escapes, so for them the SQL is rewritten into a form both read alike.
enum RedshiftQueryCodeSQL {
    /// What a stretch of SQL is.
    enum Kind: Hashable {
        case text
        /// `'…'`, without a one-letter prefix (`E`, `N`, `B`, `X`) before it, which stays in the text.
        case string
        case quotedName
        /// `-- …`, without the line break that ends it.
        case lineComment
        case blockComment
        case dollarString
        /// `$n`, with its number.
        case placeholder(Int)
    }

    struct Piece: Hashable {
        var kind: Kind
        var scalars: [Unicode.Scalar]
    }

    // MARK: Reading

    /// The SQL in pieces, in order; together they are the SQL as written.
    static func pieces(_ sql: String) -> [Piece] {
        let s = Array(sql.unicodeScalars)
        var pieces: [Piece] = []
        var text: [Unicode.Scalar] = []
        func add(_ kind: Kind, _ range: Range<Int>) {
            if !text.isEmpty {
                pieces.append(Piece(kind: .text, scalars: text))
                text = []
            }
            pieces.append(Piece(kind: kind, scalars: Array(s[range])))
        }
        var index = 0
        while index < s.count {
            let scalar = s[index]
            let next: Unicode.Scalar? = index + 1 < s.count ? s[index + 1] : nil
            let afterWord = index > 0 && isWord(s[index - 1])
            if scalar == "'" {
                let end = stringEnd(s, from: index)
                add(.string, index..<end)
                index = end
            } else if scalar == "\"" {
                let end = quotedNameEnd(s, from: index)
                add(.quotedName, index..<end)
                index = end
            } else if scalar == "-", next == "-" {
                var end = index + 2
                while end < s.count, s[end] != "\n", s[end] != "\r" { end += 1 }
                add(.lineComment, index..<end)
                index = end
            } else if scalar == "/", next == "*" {
                let end = blockCommentEnd(s, from: index)
                add(.blockComment, index..<end)
                index = end
            } else if scalar == "$", !afterWord, let next, ("0"..."9").contains(next) {
                var end = index + 1
                while end < s.count, ("0"..."9").contains(s[end]) { end += 1 }
                if let number = Int(String(String.UnicodeScalarView(s[(index + 1)..<end]))), number > 0 {
                    add(.placeholder(number), index..<end)
                } else {
                    text += s[index..<end]
                }
                index = end
            } else if scalar == "$", !afterWord, let tag = dollarTag(s, at: index) {
                let end = dollarStringEnd(s, from: index, tag: tag)
                add(.dollarString, index..<end)
                index = end
            } else {
                text.append(scalar)
                index += 1
            }
        }
        if !text.isEmpty { pieces.append(Piece(kind: .text, scalars: text)) }
        return pieces
    }

    /// The end (past its closing quote) of the string whose quote is at `start`: a backslash escapes the next
    /// character, and a doubled quote is one quote. An unclosed string runs to the end.
    private static func stringEnd(_ s: [Unicode.Scalar], from start: Int) -> Int {
        var index = start + 1
        while index < s.count {
            switch s[index] {
            case "\\":
                index += 2
            case "'":
                if index + 1 < s.count, s[index + 1] == "'" { index += 2 } else { return index + 1 }
            default:
                index += 1
            }
        }
        return s.count
    }

    private static func quotedNameEnd(_ s: [Unicode.Scalar], from start: Int) -> Int {
        var index = start + 1
        while index < s.count {
            if s[index] == "\"" {
                if index + 1 < s.count, s[index + 1] == "\"" { index += 2 } else { return index + 1 }
            } else {
                index += 1
            }
        }
        return s.count
    }

    /// The end of the block comment at `start`, counting the comments nested in it.
    private static func blockCommentEnd(_ s: [Unicode.Scalar], from start: Int) -> Int {
        var depth = 0
        var index = start
        while index < s.count {
            if s[index] == "/", index + 1 < s.count, s[index + 1] == "*" {
                depth += 1
                index += 2
            } else if s[index] == "*", index + 1 < s.count, s[index + 1] == "/" {
                depth -= 1
                index += 2
                if depth == 0 { return index }
            } else {
                index += 1
            }
        }
        return s.count
    }

    /// The dollar quote's tag at `start` (`$$`, `$body$`), or nil when the `$` doesn't open one.
    private static func dollarTag(_ s: [Unicode.Scalar], at start: Int) -> [Unicode.Scalar]? {
        var index = start + 1
        guard index < s.count else { return nil }
        if s[index] != "$" {
            guard isTagStart(s[index]) else { return nil }
            while index < s.count, isTagStart(s[index]) || ("0"..."9").contains(s[index]) { index += 1 }
            guard index < s.count, s[index] == "$" else { return nil }
        }
        return Array(s[start...index])
    }

    private static func dollarStringEnd(_ s: [Unicode.Scalar], from start: Int, tag: [Unicode.Scalar]) -> Int {
        var index = start + tag.count
        while index + tag.count <= s.count {
            if s[index] == "$", Array(s[index..<(index + tag.count)]) == tag { return index + tag.count }
            index += 1
        }
        return s.count
    }

    /// A character of a name or keyword, which a `$` after it continues rather than starting a parameter or a quote.
    static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        isTagStart(scalar) || ("0"..."9").contains(scalar) || scalar == "$"
    }

    private static func isTagStart(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || scalar == "_" || scalar.value >= 0x80
    }

    /// The statements in the SQL, split at each semicolon outside strings, names, comments and quoted bodies, without
    /// the white space around them; a stretch of only white space and comments isn't one.
    static func statements(_ sql: String) -> [String] {
        var statements: [String] = []
        var current: [Unicode.Scalar] = []
        var hasCode = false
        func finish() {
            let text = String(String.UnicodeScalarView(current)).trimmingCharacters(in: .whitespacesAndNewlines)
            if hasCode, !text.isEmpty { statements.append(text) }
            current = []
            hasCode = false
        }
        for piece in pieces(sql) {
            switch piece.kind {
            case .text:
                for scalar in piece.scalars {
                    if scalar == ";" {
                        finish()
                    } else {
                        current.append(scalar)
                        if !scalar.properties.isWhitespace { hasCode = true }
                    }
                }
            case .lineComment, .blockComment:
                current += piece.scalars
            case .string, .quotedName, .dollarString, .placeholder:
                current += piece.scalars
                hasCode = true
            }
        }
        finish()
        return statements
    }

    /// Whether a quoted name holds a quote after an odd run of backslashes: Redshift reads each backslash in a name as
    /// itself, but a driver that reads backslash escapes in quoted names would take that quote for an escaped one.
    static func hasBackslashQuoteInName(_ sql: String) -> Bool {
        pieces(sql).contains { piece in
            guard piece.kind == .quotedName else { return false }
            var backslashes = 0
            for scalar in piece.scalars.dropFirst() {
                if scalar == "\\" {
                    backslashes += 1
                } else {
                    if scalar == "\"", backslashes % 2 == 1 { return true }
                    backslashes = 0
                }
            }
            return false
        }
    }

    /// The parameter numbers the statement uses, in order of first use.
    static func placeholderNumbers(in sql: String) -> [Int] {
        var numbers: [Int] = []
        for piece in pieces(sql) {
            if case .placeholder(let number) = piece.kind, !numbers.contains(number) { numbers.append(number) }
        }
        return numbers
    }

    // MARK: Writing

    /// How a driver needs the SQL written.
    struct Style {
        /// Writes a parameter, given its place among the parameters written so far (from 1) and its own number.
        var placeholder: (_ position: Int, _ number: Int) -> String
        /// Doubles each `%` outside strings, names and comments, for a driver that formats the statement with `%s`.
        var doublesPercent = false
        /// Writes each `?` outside strings, names and comments as `??`, which the driver sends as one `?`.
        var escapesQuestionMarks = false
        /// Puts a space after a `:` that a driver would take for the start of a `:name` placeholder.
        var spacesColons = false
        /// Writes each `\'` in a string as `''`, and leaves out an `E` before a string (Redshift reads every string's
        /// backslashes), so a driver that reads no backslash escapes finds where each string ends.
        var plainStrings = false
        /// Writes dollar-quoted bodies as `'…'` strings, and nested comments as one comment, for drivers that read
        /// neither.
        var plainQuotes = false
    }

    /// What writing the SQL in a style changed, for the programs' notes.
    struct Rewrite {
        var sql: String
        /// The parameter number of each placeholder, in the order they're written.
        var order: [Int]
        var changedStrings = false
        var changedDollarStrings = false
        var changedComments = false
        var changedColons = false
    }

    /// The SQL written in `style`.
    static func rewritten(_ sql: String, style: Style) -> Rewrite {
        var output: [Unicode.Scalar] = []
        var rewrite = Rewrite(sql: "", order: [])
        let pieces = pieces(sql)
        for (index, piece) in pieces.enumerated() {
            let previous = index > 0 ? pieces[index - 1].kind : nil
            switch piece.kind {
            case .placeholder(let number):
                rewrite.order.append(number)
                output += style.placeholder(rewrite.order.count, number).unicodeScalars
            case .text:
                var scalars = piece.scalars
                // A `--` comment that a lone carriage return ends would run on to the next line feed for some drivers.
                if style.plainQuotes, previous == .lineComment, scalars.first == "\r", scalars.count == 1 || scalars[1] != "\n" {
                    scalars[0] = "\n"
                    rewrite.changedComments = true
                }
                for (offset, scalar) in scalars.enumerated() {
                    let before: Unicode.Scalar? = offset > 0 ? scalars[offset - 1] : nil
                    let after: Unicode.Scalar? = offset + 1 < scalars.count ? scalars[offset + 1] : nil
                    switch scalar {
                    case "%" where style.doublesPercent:
                        output += ["%", "%"]
                    case "?" where style.escapesQuestionMarks:
                        output += ["?", "?"]
                    case ":" where style.spacesColons && before != ":" && after != ":" && after.map(isBindCharacter) == true:
                        output += [":", " "]
                        rewrite.changedColons = true
                    default:
                        output.append(scalar)
                    }
                }
            case .string:
                if style.plainStrings {
                    var scalars = piece.scalars
                    let changed = plainString(&scalars)
                    if prefix(&output) || changed { rewrite.changedStrings = true }
                    output += scalars
                } else {
                    output += piece.scalars
                }
            case .dollarString where style.plainQuotes:
                output += stringFromDollarQuote(piece.scalars)
                rewrite.changedDollarStrings = true
            case .blockComment where style.plainQuotes:
                let flattened = flatComment(piece.scalars)
                if flattened != piece.scalars { rewrite.changedComments = true }
                output += flattened
                // `*/*` reads as the start of another comment to a driver that doesn't count them.
                if index + 1 < pieces.count, pieces[index + 1].scalars.first == "*" { output.append(" ") }
            case .quotedName, .lineComment, .blockComment, .dollarString:
                output += piece.scalars
            }
        }
        rewrite.sql = String(String.UnicodeScalarView(output))
        return rewrite
    }

    /// A character that continues a `:name` placeholder for drivers that look for them.
    private static func isBindCharacter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "_"
    }

    /// Rewrites each `\'` in a string as `''`, which Redshift reads the same way; whether anything changed.
    private static func plainString(_ scalars: inout [Unicode.Scalar]) -> Bool {
        guard scalars.count > 2 else { return false }
        var result: [Unicode.Scalar] = [scalars[0]]
        var index = 1
        var changed = false
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\", index + 1 < scalars.count {
                if scalars[index + 1] == "'" {
                    result += ["'", "'"]
                    changed = true
                } else {
                    result += [scalar, scalars[index + 1]]
                }
                index += 2
            } else {
                result.append(scalar)
                index += 1
            }
        }
        scalars = result
        return changed
    }

    /// Before a string: leaves out a lone `E` (Redshift reads backslashes in every string, so it means nothing), and puts
    /// a space between a name and the string, which some drivers would read as an `E'…'` string when the name ends in
    /// E. Whether it changed anything.
    private static func prefix(_ output: inout [Unicode.Scalar]) -> Bool {
        guard let last = output.last, isWord(last) else { return false }
        let alone = output.count == 1 || !isWord(output[output.count - 2])
        if alone {
            if last == "E" || last == "e" {
                output.removeLast()
                return true
            }
            // N'…', B'…' and X'…' keep their letter.
            if ["N", "n", "B", "b", "X", "x"].contains(last) { return false }
        }
        output.append(" ")
        return true
    }

    /// A dollar-quoted body as a `'…'` string, its quotes and backslashes doubled.
    private static func stringFromDollarQuote(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        guard let tagEnd = scalars.dropFirst().firstIndex(of: "$") else { return scalars }
        let tagLength = tagEnd + 1
        let closed = scalars.count >= tagLength * 2 && Array(scalars.suffix(tagLength)) == Array(scalars.prefix(tagLength))
        let body = closed ? scalars[tagLength..<(scalars.count - tagLength)] : scalars[tagLength...]
        var result: [Unicode.Scalar] = ["'"]
        for scalar in body {
            if scalar == "'" || scalar == "\\" { result.append(scalar) }
            result.append(scalar)
        }
        if closed { result.append("'") }
        return result
    }

    /// A block comment with the comments nested in it opened and closed with a space between their marks (`/ *`,
    /// `* /`), so it reads as one comment to a driver that doesn't count them.
    private static func flatComment(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        guard scalars.count >= 4 else { return scalars }
        let closed = scalars.suffix(2) == ["*", "/"]
        let innerEnd = closed ? scalars.count - 2 : scalars.count
        var result: [Unicode.Scalar] = ["/", "*"]
        var index = 2
        while index < innerEnd {
            let scalar = scalars[index]
            if index + 1 < innerEnd, (scalar == "/" && scalars[index + 1] == "*") || (scalar == "*" && scalars[index + 1] == "/") {
                result += [scalar, " ", scalars[index + 1]]
                index += 2
            } else {
                result.append(scalar)
                index += 1
            }
        }
        if closed { result += ["*", "/"] }
        return result
    }

    /// The statement with each parameter numbered in order of first use (`$2 … $1` becomes `$1 … $2`), so a driver
    /// that sends `$n` itself sends no parameter the statement doesn't use; and the original number of each.
    static func renumbered(_ sql: String) -> (sql: String, order: [Int]) {
        var order: [Int] = []
        var output = ""
        for piece in pieces(sql) {
            if case .placeholder(let number) = piece.kind {
                if !order.contains(number) { order.append(number) }
                output += "$\(order.firstIndex(of: number)! + 1)"
            } else {
                output.unicodeScalars += piece.scalars
            }
        }
        return (output, order)
    }

    /// The statement split where its parameters go, and the number of the parameter in each gap, in order: the text
    /// before the first, between each two, and after the last.
    static func split(_ sql: String) -> (pieces: [String], order: [Int]) {
        var pieces = [""]
        var order: [Int] = []
        for piece in self.pieces(sql) {
            if case .placeholder(let number) = piece.kind {
                order.append(number)
                pieces.append("")
            } else {
                pieces[pieces.count - 1].unicodeScalars += piece.scalars
            }
        }
        return (pieces, order)
    }
}

import Foundation

/// One statement of a client's text as the rules read it: its significant tokens (no spaces or comments), without the
/// `;` that ends it. Positions are indices into those tokens; `byteRange` and the edits work in the text's bytes.
struct RedshiftStandInStatementTokens: Sendable {
    /// The whole client text the statement is part of.
    let tokens: RedshiftStandInTokens
    /// The indices into `tokens.tokens` of the statement's significant tokens, the ending `;` left out.
    let indices: [Int]
    /// Where the statement's own tokens start and end in `tokens.tokens`, spaces and comments inside included.
    let tokenRange: Range<Int>

    init?(_ tokens: RedshiftStandInTokens, range: Range<Int>) {
        var indices: [Int] = []
        for index in range where tokens.tokens[index].isSignificant {
            indices.append(index)
        }
        if let last = indices.last, tokens.tokens[last].kind == .punctuation, tokens.bytes[tokens.tokens[last].range.lowerBound] == UInt8(ascii: ";") {
            indices.removeLast()
        }
        guard let first = indices.first, let last = indices.last else { return nil }
        self.tokens = tokens
        self.indices = indices
        tokenRange = first..<(last + 1)
    }

    /// The number of significant tokens.
    var count: Int { indices.count }

    /// The token at `index`, or nil past the end.
    func token(_ index: Int) -> RedshiftStandInToken? {
        index >= 0 && index < indices.count ? tokens.tokens[indices[index]] : nil
    }

    /// The statement's text, from its first significant token to its last.
    var byteRange: Range<Int> {
        tokens.tokens[indices[0]].range.lowerBound..<tokens.tokens[indices[indices.count - 1]].range.upperBound
    }

    var text: String { tokens.text(byteRange) }

    /// The bytes from the start of token `from` to the end of token `through`.
    func byteRange(_ from: Int, through: Int) -> Range<Int> {
        tokens.tokens[indices[from]].range.lowerBound..<tokens.tokens[indices[through]].range.upperBound
    }

    /// The text from the start of token `from` to the end of token `through`, as written.
    func text(_ from: Int, through: Int) -> String {
        from > through ? "" : tokens.text(byteRange(from, through: through))
    }

    /// The text of token `index`, as written; empty past the end.
    func text(_ index: Int) -> String {
        token(index).map { tokens.text($0) } ?? ""
    }

    /// Token `index`'s word in upper case; empty for anything else.
    func keyword(_ index: Int) -> String {
        token(index).map { tokens.keyword($0) } ?? ""
    }

    /// Whether token `index` is the word `upper` (written in upper case), in any case. Compares bytes, so it's cheap on
    /// long statements.
    func isWord(_ index: Int, _ upper: String) -> Bool {
        guard let token = token(index), token.kind == .word, token.range.count == upper.utf8.count else { return false }
        var position = token.range.lowerBound
        for expected in upper.utf8 {
            let byte = tokens.bytes[position]
            if byte != expected, !(byte >= 0x61 && byte <= 0x7A && byte - 0x20 == expected) { return false }
            position += 1
        }
        return true
    }

    /// Whether token `index` is any of the words `uppers`.
    func isWord(_ index: Int, oneOf uppers: Set<String>) -> Bool {
        guard let token = token(index), token.kind == .word, token.range.count <= 40 else { return false }
        return uppers.contains(tokens.keyword(token))
    }

    /// Whether token `index` is the punctuation character `character`.
    func isPunctuation(_ index: Int, _ character: Character) -> Bool {
        guard let token = token(index), token.kind == .punctuation, token.range.count == 1, let ascii = character.asciiValue else { return false }
        return tokens.bytes[token.range.lowerBound] == ascii
    }

    /// Whether token `index` is `::`.
    func isCast(_ index: Int) -> Bool {
        guard let token = token(index), token.kind == .punctuation, token.range.count == 2 else { return false }
        return tokens.bytes[token.range.lowerBound] == UInt8(ascii: ":")
    }

    /// Whether token `index` is the operator `symbol`.
    func isOperator(_ index: Int, _ symbol: String) -> Bool {
        guard let token = token(index), token.kind == .operatorSymbol else { return false }
        return tokens.text(token) == symbol
    }

    /// Whether token `index` is a name: a word or a quoted name.
    func isName(_ index: Int) -> Bool {
        guard let token = token(index) else { return false }
        return token.kind == .word || token.kind == .quotedName
    }

    /// The name token `index` stands for: a word in lower case, a quoted name folded unless `caseSensitive`.
    func name(_ index: Int, caseSensitive: Bool, keepCase: Bool = false) -> String? {
        token(index).flatMap { tokens.name($0, caseSensitive: caseSensitive, keepCase: keepCase) }
    }

    /// The value a string token stands for, its escapes resolved; nil for anything else.
    func stringValue(_ index: Int) -> String? {
        token(index).flatMap { tokens.stringValue($0) }
    }

    /// Whether token `index` is an ordinary string, `E'…'` or a dollar-quoted string.
    func isString(_ index: Int) -> Bool {
        guard let token = token(index) else { return false }
        return token.kind == .string || token.kind == .escapeString || token.kind == .dollarString
    }

    /// The index of the `)` or `]` that closes the bracket at `open`, or nil when it isn't closed in the statement.
    func closing(_ open: Int) -> Int? {
        guard let opener = token(open), opener.kind == .punctuation else { return nil }
        let openByte = tokens.bytes[opener.range.lowerBound]
        let closeByte: UInt8
        switch openByte {
        case UInt8(ascii: "("): closeByte = UInt8(ascii: ")")
        case UInt8(ascii: "["): closeByte = UInt8(ascii: "]")
        default: return nil
        }
        var depth = 0
        var index = open
        while index < indices.count {
            let token = tokens.tokens[indices[index]]
            if token.kind == .punctuation {
                let byte = tokens.bytes[token.range.lowerBound]
                if byte == openByte {
                    depth += 1
                } else if byte == closeByte {
                    depth -= 1
                    if depth == 0 { return index }
                }
            }
            index += 1
        }
        return nil
    }

    /// The top-level pieces between `from` and `before` (exclusive) split at commas outside brackets, as index ranges.
    func commaSeparated(from: Int, before end: Int) -> [Range<Int>] {
        var pieces: [Range<Int>] = []
        var start = from
        var index = from
        while index < end {
            if isPunctuation(index, "(") || isPunctuation(index, "["), let close = closing(index) {
                index = close + 1
                continue
            }
            if isPunctuation(index, ",") {
                pieces.append(start..<index)
                start = index + 1
            }
            index += 1
        }
        if start < end || !pieces.isEmpty { pieces.append(start..<end) }
        return pieces
    }

    /// The first index at or after `from` (and before `end`) whose token is the word `upper` outside brackets.
    func firstWord(_ upper: String, from: Int, before end: Int? = nil) -> Int? {
        let end = end ?? count
        var index = from
        while index < end {
            if isPunctuation(index, "(") || isPunctuation(index, "["), let close = closing(index) {
                index = close + 1
                continue
            }
            if isWord(index, upper) { return index }
            index += 1
        }
        return nil
    }

    /// The 1-based character position of token `index` in the client's text, as PostgreSQL reports error positions.
    func position(_ index: Int) -> Int? {
        token(index).map { tokens.characterPosition(ofByte: $0.range.lowerBound) }
    }

    /// A qualified name starting at `index`: its parts (`database.schema.table`, `schema.table` or `table`) and the
    /// index just past it. Nil when no name starts there.
    func qualifiedName(at index: Int) -> (parts: [Int], end: Int)? {
        guard isName(index) else { return nil }
        var parts = [index]
        var next = index + 1
        while isPunctuation(next, "."), isName(next + 1) {
            parts.append(next + 1)
            next += 2
        }
        return (parts, next)
    }
}

import Foundation

/// A split text’s code tokens, by position, with the helpers its readers share (the classifier, the read-only checks,
/// the formatter and completions): comments, comment markers, a hint’s words, client commands and delimiters left out.
struct MySQLTokenList: Sendable {
    /// The split it reads.
    let split: MySQLSplit
    /// Indices into the source’s tokens of the code tokens, in order.
    let significant: [Int]
    /// Each statement’s code tokens, by position, in the split’s order.
    let statements: [Range<Int>]
    /// The bare words, in lower case, by position (nil for other tokens), worked out once.
    private let words: [String?]

    /// The list of a split’s code tokens.
    init(_ split: MySQLSplit) {
        self.split = split
        let tokens = split.source.tokens
        var significant: [Int] = []
        significant.reserveCapacity(tokens.count)
        for (index, token) in tokens.enumerated() where Self.isCode(token) { significant.append(index) }
        self.significant = significant
        var statements: [Range<Int>] = []
        var position = 0
        for span in split.statements {
            while position < significant.count, significant[position] < span.tokens.lowerBound { position += 1 }
            let start = position
            while position < significant.count, significant[position] < span.tokens.upperBound { position += 1 }
            statements.append(start..<position)
        }
        self.statements = statements
        words = significant.map { split.source.word(tokens[$0]) }
    }

    /// The list of `text`’s code tokens.
    init(_ text: String, mode: MySQLSyntaxMode = MySQLSyntaxMode()) {
        self.init(MySQLSplit(text, mode: mode))
    }

    /// Whether a token is code the server reads, rather than a comment, a comment’s marker, a hint’s word, a client
    /// command or a delimiter.
    static func isCode(_ token: MySQLToken) -> Bool {
        switch token.kind {
        case .comment, .conditionalStart, .hintStart, .commentEnd, .directive, .delimiter: false
        default: !token.isInHint
        }
    }

    /// The text and its tokens.
    var source: MySQLSource { split.source }

    /// How many code tokens there are.
    var count: Int { significant.count }

    /// The token at a position, nil past either end.
    func token(_ position: Int) -> MySQLToken? {
        significant.indices.contains(position) ? split.source.tokens[significant[position]] : nil
    }

    /// The bare word at a position, in lower case; nil for another kind of token.
    func word(_ position: Int) -> String? {
        words.indices.contains(position) ? words[position] : nil
    }

    /// Whether the token at a position is the bare word `word`.
    func isWord(_ position: Int, _ word: String) -> Bool {
        self.word(position) == word
    }

    /// Whether the token at a position is punctuation or an operator written `mark`.
    func isMark(_ position: Int, _ mark: String) -> Bool {
        split.source.isMark(token(position), mark)
    }

    /// Whether the token at a position can be a name: a word that isn’t reserved, or a quoted name.
    func isName(_ position: Int) -> Bool {
        guard let token = token(position) else { return false }
        switch token.kind {
        case .word: return !MySQLVocabulary.reservedKeywords.contains(word(position) ?? "")
        case .quotedName: return true
        default: return false
        }
    }

    /// The name a word or quoted name at a position stands for, unquoted.
    func name(_ position: Int) -> String? {
        token(position).flatMap { split.source.name($0) }
    }

    /// The position of the `)` that closes the `(` at `open`, or `limit` when it isn’t closed before it.
    func closing(_ open: Int, limit: Int) -> Int {
        var depth = 0
        var position = open
        while position < limit {
            if isMark(position, "(") {
                depth += 1
            } else if isMark(position, ")") {
                depth -= 1
                if depth == 0 { return position }
            }
            position += 1
        }
        return limit
    }

    /// The UTF-16 range from the first token of `positions` to the end of its last.
    func range(_ positions: Range<Int>) -> NSRange {
        guard let first = token(positions.lowerBound), let last = token(positions.upperBound - 1) else { return NSRange(location: 0, length: 0) }
        return NSRange(location: first.range.location, length: last.end - first.range.location)
    }

    /// The text from the first token of `positions` to the end of its last, as written.
    func text(_ positions: Range<Int>) -> String {
        positions.isEmpty ? "" : split.source.text(range(positions))
    }

    /// Whether two tokens touch, with nothing between them.
    func touches(_ first: Int, _ second: Int) -> Bool {
        guard let a = token(first), let b = token(second) else { return false }
        return a.end == b.range.location
    }

    /// The statement holding a position, by index into `statements`.
    func statementIndex(of position: Int) -> Int? {
        var low = 0
        var high = statements.count - 1
        while low <= high {
            let middle = (low + high) / 2
            let range = statements[middle]
            if position < range.lowerBound {
                high = middle - 1
            } else if position >= range.upperBound {
                low = middle + 1
            } else {
                return middle
            }
        }
        return nil
    }
}

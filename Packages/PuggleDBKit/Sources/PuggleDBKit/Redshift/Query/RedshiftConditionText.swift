import Foundation

/// SQL from a Redshift table tab's filter bar, read token by token with the dialect's own tokens
/// (`RedshiftDialect.tokens(in:)`): words, quoted names, strings, numbers, operators, punctuation and comments.
///
/// Strings are read as Redshift reads them: a backslash escapes the character after it, as a doubled quote stands for
/// one. Names are read as Redshift resolves them: a bare word folded to lower case, and a quoted name as written, folded
/// too unless the session keeps the case of quoted names (`enable_case_sensitive_identifier`).
struct RedshiftConditionText {
    /// The text, in the UTF-16 units the tokens' ranges count.
    let text: NSString
    /// Every token, comments included.
    let all: [RelationalToken]
    /// The tokens without comments.
    let tokens: [RelationalToken]
    let dialect: RedshiftDialect

    init(_ text: String, dialect: RedshiftDialect) {
        self.text = text as NSString
        all = dialect.tokens(in: text)
        tokens = all.filter { $0.kind != .comment }
        self.dialect = dialect
    }

    // MARK: Text

    func text(of token: RelationalToken) -> String {
        text.substring(with: token.range)
    }

    /// The text from the start of token `first` to the end of token `last` (both in `tokens`).
    func text(_ range: Range<Int>) -> String {
        guard let first = range.first else { return "" }
        let start = tokens[first].range.location
        return text.substring(with: NSRange(location: start, length: NSMaxRange(tokens[range.upperBound - 1].range) - start))
    }

    /// Whether the text can be read token by token: it has no comment, no string or quoted name left open, no string
    /// of another form than `'…'` (whose end the reader can't check), and nothing between its tokens but white space.
    var isPlain: Bool {
        var end = 0
        for token in all {
            if token.range.location > end {
                let gap = text.substring(with: NSRange(location: end, length: token.range.location - end))
                guard gap.allSatisfy(\.isWhitespace) else { return false }
            }
            end = NSMaxRange(token.range)
            switch token.kind {
            case .comment:
                return false
            case .string:
                guard Self.stringValue(text(of: token)) != nil else { return false }
            case .quotedIdentifier:
                guard Self.quotedName(text(of: token)) != nil else { return false }
            default:
                break
            }
        }
        let rest = text.substring(from: min(end, text.length))
        return rest.allSatisfy(\.isWhitespace)
    }

    // MARK: Tokens

    /// A word's text in lower case, when the token is a bare word (a keyword, a name, a function's or a type's).
    func word(_ token: RelationalToken) -> String? {
        guard [.keyword, .identifier, .function, .type].contains(token.kind) else { return nil }
        let written = text(of: token)
        guard Self.isBareWord(written) else { return nil }
        return Self.folded(written)
    }

    func word(at index: Int) -> String? {
        tokens.indices.contains(index) ? word(tokens[index]) : nil
    }

    func isWord(_ index: Int, _ word: String) -> Bool {
        self.word(at: index) == word
    }

    /// Whether the token at `index` is an operator or punctuation written exactly `mark`.
    func isMark(_ index: Int, _ mark: String) -> Bool {
        guard tokens.indices.contains(index) else { return false }
        let token = tokens[index]
        return (token.kind == .operator || token.kind == .punctuation) && text(of: token) == mark
    }

    /// The value of the string at `index`, when it's one whole `'…'` literal.
    func stringValue(at index: Int) -> String? {
        guard tokens.indices.contains(index), tokens[index].kind == .string else { return nil }
        return Self.stringValue(text(of: tokens[index]))
    }

    /// The column the token at `index` names, as Redshift resolves it: a bare word that needs no quotes (so not a
    /// reserved word), folded to lower case; a quoted name, unquoted (and folded unless the session keeps its case). Nil
    /// for anything else, and for a word that calls a function or qualifies a name (`f(`, `t.`).
    func name(at index: Int) -> String? {
        guard tokens.indices.contains(index), !isMark(index + 1, "("), !isMark(index + 1, ".") else { return nil }
        let token = tokens[index]
        switch token.kind {
        case .quotedIdentifier:
            guard let name = Self.quotedName(text(of: token)) else { return nil }
            return dialect.isCaseSensitiveIdentifier ? name : Self.folded(name)
        case .keyword, .identifier, .function, .type:
            let written = text(of: token)
            guard Self.isBareWord(written) else { return nil }
            let name = Self.folded(written)
            return dialect.quoteIdentifier(name) == name ? name : nil
        default:
            return nil
        }
    }

    /// Whether two column names are one to Redshift: the same, scalar by scalar, after folding unless the session keeps
    /// the case of quoted names.
    static func isSameName(_ left: String, _ right: String, caseSensitive: Bool) -> Bool {
        caseSensitive ? ScalarName.same(left, right) : ScalarName.same(folded(left), folded(right))
    }

    // MARK: Pieces

    /// The pieces of `range` between its top-level `separator`s (a word, or "," for commas): outside parentheses,
    /// brackets and CASE … END, and for AND not the one a BETWEEN takes.
    func pieces(_ range: Range<Int>, at separator: String) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = range.lowerBound
        var depth = 0
        var cases = 0
        var betweens = 0
        for index in range {
            if isMark(index, "(") || isMark(index, "[") {
                depth += 1
            } else if isMark(index, ")") || isMark(index, "]") {
                depth -= 1
            } else if depth == 0, let word = word(at: index) {
                if word == "case" {
                    cases += 1
                } else if word == "end", cases > 0 {
                    cases -= 1
                } else if cases == 0 {
                    if word == "between" {
                        betweens += 1
                    } else if word == "and", betweens > 0 {
                        betweens -= 1
                    } else if word == separator {
                        result.append(start..<index)
                        start = index + 1
                    }
                }
            } else if depth == 0, cases == 0, separator == ",", isMark(index, ",") {
                result.append(start..<index)
                start = index + 1
            }
        }
        result.append(start..<range.upperBound)
        return result
    }

    /// Whether `range` is one parenthesized group.
    func isWrapped(_ range: Range<Int>) -> Bool {
        guard range.count >= 2, isMark(range.lowerBound, "("), isMark(range.upperBound - 1, ")") else { return false }
        var depth = 0
        for index in range {
            if isMark(index, "(") { depth += 1 } else if isMark(index, ")") { depth -= 1 }
            if depth == 0 { return index == range.upperBound - 1 }
        }
        return false
    }

    /// Whether the text has an AND or OR outside parentheses (not a BETWEEN's AND).
    var hasTopLevelBoolean: Bool {
        let all = 0..<tokens.count
        return pieces(all, at: "or").count > 1 || pieces(all, at: "and").count > 1
    }

    /// Whether the text ends in a `--` comment, which runs to the end of its line.
    var endsInLineComment: Bool {
        guard let last = all.last, last.kind == .comment else { return false }
        return text(of: last).hasPrefix("--")
    }

    // MARK: Literals and names

    /// The value of a `'…'` literal as Redshift reads it (`''` and `\'` are a quote, `\\` a backslash, and a backslash
    /// before any other character stands for that character), when `literal` is one whole literal; nil for one left
    /// open, for text after its closing quote, and for other forms of strings.
    static func stringValue(_ literal: String) -> String? {
        let scalars = Array(literal.unicodeScalars)
        guard scalars.first == "'" else { return nil }
        var value = String.UnicodeScalarView()
        var index = 1
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\" {
                guard index + 1 < scalars.count else { return nil }
                value.append(scalars[index + 1])
                index += 2
            } else if scalar == "'" {
                if index + 1 < scalars.count, scalars[index + 1] == "'" {
                    value.append("'")
                    index += 2
                } else {
                    return index == scalars.count - 1 ? String(value) : nil
                }
            } else {
                value.append(scalar)
                index += 1
            }
        }
        return nil
    }

    /// The name in a `"…"` quoted name (`""` stands for a quote), when the token is one whole quoted name.
    static func quotedName(_ written: String) -> String? {
        let scalars = Array(written.unicodeScalars)
        guard scalars.count >= 2, scalars.first == "\"" else { return nil }
        var name = String.UnicodeScalarView()
        var index = 1
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\"" {
                if index + 1 < scalars.count, scalars[index + 1] == "\"" {
                    name.append("\"")
                    index += 2
                } else {
                    return index == scalars.count - 1 && !name.isEmpty ? String(name) : nil
                }
            } else {
                name.append(scalar)
                index += 1
            }
        }
        return nil
    }

    /// A word as written without quotes: a letter or underscore, then letters, digits, underscores and dollar signs.
    static func isBareWord(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, first == "_" || first.properties.isAlphabetic else { return false }
        return text.unicodeScalars.allSatisfy { $0 == "_" || $0 == "$" || $0.properties.isAlphabetic || ("0"..."9").contains($0) }
    }

    /// A name in lower case as Redshift folds it: ASCII letters only.
    static func folded(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            if ("A"..."Z").contains(scalar), let lower = Unicode.Scalar(scalar.value + 32) {
                scalars.append(lower)
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }
}

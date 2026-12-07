import Foundation

/// A statement read a token at a time, for what the DDL area reads of statements: which ones Redshift runs only on
/// their own (`RedshiftDDLTransactions`), and the parts of a CREATE TABLE (`RedshiftTableDefinition`). White space and
/// comments (`--` to the end of a line, and `/* … */`, which nest) are left out. Strings read as Redshift reads them:
/// a backslash escapes the character after it, and a doubled quote is one quote.
struct RedshiftDDLScanner {
    enum Kind: Hashable {
        /// A bare word: a keyword or a name (`#` starts a temporary table's).
        case word
        /// A name in double quotes.
        case quoted
        /// A string in single quotes, or a body between `$$` or `$tag$` marks.
        case string
        case number
        /// Any other character, one at a time.
        case symbol
    }

    struct Token: Hashable {
        let kind: Kind
        /// The token as written.
        let text: String
        /// Where it is in the statement.
        let range: Range<String.Index>

        /// A bare word in upper case, for comparing with keywords; empty for anything else.
        var keyword: String { kind == .word ? text.uppercased() : "" }

        /// A name's text: a quoted one without its quotes, a bare one as written.
        var name: String { kind == .quoted ? RedshiftDDLText.unquoted(text) : text }

        /// Whether it's the symbol `character`.
        func isSymbol(_ character: Character) -> Bool { kind == .symbol && text == String(character) }
    }

    /// The statement's tokens.
    static func tokens(_ sql: String) -> [Token] {
        var tokens: [Token] = []
        var index = sql.startIndex
        func next(_ from: String.Index) -> String.Index { sql.index(after: from) }
        func peek(_ from: String.Index) -> Character? { from < sql.endIndex ? sql[from] : nil }
        while index < sql.endIndex {
            let character = sql[index]
            let start = index
            if character.isWhitespace {
                index = next(index)
                continue
            }
            if character == "-", peek(next(index)) == "-" {
                while index < sql.endIndex, !sql[index].isNewline { index = next(index) }
                continue
            }
            if character == "/", peek(next(index)) == "*" {
                var depth = 0
                while index < sql.endIndex {
                    if sql[index] == "/", peek(next(index)) == "*" {
                        depth += 1
                        index = next(next(index))
                    } else if sql[index] == "*", peek(next(index)) == "/" {
                        depth -= 1
                        index = next(next(index))
                        if depth == 0 { break }
                    } else {
                        index = next(index)
                    }
                }
                continue
            }
            let kind: Kind
            switch character {
            case "\"":
                kind = .quoted
                index = next(index)
                while index < sql.endIndex {
                    if sql[index] == "\"" {
                        if peek(next(index)) == "\"" {
                            index = next(next(index))
                            continue
                        }
                        index = next(index)
                        break
                    }
                    index = next(index)
                }
            case "'":
                kind = .string
                index = next(index)
                while index < sql.endIndex {
                    if sql[index] == "\\" {
                        index = next(index)
                        if index < sql.endIndex { index = next(index) }
                        continue
                    }
                    if sql[index] == "'" {
                        if peek(next(index)) == "'" {
                            index = next(next(index))
                            continue
                        }
                        index = next(index)
                        break
                    }
                    index = next(index)
                }
            case "$" where dollarTag(in: sql, at: index) != nil:
                kind = .string
                let tag = dollarTag(in: sql, at: index) ?? "$$"
                index = sql.index(index, offsetBy: tag.count)
                if let close = sql.range(of: tag, range: index..<sql.endIndex) {
                    index = close.upperBound
                } else {
                    index = sql.endIndex
                }
            case _ where character.isNumber && character.isASCII:
                kind = .number
                index = next(index)
                while index < sql.endIndex {
                    let digit = sql[index]
                    if digit.isASCII, digit.isNumber || digit == "." {
                        index = next(index)
                    } else if digit == "e" || digit == "E", let after = peek(next(index)), after.isASCII, after.isNumber || after == "-" || after == "+" {
                        index = next(next(index))
                    } else {
                        break
                    }
                }
            case _ where isWordStart(character):
                kind = .word
                index = next(index)
                while index < sql.endIndex, isWordPart(sql[index]) { index = next(index) }
            default:
                kind = .symbol
                index = next(index)
            }
            tokens.append(Token(kind: kind, text: String(sql[start..<index]), range: start..<index))
        }
        return tokens
    }

    /// The `$tag$` that starts a dollar-quoted body at `index` (`$$`, `$body$`); nil when there's none there.
    private static func dollarTag(in sql: String, at index: String.Index) -> String? {
        var end = sql.index(after: index)
        while end < sql.endIndex, sql[end] != "$" {
            guard isWordPart(sql[end]), sql[end] != "$" else { return nil }
            end = sql.index(after: end)
        }
        guard end < sql.endIndex else { return nil }
        let tag = String(sql[index...end])
        if tag.count > 2, let first = tag.dropFirst().first, first.isNumber { return nil }
        return tag
    }

    private static func isWordStart(_ character: Character) -> Bool {
        character == "_" || character == "#" || character.isLetter
    }

    private static func isWordPart(_ character: Character) -> Bool {
        character == "_" || character == "$" || character.isLetter || character.isNumber
    }
}

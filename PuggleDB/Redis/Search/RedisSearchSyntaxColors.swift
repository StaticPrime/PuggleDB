import AppKit
import PuggleDBKit
import SwiftUI

/// Colors for search commands to read (the builder's command, saved searches, an index's FT.CREATE), without the
/// server's catalog the editor colors with: the command's name, its option words, strings, `@fields` and
/// `$parameters` inside queries, numbers, and `//` comments.
enum RedisSearchSyntaxColors {
    /// The option words search commands take.
    static let keywords: Set<String> = [
        "ON", "HASH", "JSON", "PREFIX", "FILTER", "LANGUAGE", "LANGUAGE_FIELD", "SCORE", "SCORE_FIELD", "SCHEMA", "AS", "TEXT", "TAG", "NUMERIC",
        "GEO", "GEOSHAPE", "VECTOR", "SORTABLE", "UNF", "NOINDEX", "NOSTEM", "PHONETIC", "WEIGHT", "SEPARATOR", "CASESENSITIVE", "WITHSUFFIXTRIE",
        "INDEXEMPTY", "INDEXMISSING", "FLAT", "HNSW", "SVS-VAMANA", "TYPE", "DIM", "DISTANCE_METRIC", "NOCONTENT", "VERBATIM", "NOSTOPWORDS",
        "WITHSCORES", "WITHPAYLOADS", "WITHSORTKEYS", "GEOFILTER", "INKEYS", "INFIELDS", "RETURN", "SUMMARIZE", "FIELDS", "FRAGS", "LEN",
        "HIGHLIGHT", "TAGS", "SLOP", "TIMEOUT", "INORDER", "EXPANDER", "SCORER", "EXPLAINSCORE", "PAYLOAD", "SORTBY", "ASC", "DESC", "LIMIT",
        "PARAMS", "DIALECT", "LOAD", "GROUPBY", "REDUCE", "APPLY", "WITHCURSOR", "COUNT", "MAXIDLE", "MAX", "ADDSCORES", "SEARCH", "AGGREGATE",
        "QUERY", "LIMITED", "SKIPINITIALSCAN", "ADD", "DD", "READ", "DEL", "KNN", "EF_RUNTIME", "STOPWORDS", "TEMPORARY", "NOOFFSETS", "NOHL",
        "NOFIELDS", "NOFREQS", "MAXTEXTFIELDS", "INDEXALL", "ENABLE", "DISABLE", "SPHERICAL", "WITHIN", "CONTAINS", "INTERSECTS", "DISJOINT",
    ]

    /// Colors text in a text storage.
    static func color(_ storage: NSTextStorage, font: NSFont) {
        let text = storage.string as NSString
        let all = NSRange(location: 0, length: text.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: Theme.textPrimaryNS], range: all)
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        for token in tokens(in: storage.string) where NSMaxRange(token.range) <= text.length {
            switch token.kind {
            case .command:
                storage.addAttributes([.foregroundColor: Theme.keyNS, .font: bold], range: token.range)
            case .keyword:
                storage.addAttribute(.foregroundColor, value: Theme.keyNS, range: token.range)
            case .string:
                storage.addAttribute(.foregroundColor, value: Theme.stringNS, range: token.range)
            case .number:
                storage.addAttribute(.foregroundColor, value: Theme.numberNS, range: token.range)
            case .field:
                storage.addAttribute(.foregroundColor, value: Theme.accentTextNS, range: token.range)
            case .parameter:
                storage.addAttribute(.foregroundColor, value: Theme.boolNS, range: token.range)
            case .punctuation:
                storage.addAttribute(.foregroundColor, value: Theme.punctuationNS, range: token.range)
            case .comment:
                storage.addAttribute(.foregroundColor, value: Theme.nullNS, range: token.range)
            }
        }
        storage.endEditing()
    }

    /// An attributed string of colored text, for previews.
    static func attributed(_ text: String, font: NSFont) -> NSAttributedString {
        let storage = NSTextStorage(string: text)
        color(storage, font: font)
        return storage
    }

    enum Kind {
        case command, keyword, string, number, field, parameter, punctuation, comment
    }

    struct Token {
        var kind: Kind
        var range: NSRange
    }

    /// The colored pieces of search commands, as UTF-16 ranges.
    static func tokens(in text: String) -> [Token] {
        var tokens: [Token] = []
        let characters = Array(text.utf16)
        var index = 0
        var atLineStart = true
        var lineIsCommand = false
        var tokenOnLine = 0
        func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 }
        while index < characters.count {
            let unit = characters[index]
            if unit == 0x0A || unit == 0x0D {
                index += 1
                atLineStart = true
                tokenOnLine = 0
                continue
            }
            if atLineStart {
                lineIsCommand = !isSpace(unit)
                atLineStart = false
            }
            if isSpace(unit) {
                index += 1
                continue
            }
            // `//` at a token's start is a comment to the end of the line.
            if unit == 0x2F, index + 1 < characters.count, characters[index + 1] == 0x2F {
                var end = index
                while end < characters.count, characters[end] != 0x0A, characters[end] != 0x0D { end += 1 }
                tokens.append(Token(kind: .comment, range: NSRange(location: index, length: end - index)))
                index = end
                continue
            }
            let start = index
            if unit == 0x22 || unit == 0x27 {
                // A quoted argument: the string, with the query language's fields, parameters and brackets inside.
                let quote = unit
                index += 1
                while index < characters.count, characters[index] != quote, characters[index] != 0x0A {
                    if characters[index] == 0x5C { index += 1 }
                    index += 1
                }
                if index < characters.count, characters[index] == quote { index += 1 }
                let range = NSRange(location: start, length: min(index, characters.count) - start)
                tokens.append(Token(kind: .string, range: range))
                tokens += queryTokens(characters, in: range)
                tokenOnLine += 1
                continue
            }
            while index < characters.count, !isSpace(characters[index]), characters[index] != 0x0A, characters[index] != 0x0D { index += 1 }
            let range = NSRange(location: start, length: index - start)
            let word = String(utf16CodeUnits: Array(characters[start..<index]), count: index - start)
            if tokenOnLine == 0 && lineIsCommand {
                tokens.append(Token(kind: .command, range: range))
            } else if keywords.contains(word.uppercased()) {
                tokens.append(Token(kind: .keyword, range: range))
            } else if Double(word) != nil || ["inf", "-inf", "+inf"].contains(word.lowercased()) {
                tokens.append(Token(kind: .number, range: range))
            } else if word.hasPrefix("@") {
                tokens.append(Token(kind: .field, range: range))
            } else if word.hasPrefix("$") {
                tokens.append(Token(kind: .parameter, range: range))
            }
            tokenOnLine += 1
        }
        return tokens
    }

    /// `@fields`, `$parameters` and the brackets of a query inside a quoted argument.
    private static func queryTokens(_ characters: [UInt16], in range: NSRange) -> [Token] {
        var tokens: [Token] = []
        var index = range.location + 1
        let end = NSMaxRange(range) - 1
        func isName(_ unit: UInt16) -> Bool {
            (unit >= 0x30 && unit <= 0x39) || (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A) || unit == 0x5F || unit > 0x7F
        }
        while index < end {
            let unit = characters[index]
            if unit == 0x5C {
                index += 2
                continue
            }
            if unit == 0x40 || unit == 0x24 {
                var stop = index + 1
                while stop < end, isName(characters[stop]) || characters[stop] == 0x5C {
                    stop += characters[stop] == 0x5C ? 2 : 1
                }
                if stop > index + 1 {
                    tokens.append(Token(kind: unit == 0x40 ? .field : .parameter, range: NSRange(location: index, length: min(stop, end) - index)))
                }
                index = stop
                continue
            }
            if "{}[]()|=>:~-".utf16.contains(unit) {
                tokens.append(Token(kind: .punctuation, range: NSRange(location: index, length: 1)))
            }
            index += 1
        }
        return tokens
    }
}

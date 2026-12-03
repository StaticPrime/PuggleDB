import Foundation

/// Where a module’s header sits in its stored text (`sys.sql_modules.definition`): the `CREATE` that starts it (with
/// `OR ALTER` when it has one), the object’s name and, for a trigger, what it’s on. The server keeps the text exactly as
/// it was written, comments before `CREATE` included, and never updates it when the module or its table is renamed, so
/// scripts rewrite these spans rather than trust them.
struct SQLServerScriptModuleHeader: Sendable {
    /// The span of `CREATE`, `CREATE OR ALTER` or `ALTER`.
    var verbRange: Range<String.Index>
    /// PROCEDURE (or PROC), FUNCTION, VIEW, TRIGGER, RULE or DEFAULT, in capitals.
    var keyword: String
    /// The span of the object’s name, all its parts.
    var nameRange: Range<String.Index>
    /// The name’s parts, unquoted (`db..name` has an empty part).
    var nameParts: [String]
    /// A trigger’s `ON` target: its span and parts; nil for other modules.
    var targetRange: Range<String.Index>?
    var targetParts: [String]?

    /// How a script writes the header.
    enum Verb: Sendable {
        case create, alter, createOrAlter

        var text: String {
            switch self {
            case .create: "CREATE"
            case .alter: "ALTER"
            case .createOrAlter: "CREATE OR ALTER"
            }
        }
    }

    // MARK: Reading

    /// The header of a module’s text, or nil when the text doesn’t start (after comments) with a CREATE or ALTER of a
    /// module.
    static func parse(_ text: String) -> SQLServerScriptModuleHeader? {
        var reader = Reader(text: text)
        guard let first = reader.next(), case .word(let verb) = first.kind, ["CREATE", "ALTER"].contains(verb.uppercased()) else { return nil }
        var verbRange = first.range
        var token = reader.next()
        if verb.uppercased() == "CREATE", case .word(let word)? = token?.kind, word.uppercased() == "OR" {
            guard let alter = reader.next(), case .word(let alterWord) = alter.kind, alterWord.uppercased() == "ALTER" else { return nil }
            verbRange = first.range.lowerBound..<alter.range.upperBound
            token = reader.next()
        }
        guard let keywordToken = token, case .word(let keywordWord) = keywordToken.kind else { return nil }
        let keyword = keywordWord.uppercased() == "PROC" ? "PROCEDURE" : keywordWord.uppercased()
        guard ["PROCEDURE", "FUNCTION", "VIEW", "TRIGGER", "RULE", "DEFAULT"].contains(keyword) else { return nil }
        guard let (nameRange, nameParts) = reader.name() else { return nil }
        var header = SQLServerScriptModuleHeader(verbRange: verbRange, keyword: keyword, nameRange: nameRange, nameParts: nameParts)
        if keyword == "TRIGGER", let on = reader.next(), case .word(let onWord) = on.kind, onWord.uppercased() == "ON" {
            let save = reader
            if let next = reader.next(), case .word(let word) = next.kind, ["DATABASE", "ALL"].contains(word.uppercased()) {
                header.targetRange = next.range
                header.targetParts = [word.uppercased() == "DATABASE" ? "DATABASE" : "ALL SERVER"]
            } else {
                reader = save
                if let (range, parts) = reader.name() {
                    header.targetRange = range
                    header.targetParts = parts
                }
            }
        }
        return header
    }

    // MARK: Writing

    /// The text with its header written for `verb`, its name made `name` when the text says something else (renamed
    /// since, or written without a schema), and a trigger’s target made `target` likewise. Nil when the text has no
    /// header to rewrite.
    static func rewrite(_ text: String, verb: Verb, name: SQLServerQualifiedName?, target: SQLServerQualifiedName? = nil) -> String? {
        guard let header = parse(text) else { return nil }
        var replacements: [(Range<String.Index>, String)] = [(header.verbRange, verb.text)]
        if let name, !matches(header.nameParts, name) {
            replacements.append((header.nameRange, name.sql))
        }
        if let target, let range = header.targetRange, let parts = header.targetParts, parts != ["DATABASE"], parts != ["ALL SERVER"],
           !matches(parts, target) {
            replacements.append((range, target.sql))
        }
        var result = text
        for (range, replacement) in replacements.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            result.replaceSubrange(range, with: replacement)
        }
        return result
    }

    /// Whether written parts name exactly `[schema].[name]`: two parts, the same text.
    private static func matches(_ parts: [String], _ name: SQLServerQualifiedName) -> Bool {
        parts.count == 2 && parts[0] == name.schema && parts[1] == name.name
    }

    // MARK: Tokens

    /// A token of the header: a word, a quoted name, or punctuation.
    private struct Token {
        enum Kind: Equatable {
            case word(String)
            case quoted(String)
            case punctuation(Unicode.Scalar)
        }

        var kind: Kind
        var range: Range<String.Index>
    }

    /// Reads the header’s tokens, skipping white space and comments (`--` to the line’s end, and `/* */`, which nest in
    /// T-SQL). It reads scalar by scalar, as the server does: a mark joined to a bracket, a quote or a comment’s end is a
    /// character of its own.
    private struct Reader {
        let text: String.UnicodeScalarView
        var index: String.Index

        init(text: String) {
            self.text = text.unicodeScalars
            index = text.startIndex
        }

        mutating func next() -> Token? {
            skipTrivia()
            guard index < text.endIndex else { return nil }
            let start = index
            let scalar = text[index]
            if scalar == "[" || scalar == "\"" {
                let closing: Unicode.Scalar = scalar == "[" ? "]" : "\""
                var value = String.UnicodeScalarView()
                index = text.index(after: index)
                while index < text.endIndex {
                    let current = text[index]
                    if current == closing {
                        let after = text.index(after: index)
                        if after < text.endIndex, text[after] == closing {
                            value.append(closing)
                            index = text.index(after: after)
                            continue
                        }
                        index = after
                        return Token(kind: .quoted(String(value)), range: start..<index)
                    }
                    value.append(current)
                    index = text.index(after: index)
                }
                return Token(kind: .quoted(String(value)), range: start..<index)
            }
            if SQLServerModuleHeader.Scanner.isWordPart(scalar), scalar != "$", !("0"..."9").contains(scalar) {
                while index < text.endIndex, SQLServerModuleHeader.Scanner.isWordPart(text[index]) { index = text.index(after: index) }
                return Token(kind: .word(String(text[start..<index])), range: start..<index)
            }
            index = text.index(after: index)
            return Token(kind: .punctuation(scalar), range: start..<index)
        }

        /// A name of one to four parts separated by dots, any part possibly empty (`db..name`), and its span.
        mutating func name() -> (Range<String.Index>, [String])? {
            var parts: [String] = []
            var start: String.Index?
            var end: String.Index?
            var expectingPart = true
            while true {
                let save = self
                guard let token = next() else { break }
                switch token.kind {
                case .word(let word) where expectingPart:
                    parts.append(word)
                    start = start ?? token.range.lowerBound
                    end = token.range.upperBound
                    expectingPart = false
                case .quoted(let value) where expectingPart:
                    parts.append(value)
                    start = start ?? token.range.lowerBound
                    end = token.range.upperBound
                    expectingPart = false
                case .punctuation("."):
                    if expectingPart {
                        parts.append("")
                        start = start ?? token.range.lowerBound
                    }
                    end = token.range.upperBound
                    expectingPart = true
                default:
                    self = save
                    guard let start, let end, !parts.isEmpty else { return nil }
                    return (start..<end, parts)
                }
            }
            guard let start, let end, !parts.isEmpty else { return nil }
            return (start..<end, parts)
        }

        private mutating func skipTrivia() {
            while index < text.endIndex {
                if text[index].properties.isWhitespace {
                    index = text.index(after: index)
                } else if isAt("--") {
                    while index < text.endIndex, text[index] != "\n", text[index] != "\r" {
                        index = text.index(after: index)
                    }
                } else if isAt("/*") {
                    var depth = 0
                    while index < text.endIndex {
                        if isAt("/*") {
                            depth += 1
                            index = text.index(index, offsetBy: 2)
                        } else if isAt("*/") {
                            depth -= 1
                            index = text.index(index, offsetBy: 2)
                            if depth == 0 { break }
                        } else {
                            index = text.index(after: index)
                        }
                    }
                } else {
                    return
                }
            }
        }

        /// Whether the text goes on with `mark`.
        private func isAt(_ mark: String) -> Bool {
            text[index...].starts(with: mark.unicodeScalars)
        }
    }
}

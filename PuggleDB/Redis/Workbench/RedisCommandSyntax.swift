import AppKit
import PuggleDBKit

/// What each part of a script is, for coloring the Workbench editor and tutorials' code: command names (and a
/// container's subcommand, `CLIENT LIST`), the keywords the command's arguments take (`EX`, `NX`, `WITHSCORES`, from the
/// server's catalog), quoted strings, numbers, `//` comments, a repeat count (`5 INCR counter`) and the first line's
/// parameters (`[results=group]`). Lines follow the Workbench's rules: an indented line continues the command above it.
nonisolated enum RedisCommandSyntax {
    enum Kind: Hashable, Sendable {
        case command, keyword, string, number, comment, parameters, repeatCount
    }

    struct Token: Hashable, Sendable {
        var range: NSRange
        var kind: Kind
    }

    /// The tokens of a script, by UTF-16 range, in order. Without a catalog every command's first word counts as its name.
    static func tokens(in text: String, catalog: RedisCommandCatalog?) -> [Token] {
        var scanner = Scanner(units: Array(text.utf16), catalog: catalog)
        scanner.scan()
        return scanner.tokens
    }

    /// The color a kind of token is drawn in.
    @MainActor static func color(_ kind: Kind) -> NSColor {
        switch kind {
        case .command: Theme.accentTextNS
        case .keyword: Theme.keyNS
        case .string: Theme.stringNS
        case .number: Theme.numberNS
        case .comment: Theme.nullNS
        case .parameters: Theme.objectIdNS
        case .repeatCount: Theme.boolNS
        }
    }

    /// Code colored by its tokens, in the code font: for read-only code (tutorials, the Command Helper).
    @MainActor static func attributed(_ text: String, catalog: RedisCommandCatalog?, size: CGFloat = 12) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [.font: Theme.codeFont(size), .foregroundColor: Theme.textPrimaryNS])
        for token in tokens(in: text, catalog: catalog) where NSMaxRange(token.range) <= result.length {
            result.addAttribute(.foregroundColor, value: color(token.kind), range: token.range)
            if token.kind == .command { result.addAttribute(.font, value: Theme.codeFont(size, .semibold), range: token.range) }
        }
        return result
    }

    /// Every keyword a command's arguments take, in capitals, searched through choices and blocks.
    static func keywords(of doc: RedisCommandDoc) -> Set<String> {
        var words: Set<String> = []
        func collect(_ arguments: [RedisCommandArgument]) {
            for argument in arguments {
                if let token = argument.token { words.insert(token.uppercased()) }
                collect(argument.arguments)
            }
        }
        collect(doc.arguments)
        return words
    }

    /// Whether a word reads as a number: `12`, `-3.5`, `1e9`, `+inf`.
    static func looksNumeric(_ word: Substring) -> Bool {
        var rest = word
        if rest.first == "-" || rest.first == "+" { rest = rest.dropFirst() }
        if rest.lowercased() == "inf" { return true }
        guard let first = rest.first, first.isASCII, first.isNumber || first == "." else { return false }
        return Double(word) != nil
    }

    // MARK: Scanning

    private struct Scanner {
        let units: [UInt16]
        let catalog: RedisCommandCatalog?
        var tokens: [Token] = []
        /// The command the current line belongs to, and the keywords its arguments take.
        var commandName: String?
        var keywords: Set<String> = []
        var hasCommand = false
        var keywordCache: [String: Set<String>] = [:]

        init(units: [UInt16], catalog: RedisCommandCatalog?) {
            self.units = units
            self.catalog = catalog
        }

        static let space: UInt16 = 32, tab: UInt16 = 9, newline: UInt16 = 10, carriageReturn: UInt16 = 13
        static let slash: UInt16 = 47, doubleQuote: UInt16 = 34, singleQuote: UInt16 = 39, backslash: UInt16 = 92
        static let openBracket: UInt16 = 91, closeBracket: UInt16 = 93

        func isSpace(_ unit: UInt16) -> Bool { unit == Self.space || unit == Self.tab }

        mutating func scan() {
            var lineStart = 0
            var lineNumber = 1
            while lineStart <= units.count {
                var lineEnd = lineStart
                while lineEnd < units.count, units[lineEnd] != Self.newline { lineEnd += 1 }
                var end = lineEnd
                if end > lineStart, units[end - 1] == Self.carriageReturn { end -= 1 }
                scanLine(lineStart, end, isFirst: lineNumber == 1)
                guard lineEnd < units.count else { break }
                lineStart = lineEnd + 1
                lineNumber += 1
            }
        }

        mutating func add(_ start: Int, _ end: Int, _ kind: Kind) {
            guard end > start else { return }
            tokens.append(Token(range: NSRange(location: start, length: end - start), kind: kind))
        }

        func isComment(at index: Int, end: Int, lineStart: Int) -> Bool {
            guard index + 1 < end, units[index] == Self.slash, units[index + 1] == Self.slash else { return false }
            return index == lineStart || isSpace(units[index - 1])
        }

        mutating func scanLine(_ start: Int, _ end: Int, isFirst: Bool) {
            var index = start
            let indented = index < end && isSpace(units[index])
            while index < end, isSpace(units[index]) { index += 1 }
            guard index < end else { return }
            var startsCommand = !indented || !hasCommand
            if isFirst, units[index] == Self.openBracket, let close = (index..<end).first(where: { units[$0] == Self.closeBracket }) {
                add(index, close + 1, .parameters)
                index = close + 1
                while index < end, isSpace(units[index]) { index += 1 }
                guard index < end else { return }
                startsCommand = true
            }
            if isComment(at: index, end: end, lineStart: start) || (index + 1 < end && units[index] == Self.slash && units[index + 1] == Self.slash) {
                add(index, end, .comment)
                return
            }
            var position = startsCommand ? 0 : 1
            var sawRepeat = false
            if startsCommand {
                commandName = nil
                keywords = []
                hasCommand = true
            }
            while index < end {
                while index < end, isSpace(units[index]) { index += 1 }
                guard index < end else { break }
                if isComment(at: index, end: end, lineStart: start) {
                    add(index, end, .comment)
                    return
                }
                let wordStart = index
                let first = units[index]
                if first == Self.doubleQuote || first == Self.singleQuote {
                    index += 1
                    while index < end {
                        let unit = units[index]
                        if unit == Self.backslash, first == Self.doubleQuote || (index + 1 < end && units[index + 1] == Self.singleQuote) {
                            index += 2
                            continue
                        }
                        index += 1
                        if unit == first { break }
                    }
                    index = min(index, end)
                    add(wordStart, index, .string)
                    position += 1
                    continue
                }
                while index < end, !isSpace(units[index]) { index += 1 }
                let word = String(decoding: units[wordStart..<index], as: UTF16.self)
                if position == 0, startsCommand, !sawRepeat, RedisCommandSyntax.looksNumeric(Substring(word)) {
                    add(wordStart, index, .repeatCount)
                    sawRepeat = true
                    continue
                }
                classify(word, wordStart, index, position: position)
                position += 1
            }
        }

        mutating func classify(_ word: String, _ start: Int, _ end: Int, position: Int) {
            let upper = word.uppercased()
            if position == 0 {
                if catalog == nil || catalog?.contains(upper) == true {
                    add(start, end, .command)
                    commandName = upper
                    keywords = keywords(for: upper)
                }
                return
            }
            if position == 1, let name = commandName {
                let isContainer = catalog.map { $0.doc(named: name).map { !$0.subcommands.isEmpty } ?? false }
                    ?? RedisCommandTraits.containerCommands.contains(name)
                if isContainer, catalog == nil || catalog?.contains(name + " " + upper) == true {
                    add(start, end, .command)
                    commandName = name + " " + upper
                    keywords = keywords(for: name + " " + upper)
                    return
                }
            }
            if RedisCommandSyntax.looksNumeric(Substring(word)) {
                add(start, end, .number)
            } else if keywords.contains(upper) {
                add(start, end, .keyword)
            }
        }

        mutating func keywords(for name: String) -> Set<String> {
            if let cached = keywordCache[name] { return cached }
            let words = catalog?.doc(named: name).map(RedisCommandSyntax.keywords(of:)) ?? []
            keywordCache[name] = words
            return words
        }
    }
}

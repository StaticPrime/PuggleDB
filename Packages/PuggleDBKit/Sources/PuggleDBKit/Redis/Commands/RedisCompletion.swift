import Foundation

// MARK: Completions

/// What completions know besides the catalog: names the app has listed, answered at once from its caches.
public struct RedisCompletionContext: Sendable {
    public var catalog: RedisCommandCatalog
    /// Key names that start with some text (the app answers from the keys it has loaded).
    public var keyNames: @Sendable (_ prefix: String) -> [RedisKey]
    /// Search indexes (`FT._LIST`).
    public var indexNames: @Sendable () -> [String]
    /// An index’s fields (`FT.INFO`).
    public var indexFields: @Sendable (_ index: String) -> [RedisCompletionField]

    public init(catalog: RedisCommandCatalog, keyNames: @escaping @Sendable (String) -> [RedisKey] = { _ in [] },
                indexNames: @escaping @Sendable () -> [String] = { [] },
                indexFields: @escaping @Sendable (String) -> [RedisCompletionField] = { _ in [] }) {
        self.catalog = catalog
        self.keyNames = keyNames
        self.indexNames = indexNames
        self.indexFields = indexFields
    }
}

/// A search index’s field, for completing `@field`.
public struct RedisCompletionField: Hashable, Sendable {
    /// The field’s name in queries (its alias, when it has one).
    public var name: String
    /// `TEXT`, `TAG`, `NUMERIC`, `GEO`, `GEOSHAPE` or `VECTOR`.
    public var type: String

    public init(name: String, type: String) {
        self.name = name
        self.type = type
    }

    /// The query syntax for this field’s type, with what to fill in: `@city:{tag}`, `@title:(term)`,
    /// `@price:[range]`, `@place:[lon lat radius unit]`, `@shape:[WITHIN $shape]`, `@embedding $vector`.
    var querySkeleton: (text: String, placeholder: String) {
        switch type.uppercased() {
        case "TAG": ("@\(name):{tag}", "tag")
        case "NUMERIC": ("@\(name):[range]", "range")
        case "GEO": ("@\(name):[lon lat radius unit]", "lon lat radius unit")
        case "GEOSHAPE": ("@\(name):[WITHIN $shape]", "WITHIN $shape")
        case "VECTOR": ("@\(name) $vector", "$vector")
        default: ("@\(name):(term)", "term")
        }
    }
}

/// One completion.
public struct RedisCompletionItem: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case command
        /// A container command’s subcommand (`LIST` after `CLIENT`).
        case subcommand
        /// An argument’s keyword (`NX`, `WITHSCORES`, `LIMIT`).
        case keyword
        case key
        /// A search index.
        case index
        /// A search index’s field.
        case field
    }

    /// What replaces the partial word.
    public var text: String
    /// What the list shows.
    public var label: String
    public var kind: Kind
    /// A short description: a command’s syntax, a keyword’s argument (`EX seconds`), a field’s type.
    public var detail: String?
    /// A sentence about it, for the documentation pane.
    public var summary: String?
    public var isDeprecated: Bool
    /// Part of `text` to select after inserting it (the `tag` in `@city:{tag}`).
    public var placeholder: NSRange?

    public init(text: String, label: String? = nil, kind: Kind, detail: String? = nil, summary: String? = nil, isDeprecated: Bool = false,
                placeholder: NSRange? = nil) {
        self.text = text
        self.label = label ?? text
        self.kind = kind
        self.detail = detail
        self.summary = summary
        self.isDeprecated = isDeprecated
        self.placeholder = placeholder
    }
}

/// The completions for a position: the range of the partial word they replace, and the candidates.
public struct RedisCompletions: Hashable, Sendable {
    /// UTF-16 range of the partial word before the cursor (empty at the cursor when there’s none).
    public var range: NSRange
    public var items: [RedisCompletionItem]

    public init(range: NSRange, items: [RedisCompletionItem]) {
        self.range = range
        self.items = items
    }

    /// The same completions in the Kit’s shared completion type, for the editors that already show it.
    public var shellCompletions: ShellCompletions {
        ShellCompletions(range: range, items: items.map { item in
            let kind: ShellCompletion.Kind = switch item.kind {
            case .command, .subcommand: .method
            case .keyword: .keyword
            case .key, .index: .collection
            case .field: .field
            }
            return ShellCompletion(text: item.text, kind: kind, detail: item.detail)
        })
    }
}

/// The syntax of the command being typed, with the argument the cursor is at, for an argument-hint popover (and
/// the CLI’s gray hint after the cursor).
public struct RedisSignatureHelp: Hashable, Sendable {
    /// The command’s full name.
    public var command: String
    /// `SET key value [NX | XX] [GET] [EX seconds | PX milliseconds | …]`.
    public var syntax: String
    /// The UTF-16 range of each top-level argument in `syntax`.
    public var parameters: [NSRange]
    /// The argument the cursor is at, as an index into `parameters`; nil past the last one.
    public var activeParameter: Int?
    public var summary: String
    /// The syntax still to type: the arguments from the one the cursor is at (after the word being typed) to the end.
    public var remainingSyntax: String

    /// The active argument’s range in `syntax`.
    public var activeRange: NSRange? { activeParameter.map { parameters[$0] } }
}

/// Completions and argument hints for Redis commands as they’re typed, in the Workbench editor or the CLI.
///
/// Command names come first (two-word commands such as `CLIENT LIST` too), then a container’s subcommands, then the
/// keywords that can come next, found by walking the command’s argument tree (runs of optional arguments may come in
/// any order, as Redis reads them). Key names come from the app wherever an argument is a key; for Search commands,
/// index names where an index goes and field names after `@`.
public enum RedisCompletion {
    /// The completions at a cursor (a UTF-16 offset).
    public static func completions(in text: String, cursor: Int, context: RedisCompletionContext) -> RedisCompletions {
        let position = RedisCompletionPosition(text: text, cursor: cursor)
        guard !position.isInComment, !position.isInParameters else { return RedisCompletions(range: position.range, items: []) }
        return RedisCompletions(range: position.range, items: RedisCompletionWalker(position: position, context: context).items())
    }

    /// The argument hint at a cursor (a UTF-16 offset), or nil when no known command is being typed.
    public static func signatureHelp(in text: String, cursor: Int, catalog: RedisCommandCatalog) -> RedisSignatureHelp? {
        let position = RedisCompletionPosition(text: text, cursor: cursor)
        guard !position.isInComment, !position.isInParameters else { return nil }
        return RedisCompletionWalker(position: position, context: RedisCompletionContext(catalog: catalog)).signatureHelp()
    }

    /// Command names (two-word ones included) that start with some text, in any case: what Tab cycles through in the
    /// CLI. Internal commands are left out.
    public static func commandNames(startingWith prefix: String, catalog: RedisCommandCatalog) -> [String] {
        let wanted = RedisCommandCatalog.normalizedName(prefix)
        let names = catalog.commands.filter { !$0.isInternal && $0.name.hasPrefix(wanted) }.map(\.name)
        return names.sorted { lhs, rhs in
            let lhsWords = lhs.split(separator: " ").count, rhsWords = rhs.split(separator: " ").count
            return lhsWords != rhsWords ? lhsWords < rhsWords : lhs < rhs
        }
    }
}

// MARK: Where the cursor is

/// The command being typed at the cursor: its words before the cursor, the partial word, and where that word is.
struct RedisCompletionPosition {
    /// One word, as typed.
    struct Word {
        /// The text, without its quotes.
        var text: String
        /// Its UTF-16 range in the editor, quotes included.
        var range: NSRange
        var isQuoted: Bool
    }

    /// The words before the partial one (a leading repeat count dropped).
    var words: [Word] = []
    /// The word being typed, without an opening quote; empty right after a space.
    var partial = ""
    /// The range the completions replace.
    var range: NSRange
    /// Whether the partial word is inside quotes.
    var isQuoted = false
    var isInComment = false
    /// Whether the cursor is inside the first line’s parameters.
    var isInParameters = false

    init(text: String, cursor rawCursor: Int) {
        let units = Array(text.utf16)
        let cursor = min(max(rawCursor, 0), units.count)
        range = NSRange(location: cursor, length: 0)

        // The lines before the cursor, with where each starts.
        var lineStarts = [0]
        for index in 0..<cursor where units[index] == 0x0A { lineStarts.append(index + 1) }
        func lineRange(_ number: Int) -> Range<Int> {
            let start = lineStarts[number]
            var end = number + 1 < lineStarts.count ? lineStarts[number + 1] - 1 : cursor
            if end > start, units[end - 1] == 0x0D { end -= 1 }
            return start..<max(start, end)
        }
        func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 }
        func isBlankOrComment(_ number: Int) -> Bool {
            let line = lineRange(number)
            guard let first = line.first(where: { !isSpace(units[$0]) }) else { return true }
            return units[first] == 0x2F && first + 1 < line.upperBound && units[first + 1] == 0x2F
        }
        func isIndented(_ number: Int) -> Bool {
            let line = lineRange(number)
            return !line.isEmpty && isSpace(units[line.lowerBound])
        }

        // The command starts on the nearest line at or above the cursor’s that isn’t indented, blank or a comment.
        let cursorLine = lineStarts.count - 1
        var startLine = cursorLine
        if isIndented(cursorLine) {
            var line = cursorLine - 1
            while line >= 0 {
                if isBlankOrComment(line) || isIndented(line) {
                    line -= 1
                    continue
                }
                startLine = line
                break
            }
        }
        var start = lineStarts[startLine]
        // The first line’s parameters aren’t a command.
        if startLine == 0 {
            let line = lineRange(0)
            if let first = line.first(where: { !isSpace(units[$0]) }), units[first] == 0x5B {
                guard let close = line.first(where: { units[$0] == 0x5D }) else {
                    isInParameters = true
                    return
                }
                start = close + 1
            }
        }

        // Splits the command’s text before the cursor into words, as the command line would.
        var current: [UInt16] = []
        var currentStart: Int?
        var quote: UInt16?
        var wordIsQuoted = false
        var index = start
        func finishWord() {
            if let currentStart {
                words.append(Word(text: String(decoding: current, as: UTF16.self), range: NSRange(location: currentStart, length: index - currentStart),
                                  isQuoted: wordIsQuoted))
            }
            current = []
            currentStart = nil
            wordIsQuoted = false
        }
        while index < cursor {
            let unit = units[index]
            if let open = quote {
                if unit == 0x5C, index + 1 < cursor {
                    current.append(unit)
                    current.append(units[index + 1])
                    index += 2
                    continue
                }
                if unit == open {
                    quote = nil
                    index += 1
                    continue
                }
                current.append(unit)
                index += 1
                continue
            }
            if unit == 0x0A || unit == 0x0D || isSpace(unit) {
                finishWord()
                index += 1
                continue
            }
            if unit == 0x2F, index + 1 < units.count, units[index + 1] == 0x2F,
               index == start || isSpace(units[index - 1]) || units[index - 1] == 0x0A {
                finishWord()
                // A comment runs to the end of its line.
                var end = index
                while end < units.count, units[end] != 0x0A { end += 1 }
                if end >= cursor {
                    isInComment = true
                    return
                }
                index = end
                continue
            }
            if currentStart == nil { currentStart = index }
            if unit == 0x22 || unit == 0x27 {
                quote = unit
                wordIsQuoted = true
            } else {
                current.append(unit)
            }
            index += 1
        }
        if let currentStart {
            partial = String(decoding: current, as: UTF16.self)
            isQuoted = wordIsQuoted
            // Inside quotes the opening quote stays; the completion replaces what follows it.
            let replaceFrom = quote != nil ? currentStart + 1 : currentStart
            range = NSRange(location: replaceFrom, length: cursor - replaceFrom)
        }
        if let first = words.first, !first.isQuoted, RedisScriptParser.looksNumeric(Substring(first.text)) {
            words.removeFirst()
        }
    }
}

// MARK: The argument tree as an automaton

/// A command’s arguments as an automaton that reads typed words: each edge reads a keyword or any value, and empty
/// edges make arguments optional or repeat them. A run of two or more optional arguments may come in any order.
struct RedisCompletionGrammar {
    enum Edge {
        /// A keyword, in the top-level argument `top`.
        case token(String, top: Int, argument: RedisCommandArgument, repeats: Bool)
        /// A value, in the top-level argument `top`.
        case value(RedisCommandArgument, top: Int)

        var top: Int {
            switch self {
            case .token(_, let top, _, _), .value(_, let top): top
            }
        }
    }

    private struct Fragment {
        var entry: Int
        var exit: Int
    }

    private(set) var empty: [[Int]] = []
    private(set) var edges: [[(edge: Edge, target: Int)]] = []
    private(set) var start = 0

    init(arguments: [RedisCommandArgument]) {
        start = sequence(of: arguments, top: nil, repeating: false).entry
    }

    private mutating func state() -> Int {
        empty.append([])
        edges.append([])
        return empty.count - 1
    }

    private mutating func single(_ edge: Edge) -> Fragment {
        let entry = state(), exit = state()
        edges[entry].append((edge, exit))
        return Fragment(entry: entry, exit: exit)
    }

    private mutating func chain(_ parts: [Fragment]) -> Fragment {
        guard let first = parts.first else {
            let only = state()
            return Fragment(entry: only, exit: only)
        }
        for (part, next) in zip(parts, parts.dropFirst()) { empty[part.exit].append(next.entry) }
        return Fragment(entry: first.entry, exit: parts[parts.count - 1].exit)
    }

    private mutating func choice(_ parts: [Fragment]) -> Fragment {
        let entry = state(), exit = state()
        for part in parts {
            empty[entry].append(part.entry)
            empty[part.exit].append(exit)
        }
        return Fragment(entry: entry, exit: exit)
    }

    private mutating func optional(_ part: Fragment) -> Fragment {
        let entry = state(), exit = state()
        empty[entry] += [part.entry, exit]
        empty[part.exit].append(exit)
        return Fragment(entry: entry, exit: exit)
    }

    private mutating func repeated(_ part: Fragment) -> Fragment {
        let entry = state(), exit = state()
        empty[entry].append(part.entry)
        empty[part.exit] += [part.entry, exit]
        return Fragment(entry: entry, exit: exit)
    }

    private mutating func sequence(of arguments: [RedisCommandArgument], top: Int?, repeating: Bool) -> Fragment {
        var parts: [Fragment] = []
        var index = 0
        while index < arguments.count {
            if arguments[index].isOptional {
                var end = index + 1
                while end < arguments.count, arguments[end].isOptional { end += 1 }
                if end - index >= 2 {
                    // Options in any order: any of them, again and again.
                    let alternatives = (index..<end).map { full(arguments[$0], top: top ?? $0, repeating: repeating, required: true) }
                    parts.append(optional(repeated(choice(alternatives))))
                    index = end
                    continue
                }
            }
            parts.append(full(arguments[index], top: top ?? index, repeating: repeating, required: false))
            index += 1
        }
        return chain(parts)
    }

    private mutating func full(_ argument: RedisCommandArgument, top: Int, repeating: Bool, required: Bool) -> Fragment {
        var fragment: Fragment
        if argument.isMultiple {
            if argument.repeatsToken || argument.token == nil || argument.kind == .pureToken {
                fragment = repeated(core(argument, top: top, repeating: true))
            } else {
                var body = argument
                body.token = nil
                fragment = chain([keyword(argument, top: top, repeating: repeating), repeated(core(body, top: top, repeating: true))])
            }
        } else {
            fragment = core(argument, top: top, repeating: repeating)
        }
        return argument.isOptional && !required ? optional(fragment) : fragment
    }

    private mutating func keyword(_ argument: RedisCommandArgument, top: Int, repeating: Bool) -> Fragment {
        single(.token(argument.token ?? argument.name.uppercased(), top: top, argument: argument, repeats: repeating || argument.repeatsToken))
    }

    private mutating func core(_ argument: RedisCommandArgument, top: Int, repeating: Bool) -> Fragment {
        let lead = argument.token != nil && argument.kind != .pureToken ? keyword(argument, top: top, repeating: repeating) : nil
        let body: Fragment
        switch argument.kind {
        case .pureToken:
            return keyword(argument, top: top, repeating: repeating)
        case .oneOf:
            body = choice(argument.arguments.map { full($0, top: top, repeating: repeating, required: false) })
        case .block:
            body = sequence(of: argument.arguments, top: top, repeating: repeating)
        default:
            body = single(.value(argument, top: top))
        }
        return lead.map { chain([$0, body]) } ?? body
    }

    /// The states reachable without reading a word.
    func closure(_ states: Set<Int>) -> Set<Int> {
        var result = states
        var stack = Array(states)
        while let state = stack.popLast() {
            for next in empty[state] where result.insert(next).inserted { stack.append(next) }
        }
        return result
    }

    var initial: Set<Int> { closure([start]) }

    /// The states after reading a word: a keyword that fits wins over reading the word as a value.
    func read(_ word: String, from states: Set<Int>) -> Set<Int> {
        var byKeyword: Set<Int> = []
        var byValue: Set<Int> = []
        for state in states {
            for (edge, target) in edges[state] {
                switch edge {
                case .token(let token, _, _, _):
                    if token.caseInsensitiveCompare(word) == .orderedSame { byKeyword.insert(target) }
                case .value:
                    byValue.insert(target)
                }
            }
        }
        return closure(byKeyword.isEmpty ? byValue : byKeyword)
    }

    /// What can be read next.
    func next(from states: Set<Int>) -> [Edge] {
        states.sorted().flatMap { edges[$0].map(\.edge) }
    }
}

// MARK: Walking a command

/// Works out the completions and the argument hint for a position.
struct RedisCompletionWalker {
    let position: RedisCompletionPosition
    let context: RedisCompletionContext
    var catalog: RedisCommandCatalog { context.catalog }

    /// Search commands whose second word is an index, for index and field names.
    static let indexCommands: Set<String> = [
        "FT.SEARCH", "FT.AGGREGATE", "FT.EXPLAIN", "FT.EXPLAINCLI", "FT.PROFILE", "FT.SPELLCHECK", "FT.TAGVALS", "FT.ALTER", "FT.INFO",
        "FT.DROPINDEX", "FT.ALIASADD", "FT.ALIASUPDATE", "FT.SYNUPDATE", "FT.SYNDUMP", "FT.HYBRID", "FT.CURSOR READ", "FT.CURSOR DEL",
    ]
    /// Search commands with fields to complete.
    static let fieldCommands: Set<String> = [
        "FT.SEARCH", "FT.AGGREGATE", "FT.EXPLAIN", "FT.EXPLAINCLI", "FT.PROFILE", "FT.SPELLCHECK", "FT.TAGVALS", "FT.ALTER", "FT.HYBRID",
    ]
    /// Search commands whose results sort first among FT.* commands, in this order.
    static let preferredSearchCommands = ["FT.SEARCH", "FT.AGGREGATE", "FT.CREATE", "FT.EXPLAIN", "FT.PROFILE"]

    /// The command being typed: its documentation and the words after its name.
    func resolve() -> (doc: RedisCommandDoc, arguments: [RedisCompletionPosition.Word])? {
        guard let first = position.words.first, let top = catalog.doc(named: first.text) else { return nil }
        if !top.subcommands.isEmpty, position.words.count >= 2, let sub = catalog.doc(named: top.name + " " + position.words[1].text) {
            return (sub, Array(position.words.dropFirst(2)))
        }
        return (top, Array(position.words.dropFirst()))
    }

    func items() -> [RedisCompletionItem] {
        if position.words.isEmpty {
            return position.isQuoted ? [] : commandItems()
        }
        if position.words.count == 1, let top = catalog.doc(named: position.words[0].text), !top.subcommands.isEmpty {
            return position.isQuoted ? [] : subcommandItems(of: top)
        }
        guard let (doc, arguments) = resolve() else { return [] }
        return argumentItems(doc: doc, arguments: arguments)
    }

    // MARK: Names

    private func commandItems() -> [RedisCompletionItem] {
        let prefix = position.partial.uppercased()
        var matches = catalog.topLevelCommands.filter { !$0.isInternal && $0.name.hasPrefix(prefix) }
        // A container’s subcommands, written out, once its name is typed in full.
        if let container = catalog.doc(named: prefix), !container.subcommands.isEmpty {
            matches += container.subcommands.compactMap { catalog.doc(named: $0) }.filter { !$0.isInternal }
        }
        let preferred = Self.preferredSearchCommands
        matches.sort { lhs, rhs in
            if lhs.isDeprecated != rhs.isDeprecated { return !lhs.isDeprecated }
            let lhsRank = preferred.firstIndex(of: lhs.name), rhsRank = preferred.firstIndex(of: rhs.name)
            if lhs.name.hasPrefix("FT."), rhs.name.hasPrefix("FT."), lhsRank != nil || rhsRank != nil {
                return (lhsRank ?? preferred.count) < (rhsRank ?? preferred.count)
            }
            return lhs.name < rhs.name
        }
        return matches.map { doc in
            RedisCompletionItem(text: doc.name + (doc.arity == 1 && doc.arguments.isEmpty ? "" : " "), label: doc.name, kind: .command,
                                detail: doc.argumentSyntax.isEmpty ? nil : doc.argumentSyntax, summary: doc.summary.isEmpty ? nil : doc.summary,
                                isDeprecated: doc.isDeprecated)
        }
    }

    private func subcommandItems(of container: RedisCommandDoc) -> [RedisCompletionItem] {
        let prefix = position.partial.uppercased()
        return container.subcommands.compactMap { catalog.doc(named: $0) }
            .filter { !$0.isInternal && ($0.nameWords.last ?? "").hasPrefix(prefix) }
            .sorted { $0.name < $1.name }
            .map { doc in
                let word = doc.nameWords.last ?? doc.name
                return RedisCompletionItem(text: word, kind: .subcommand, detail: doc.syntax, summary: doc.summary.isEmpty ? nil : doc.summary,
                                           isDeprecated: doc.isDeprecated)
            }
    }

    // MARK: Arguments

    private func states(for doc: RedisCommandDoc, arguments: [RedisCompletionPosition.Word]) -> (RedisCompletionGrammar, Set<Int>) {
        let grammar = RedisCompletionGrammar(arguments: doc.arguments)
        var states = grammar.initial
        for word in arguments {
            states = grammar.read(word.text, from: states)
            if states.isEmpty { break }
        }
        return (grammar, states)
    }

    private func argumentItems(doc: RedisCommandDoc, arguments: [RedisCompletionPosition.Word]) -> [RedisCompletionItem] {
        let partial = position.partial
        let isSearch = doc.name.hasPrefix("FT.")
        // `@field` anywhere in a Search command, the query included: whatever comes before the `@` stays.
        if isSearch, Self.fieldCommands.contains(doc.name), let at = partial.lastIndex(of: "@") {
            let lead = String(partial[..<at])
            return fieldItems(index: arguments.first?.text, prefix: String(partial[partial.index(after: at)...])) { field in
                guard position.isQuoted else { return (lead + "@" + field.name, nil) }
                let skeleton = field.querySkeleton
                return (lead + skeleton.text, skeleton.placeholder)
            }
        }
        var expected: [RedisCompletionGrammar.Edge] = []
        if doc.hasArguments {
            let (grammar, states) = states(for: doc, arguments: arguments)
            expected = grammar.next(from: states)
        }
        var items: [RedisCompletionItem] = []
        // Keywords, unless already typed (when they can’t repeat).
        if !position.isQuoted {
            let typed = Set(arguments.map { $0.text.uppercased() })
            var seen: Set<String> = []
            for edge in expected {
                guard case .token(let token, _, let argument, let repeats) = edge, !token.isEmpty,
                      token.uppercased().hasPrefix(partial.uppercased()), repeats || !typed.contains(token.uppercased()),
                      seen.insert(token.uppercased()).inserted else { continue }
                items.append(RedisCompletionItem(text: token, kind: .keyword, detail: argument.kind == .pureToken ? nil : argument.syntax,
                                                 summary: argument.summary, isDeprecated: argument.deprecatedSince != nil))
            }
        }
        // Values the app can name.
        let values = expected.compactMap { edge -> RedisCommandArgument? in
            if case .value(let argument, _) = edge { argument } else { nil }
        }
        let wantsKey = values.contains { $0.kind == .key } || (!doc.hasArguments && isKeyPosition(doc: doc, argumentCount: arguments.count))
        if wantsKey {
            items += context.keyNames(partial).map { key in
                RedisCompletionItem(text: position.isQuoted ? key.text : RedisCommandLine.quote(key.bytes), label: key.text, kind: .key)
            }
        }
        if isSearch, Self.indexCommands.contains(doc.name), values.contains(where: { $0.name == "index" }) {
            items += context.indexNames().filter { $0.lowercased().hasPrefix(partial.lowercased()) }.sorted().map { name in
                RedisCompletionItem(text: position.isQuoted ? name : RedisCommandLine.quote(Data(name.utf8)), label: name, kind: .index)
            }
        }
        // Arguments that take field names: properties are written `@name` (GROUPBY, SORTBY), fields as they are.
        if isSearch, Self.fieldCommands.contains(doc.name), !position.isQuoted {
            if values.contains(where: { $0.name.lowercased().contains("property") }) {
                items += fieldItems(index: arguments.first?.text, prefix: partial) { ("@" + $0.name, nil) }
            } else if values.contains(where: { $0.name.lowercased().contains("field") }) {
                items += fieldItems(index: arguments.first?.text, prefix: partial) { ($0.name, nil) }
            }
        }
        return items
    }

    /// Whether the next argument of a command without documentation is a key, by its key positions.
    private func isKeyPosition(doc: RedisCommandDoc, argumentCount: Int) -> Bool {
        let words = doc.nameWords + Array(repeating: "x", count: argumentCount + 1)
        let command = RedisCommand(arguments: words.map { Data($0.utf8) })
        return doc.keyPositions(in: command).contains(words.count - 1)
    }

    /// An index’s fields that start with some text, each written as `form` says (with the part to select, if any).
    private func fieldItems(index: String?, prefix: String, form: (RedisCompletionField) -> (text: String, placeholder: String?)) -> [RedisCompletionItem] {
        guard let index, !index.isEmpty else { return [] }
        return context.indexFields(index).filter { $0.name.lowercased().hasPrefix(prefix.lowercased()) }.map { field in
            let (text, placeholder) = form(field)
            let range = placeholder.map { (text as NSString).range(of: $0, options: .backwards) }
            return RedisCompletionItem(text: text, label: "@" + field.name, kind: .field, detail: field.type,
                                       placeholder: range.flatMap { $0.location == NSNotFound ? nil : $0 })
        }
    }

    // MARK: Argument hints

    func signatureHelp() -> RedisSignatureHelp? {
        guard let (doc, arguments) = resolve() else { return nil }
        var syntax = doc.name
        var ranges: [NSRange] = []
        for argument in doc.arguments {
            syntax += " "
            let text = argument.syntax
            ranges.append(NSRange(location: syntax.utf16.count, length: text.utf16.count))
            syntax += text
        }
        var active: Int?
        if doc.hasArguments, !doc.arguments.isEmpty {
            let (grammar, states) = states(for: doc, arguments: arguments)
            let expected = grammar.next(from: states)
            let partial = position.partial.uppercased()
            let fitting = expected.filter { edge in
                switch edge {
                case .token(let token, _, _, _): partial.isEmpty || token.uppercased().hasPrefix(partial)
                case .value: true
                }
            }
            active = (fitting.isEmpty ? expected : fitting).map(\.top).min()
        }
        var remaining = ""
        if let active {
            let from = position.partial.isEmpty || doc.arguments[active].isOptional ? active : active + 1
            remaining = doc.arguments.dropFirst(from).map(\.syntax).joined(separator: " ")
        }
        return RedisSignatureHelp(command: doc.name, syntax: syntax, parameters: ranges, activeParameter: active, summary: doc.summary,
                                  remainingSyntax: remaining)
    }
}

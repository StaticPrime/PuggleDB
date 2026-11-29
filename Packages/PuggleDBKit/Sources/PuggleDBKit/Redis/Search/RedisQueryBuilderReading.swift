import Foundation

// MARK: Reading commands into the builder

/// Why a command can’t be shown in the builder.
public struct RedisQueryBuilderReadingError: Error, Hashable, Sendable, LocalizedError {
    /// What the builder can’t show, as a sentence.
    public var reason: String

    /// An error for a reason, as a sentence.
    public init(_ reason: String) {
        self.reason = reason
    }

    public var errorDescription: String? { "The builder can’t show this search. \(reason) Keep editing it as text." }
}

extension RedisQueryBuilder {
    /// The builder for a hand-written `FT.SEARCH` or `FT.AGGREGATE` line, when it can show it; else an error saying
    /// what it can’t show. `fields` (the index’s) give vectors their number type. Commands the builder wrote read back
    /// to the same builder, except that a group of single plain words becomes one words clause and a group of single
    /// values of one TAG field becomes one clause matching all of them, which mean the same.
    public static func reading(_ line: String, fields: [RedisQueryBuilderField] = []) throws -> RedisQueryBuilder {
        let arguments: [Data]
        do {
            arguments = try RedisCommandLine.split(line)
        } catch {
            throw RedisQueryBuilderReadingError(error.localizedDescription)
        }
        return try reading(RedisCommand(arguments: arguments), fields: fields)
    }

    /// The builder for an `FT.SEARCH` or `FT.AGGREGATE` command, when it can show it.
    public static func reading(_ command: RedisCommand, fields: [RedisQueryBuilderField] = []) throws -> RedisQueryBuilder {
        try RedisQueryBuilderCommandReader(fields: fields).read(command)
    }

    /// The builder for a line, keeping this builder’s IDs (and a vector taken from a document) wherever the line says
    /// the same thing, so the UI keeps its selection when text is edited and read back.
    public func reading(_ line: String, fields: [RedisQueryBuilderField] = []) throws -> RedisQueryBuilder {
        var read = try Self.reading(line, fields: fields)
        read.adoptIDs(from: self)
        return read
    }
}

/// Reads the options and steps of search commands into a builder.
struct RedisQueryBuilderCommandReader {
    let fields: [String: RedisQueryBuilderField]

    init(fields: [RedisQueryBuilderField]) {
        self.fields = Dictionary(fields.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func read(_ command: RedisCommand) throws -> RedisQueryBuilder {
        let name = command.name
        guard name == "FT.SEARCH" || name == "FT.AGGREGATE" else {
            throw RedisQueryBuilderReadingError("Only FT.SEARCH and FT.AGGREGATE commands can be built.")
        }
        guard command.arguments.count >= 3 else { throw RedisQueryBuilderReadingError("The command needs an index and a query.") }
        let index = String(decoding: command.arguments[1], as: UTF8.self)
        guard let query = String(data: command.arguments[2], encoding: .utf8) else {
            throw RedisQueryBuilderReadingError("The query isn’t text.")
        }
        var builder = RedisQueryBuilder(index: index, mode: name == "FT.SEARCH" ? .search : .aggregate)
        let rest = Array(command.arguments.dropFirst(3))
        var parameters: [String: Data] = [:]
        var dialect = 1
        do {
            let options = name == "FT.SEARCH" ? try RedisSearchCommandReading.searchOptions(rest) : try RedisSearchCommandReading.aggregateOptions(rest)
            for option in options where option.name == "PARAMS" {
                var position = 1
                while position + 1 < option.arguments.count {
                    parameters[String(decoding: option.arguments[position], as: UTF8.self)] = option.arguments[position + 1]
                    position += 2
                }
            }
            if let value = options.last(where: { $0.name == "DIALECT" })?.text(0), let number = Int(value) { dialect = number }
            if name == "FT.SEARCH" { try readSearchOptions(options, into: &builder) } else { try readAggregateOptions(options, into: &builder) }
        } catch let error as RedisSearchCommandError {
            throw RedisQueryBuilderReadingError(error.message)
        }
        if builder.mode == .search { builder.options.dialect = dialect } else { builder.aggregateOptions.dialect = dialect }
        var parser = RedisQueryBuilderQueryParser(query: query, parameters: parameters, fields: fields, dialect: dialect)
        let parsed = try parser.parse()
        builder.root = parsed.root
        builder.vectorSearch = parsed.vectorSearch
        return builder
    }

    private func readSearchOptions(_ options: [RedisSearchOption], into builder: inout RedisQueryBuilder) throws {
        for option in options {
            let texts = option.texts
            switch option.name {
            case "NOCONTENT": builder.options.noContent = true
            case "VERBATIM": builder.options.verbatim = true
            case "NOSTOPWORDS": builder.options.noStopwords = true
            case "WITHSCORES": builder.options.withScores = true
            case "INORDER": builder.options.inOrder = true
            case "SLOP": builder.options.slop = try integer(texts[0], option.name)
            case "TIMEOUT": builder.options.timeout = try integer(texts[0], option.name)
            case "LANGUAGE": builder.options.language = texts[0]
            case "SCORER": builder.options.scorer = texts[0]
            case "LIMIT":
                builder.options.offset = try integer(texts[0], option.name)
                builder.options.limit = try integer(texts[1], option.name)
            case "SORTBY":
                if texts.contains(where: { $0.uppercased() == "WITHCOUNT" }) { throw RedisQueryBuilderReadingError("It sorts WITHCOUNT.") }
                builder.options.sortBy = RedisQueryBuilderSort(field: stripAt(texts[0]), ascending: texts.count < 2 || texts[1].uppercased() != "DESC")
            case "RETURN":
                var fields: [RedisQueryBuilderReturnField] = []
                var position = 1
                while position < texts.count {
                    var field = RedisQueryBuilderReturnField(field: stripAt(texts[position]))
                    if position + 2 < texts.count, texts[position + 1].uppercased() == "AS" {
                        field.alias = texts[position + 2]
                        position += 3
                    } else {
                        position += 1
                    }
                    fields.append(field)
                }
                if texts.first == "0" { builder.options.noContent = true } else { builder.options.returnFields = fields }
            case "SUMMARIZE":
                var summarize = RedisQueryBuilderSummarize()
                var position = 0
                while position < texts.count {
                    switch texts[position].uppercased() {
                    case "FIELDS":
                        let count = try integer(texts[position + 1], "SUMMARIZE FIELDS")
                        summarize.fields = Array(texts[(position + 2)..<(position + 2 + count)]).map(stripAt)
                        position += 2 + count
                    case "FRAGS": summarize.fragments = try integer(texts[position + 1], "FRAGS"); position += 2
                    case "LEN": summarize.length = try integer(texts[position + 1], "LEN"); position += 2
                    case "SEPARATOR": summarize.separator = texts[position + 1]; position += 2
                    default: position += 1
                    }
                }
                builder.options.summarize = summarize
            case "HIGHLIGHT":
                var highlight = RedisQueryBuilderHighlight()
                var position = 0
                while position < texts.count {
                    switch texts[position].uppercased() {
                    case "FIELDS":
                        let count = try integer(texts[position + 1], "HIGHLIGHT FIELDS")
                        highlight.fields = Array(texts[(position + 2)..<(position + 2 + count)]).map(stripAt)
                        position += 2 + count
                    case "TAGS":
                        highlight.openTag = texts[position + 1]
                        highlight.closeTag = texts[position + 2]
                        position += 3
                    default: position += 1
                    }
                }
                builder.options.highlight = highlight
            case "PARAMS", "DIALECT":
                break
            default:
                throw RedisQueryBuilderReadingError("It uses \(option.name), which the builder doesn’t have.")
            }
        }
    }

    private func readAggregateOptions(_ options: [RedisSearchOption], into builder: inout RedisQueryBuilder) throws {
        for option in options {
            let texts = option.texts
            switch option.name {
            case "VERBATIM": builder.aggregateOptions.verbatim = true
            case "ADDSCORES": builder.aggregateOptions.addScores = true
            case "SCORER": builder.aggregateOptions.scorer = texts[0]
            case "TIMEOUT": builder.aggregateOptions.timeout = try integer(texts[0], option.name)
            case "PARAMS", "DIALECT": break
            case "LOAD":
                if texts == ["*"] {
                    builder.pipeline.append(RedisAggregateStep(operation: .load(RedisAggregateLoad(all: true))))
                    continue
                }
                var load = RedisAggregateLoad()
                var position = 1
                while position < texts.count {
                    var field = RedisAggregateLoadField(property: stripAt(texts[position]))
                    if position + 2 < texts.count, texts[position + 1].uppercased() == "AS" {
                        field.alias = texts[position + 2]
                        position += 3
                    } else {
                        position += 1
                    }
                    load.fields.append(field)
                }
                builder.pipeline.append(RedisAggregateStep(operation: .load(load)))
            case "GROUPBY":
                builder.pipeline.append(RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: texts.dropFirst().map(stripAt)))))
            case "REDUCE":
                guard let last = builder.pipeline.indices.last, case .groupBy(var group) = builder.pipeline[last].operation else {
                    throw RedisQueryBuilderReadingError("A REDUCE doesn’t follow a GROUPBY.")
                }
                group.reducers.append(try reducer(texts))
                builder.pipeline[last].operation = .groupBy(group)
            case "APPLY":
                builder.pipeline.append(RedisAggregateStep(operation: .apply(RedisAggregateApply(expression: texts[0], alias: texts[1]))))
            case "FILTER":
                builder.pipeline.append(RedisAggregateStep(operation: .filter(texts[0])))
            case "SORTBY":
                var sort = RedisAggregateSortBy()
                let count = try integer(texts[0], "SORTBY")
                var position = 1
                while position <= count, position < texts.count {
                    var key = RedisAggregateSortKey(property: stripAt(texts[position]))
                    if position + 1 <= count, position + 1 < texts.count, ["ASC", "DESC"].contains(texts[position + 1].uppercased()) {
                        key.ascending = texts[position + 1].uppercased() == "ASC"
                        position += 2
                    } else {
                        position += 1
                    }
                    sort.keys.append(key)
                }
                if let maxIndex = texts.firstIndex(where: { $0.uppercased() == "MAX" }), maxIndex > count, maxIndex + 1 < texts.count {
                    sort.max = try integer(texts[maxIndex + 1], "SORTBY MAX")
                }
                builder.pipeline.append(RedisAggregateStep(operation: .sortBy(sort)))
            case "LIMIT":
                builder.pipeline.append(RedisAggregateStep(operation: .limit(offset: try integer(texts[0], "LIMIT"), count: try integer(texts[1], "LIMIT"))))
            case "WITHCURSOR":
                var cursor = RedisAggregateCursorOptions()
                var position = 0
                while position + 1 < texts.count {
                    if texts[position].uppercased() == "COUNT" { cursor.count = try integer(texts[position + 1], "COUNT") }
                    if texts[position].uppercased() == "MAXIDLE" { cursor.maxIdle = try integer(texts[position + 1], "MAXIDLE") }
                    position += 2
                }
                builder.aggregateOptions.cursor = cursor
            default:
                throw RedisQueryBuilderReadingError("It uses \(option.name), which the builder doesn’t have.")
            }
        }
    }

    /// A reducer from `[function, count, arguments…, AS, name]`.
    private func reducer(_ texts: [String]) throws -> RedisAggregateReducer {
        guard let function = RedisAggregateFunction(rawValue: texts[0].uppercased()) else {
            throw RedisQueryBuilderReadingError("It uses the reducer \(texts[0].uppercased()), which the builder doesn’t have.")
        }
        let count = try integer(texts[1], "REDUCE")
        let arguments = Array(texts[2..<min(2 + count, texts.count)])
        var reducer = RedisAggregateReducer(function: function)
        if 2 + count + 1 < texts.count, texts[2 + count].uppercased() == "AS" { reducer.alias = texts[2 + count + 1] }
        switch function {
        case .count:
            guard arguments.isEmpty else { throw RedisQueryBuilderReadingError("COUNT takes no arguments.") }
        case .quantile:
            guard arguments.count == 2, let quantile = Double(arguments[1]) else { throw RedisQueryBuilderReadingError("QUANTILE needs a property and a share.") }
            reducer.property = stripAt(arguments[0])
            reducer.quantile = quantile
        case .randomSample:
            guard arguments.count == 2, let size = Int(arguments[1]) else { throw RedisQueryBuilderReadingError("RANDOM_SAMPLE needs a property and a size.") }
            reducer.property = stripAt(arguments[0])
            reducer.sampleSize = size
        case .firstValue:
            guard !arguments.isEmpty else { throw RedisQueryBuilderReadingError("FIRST_VALUE needs a property.") }
            reducer.property = stripAt(arguments[0])
            if arguments.count >= 3, arguments[1].uppercased() == "BY" {
                reducer.orderBy = stripAt(arguments[2])
                if arguments.count >= 4 { reducer.orderAscending = arguments[3].uppercased() != "DESC" }
            }
        default:
            guard arguments.count == 1 else { throw RedisQueryBuilderReadingError("\(function.rawValue) needs one property.") }
            reducer.property = stripAt(arguments[0])
        }
        return reducer
    }

    private func integer(_ text: String, _ option: String) throws -> Int {
        guard let value = Int(text) else { throw RedisQueryBuilderReadingError("\(option) needs a whole number, not “\(text)”.") }
        return value
    }

    private func stripAt(_ text: String) -> String {
        text.hasPrefix("@") ? String(text.dropFirst()) : text
    }
}

// MARK: Reading queries

/// Reads the search query language into the builder’s clause tree.
struct RedisQueryBuilderQueryParser {
    /// A parsed piece of a query.
    enum Node {
        case clause(RedisQueryBuilderClause)
        /// A group; `explicit` when it was written in parentheses.
        case group(RedisQueryBuilderGroup, explicit: Bool)
        /// A plain word, which may join others into one words clause.
        case word(String, field: String?)
    }

    let characters: [Character]
    var position = 0
    let parameters: [String: Data]
    let fields: [String: RedisQueryBuilderField]
    let dialect: Int

    init(query: String, parameters: [String: Data], fields: [String: RedisQueryBuilderField], dialect: Int) {
        characters = Array(query)
        self.parameters = parameters
        self.fields = fields
        self.dialect = dialect
    }

    // MARK: The whole query

    mutating func parse() throws -> (root: RedisQueryBuilderGroup, vectorSearch: RedisQueryBuilderVectorSearch?) {
        var filter = characters
        var vectorSearch: RedisQueryBuilderVectorSearch?
        if let arrow = topLevelKNN() {
            vectorSearch = try parseKNN(Array(characters[arrow...]))
            filter = Array(characters[..<arrow])
            // The filter is `*`, or parenthesized as a whole.
            let trimmed = String(filter).trimmingCharacters(in: .whitespaces)
            if trimmed == "*" {
                filter = []
            } else if trimmed.hasPrefix("("), let close = Self.matchingParenthesis(Array(trimmed), from: 0), close == trimmed.count - 1 {
                filter = Array(trimmed.dropFirst().dropLast())
            }
        }
        var parser = RedisQueryBuilderQueryParser(characters: filter, parameters: parameters, fields: fields, dialect: dialect)
        let trimmed = String(filter).trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == "*" { return (RedisQueryBuilderGroup(), vectorSearch) }
        let node = try parser.parseSequence(field: nil, closing: nil)
        parser.skipSpaces()
        guard parser.isAtEnd else { throw parser.failure("There’s more after the query ends") }
        let root: RedisQueryBuilderGroup
        switch node {
        case .group(let group, false): root = group
        default: root = RedisQueryBuilderGroup(items: [Self.item(node)])
        }
        return (root, vectorSearch)
    }

    private init(characters: [Character], parameters: [String: Data], fields: [String: RedisQueryBuilderField], dialect: Int) {
        self.characters = characters
        self.parameters = parameters
        self.fields = fields
        self.dialect = dialect
    }

    var isAtEnd: Bool { position >= characters.count }
    var peek: Character? { isAtEnd ? nil : characters[position] }

    func peek(_ offset: Int) -> Character? {
        position + offset < characters.count ? characters[position + offset] : nil
    }

    mutating func skipSpaces() {
        while let character = peek, character.isWhitespace { position += 1 }
    }

    func failure(_ reason: String) -> RedisQueryBuilderReadingError {
        RedisQueryBuilderReadingError("\(reason) (at character \(position + 1) of the query).")
    }

    /// Where `=>[` starts at the top level (outside quotes, braces, brackets and parentheses), for a KNN search.
    private func topLevelKNN() -> Int? {
        var depth = 0
        var index = 0
        var quote: Character?
        while index < characters.count {
            let character = characters[index]
            if character == "\\" { index += 2; continue }
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" {
                quote = "\""
            } else if character == "'", index > 0, characters[index - 1] == "w" {
                quote = "'"
            } else if "({[".contains(character) {
                depth += 1
            } else if ")}]".contains(character) {
                depth -= 1
            } else if depth == 0, character == "=", index + 2 < characters.count, characters[index + 1] == ">" {
                var next = index + 2
                while next < characters.count, characters[next].isWhitespace { next += 1 }
                if next < characters.count, characters[next] == "[" { return index }
            }
            index += 1
        }
        return nil
    }

    /// The index of the parenthesis closing the one at `start`.
    static func matchingParenthesis(_ characters: [Character], from start: Int) -> Int? {
        var depth = 0
        var index = start
        var quote: Character?
        while index < characters.count {
            let character = characters[index]
            if character == "\\" { index += 2; continue }
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" {
                quote = "\""
            } else if character == "(" {
                depth += 1
            } else if character == ")" {
                depth -= 1
                if depth == 0 { return index }
            }
            index += 1
        }
        return nil
    }

    /// `=>[KNN k @field $vector [EF_RUNTIME n] [AS alias]]`, perhaps followed by `=>{$yield_distance_as: alias}`.
    private func parseKNN(_ text: [Character]) throws -> RedisQueryBuilderVectorSearch {
        let string = String(text)
        guard let open = string.firstIndex(of: "["), let close = string.lastIndex(of: "]") else {
            throw RedisQueryBuilderReadingError("Its vector search can’t be read.")
        }
        let tokens = string[string.index(after: open)..<close].split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 4, tokens[0].uppercased() == "KNN", tokens[2].hasPrefix("@"), tokens[3].hasPrefix("$") else {
            throw RedisQueryBuilderReadingError("Only KNN vector searches can be built (=>[KNN k @field $vector …]).")
        }
        let field = RedisSearchSyntax.unescape(String(tokens[2].dropFirst()))
        guard let k = try integerValue(tokens[1]) else { throw RedisQueryBuilderReadingError("The vector search’s K isn’t a whole number.") }
        var search = RedisQueryBuilderVectorSearch(field: field, k: k, vector: try vector(named: String(tokens[3].dropFirst()), field: field))
        var index = 4
        while index < tokens.count {
            switch tokens[index].uppercased() {
            case "EF_RUNTIME" where index + 1 < tokens.count:
                search.efRuntime = try integerValue(tokens[index + 1])
                index += 2
            case "AS" where index + 1 < tokens.count:
                search.scoreAlias = tokens[index + 1]
                index += 2
            default:
                throw RedisQueryBuilderReadingError("Its vector search uses \(tokens[index]), which the builder doesn’t have.")
            }
        }
        let after = string[string.index(after: close)...].trimmingCharacters(in: .whitespaces)
        if !after.isEmpty {
            var parser = RedisQueryBuilderQueryParser(characters: Array(after), parameters: parameters, fields: fields, dialect: dialect)
            for (key, value) in try parser.parseAttributes() {
                guard key == "$yield_distance_as" else { throw RedisQueryBuilderReadingError("Its vector search uses \(key), which the builder doesn’t have.") }
                search.scoreAlias = value
            }
        }
        return search
    }

    /// A parameter’s bytes as a vector for a field, with the field’s type and size (FLOAT32 when the field isn’t known).
    private func vector(named name: String, field: String) throws -> RedisQueryBuilderVector {
        guard let bytes = parameters[name] else { throw RedisQueryBuilderReadingError("It uses $\(name), but PARAMS doesn’t give it.") }
        let options = fields[field]?.vector
        let type = options?.dataType ?? .float32
        var vector = RedisQueryBuilderVector(source: .blob(bytes), dataType: type, dimensions: options?.dimensions)
        if let numbers = RedisQueryBuilderVectorEncoding.decode(bytes, as: type), numbers.allSatisfy(\.isFinite),
           options?.dimensions.map({ $0 == numbers.count }) ?? true {
            vector.source = .numbers(numbers)
        }
        return vector
    }

    /// A whole number, or a parameter holding one.
    private func integerValue(_ token: String) throws -> Int? {
        if token.hasPrefix("$") {
            guard let value = parameters[String(token.dropFirst())] else { throw RedisQueryBuilderReadingError("It uses \(token), but PARAMS doesn’t give it.") }
            return Int(String(decoding: value, as: UTF8.self))
        }
        return Int(token)
    }

    /// A number (`-inf`, `+inf` and `inf` too), or a parameter holding one.
    private func numberValue(_ token: String) throws -> Double? {
        var text = token
        if token.hasPrefix("$") {
            guard let value = parameters[String(token.dropFirst())] else { throw RedisQueryBuilderReadingError("It uses \(token), but PARAMS doesn’t give it.") }
            text = String(decoding: value, as: UTF8.self)
        }
        switch text.lowercased() {
        case "inf", "+inf": return .infinity
        case "-inf": return -.infinity
        default: return Double(text)
        }
    }

    // MARK: Sequences

    /// Clauses up to `closing` (or the end): an intersection of unions or a union of intersections, as the dialect
    /// reads `a b | c` (DIALECT 2 and later: `(a b) | c`; DIALECT 1: `a (b | c)`).
    mutating func parseSequence(field: String?, closing: Character?) throws -> Node {
        var alternatives: [[Node]] = [[]]
        var chains: [[Node]] = []
        while true {
            skipSpaces()
            guard let character = peek, character != closing else { break }
            if character == ")" || character == "}" || character == "]" { throw failure("A “\(character)” isn’t opened") }
            if character == "|" {
                position += 1
                if dialect >= 2 {
                    guard !(alternatives.last ?? []).isEmpty else { throw failure("A “|” has nothing before it") }
                    alternatives.append([])
                } else {
                    guard !chains.isEmpty else { throw failure("A “|” has nothing before it") }
                    skipSpaces()
                    chains[chains.count - 1].append(try parseUnary(field: field))
                }
                continue
            }
            let node = try parseUnary(field: field)
            if dialect >= 2 { alternatives[alternatives.count - 1].append(node) } else { chains.append([node]) }
        }
        func intersection(_ nodes: [Node]) -> Node {
            nodes.count == 1 ? nodes[0] : .group(RedisQueryBuilderGroup(match: .all, items: []), explicit: false).with(nodes)
        }
        if dialect >= 2 {
            guard let last = alternatives.last, !last.isEmpty else { throw failure("A “|” has nothing after it") }
            if alternatives.count == 1 { return intersection(alternatives[0]) }
            return Node.group(RedisQueryBuilderGroup(match: .any), explicit: false).with(alternatives.map(intersection))
        }
        guard !chains.isEmpty else { throw failure("There’s nothing to search for") }
        let unions = chains.map { chain in chain.count == 1 ? chain[0] : Node.group(RedisQueryBuilderGroup(match: .any), explicit: false).with(chain) }
        return intersection(unions)
    }

    /// A clause or group with its `-` or `~` and its attributes.
    mutating func parseUnary(field: String?) throws -> Node {
        var negated = false
        var optional = false
        if peek == "-", let next = peek(1), !next.isWhitespace {
            negated = true
            position += 1
        } else if peek == "~", let next = peek(1), !next.isWhitespace {
            optional = true
            position += 1
        }
        var node = try parsePrimary(field: field)
        let saved = position
        skipSpaces()
        if peek == "=", peek(1) == ">" {
            var lookahead = position + 2
            while lookahead < characters.count, characters[lookahead].isWhitespace { lookahead += 1 }
            if lookahead < characters.count, characters[lookahead] == "{" {
                node = try apply(try parseAttributes(), to: node)
            } else {
                throw failure("A vector search can only follow the whole query")
            }
        } else {
            position = saved
        }
        guard negated || optional else { return node }
        var item = Self.item(node)
        switch item {
        case .clause(var clause):
            clause.isNegated = negated
            clause.isOptional = optional
            item = .clause(clause)
        case .group(var group):
            group.isNegated = negated
            group.isOptional = optional
            item = .group(group)
        }
        return Self.node(item)
    }

    /// `=> { $key: value; … }`, keys in lowercase.
    mutating func parseAttributes() throws -> [(String, String)] {
        skipSpaces()
        guard peek == "=", peek(1) == ">" else { throw failure("Attributes start with =>") }
        position += 2
        skipSpaces()
        guard peek == "{" else { throw failure("Attributes are written in braces") }
        position += 1
        var text = ""
        while let character = peek, character != "}" {
            text.append(character)
            position += 1
        }
        guard peek == "}" else { throw failure("Attributes’ braces aren’t closed") }
        position += 1
        return try text.split(separator: ";").compactMap { pair in
            let trimmed = pair.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            guard let colon = trimmed.firstIndex(of: ":") else { throw failure("An attribute has no value") }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return (key, value)
        }
    }

    private func apply(_ attributes: [(String, String)], to node: Node) throws -> Node {
        var item = Self.item(node)
        for (key, value) in attributes {
            switch key {
            case "$weight":
                guard let weight = Double(value) else { throw failure("A weight isn’t a number") }
                switch item {
                case .clause(var clause): clause.weight = weight; item = .clause(clause)
                case .group(var group): group.weight = weight; item = .group(group)
                }
            case "$yield_distance_as", "$epsilon":
                guard case .clause(var clause) = item, case .vectorRange(var range) = clause.condition else {
                    throw failure("\(key) only applies to a vector range")
                }
                if key == "$epsilon" {
                    guard let epsilon = Double(value) else { throw failure("EPSILON isn’t a number") }
                    range.epsilon = epsilon
                } else {
                    range.distanceAlias = value
                }
                clause.condition = .vectorRange(range)
                item = .clause(clause)
            default:
                throw RedisQueryBuilderReadingError("It uses the attribute \(key), which the builder doesn’t have.")
            }
        }
        return Self.node(item)
    }

    // MARK: Clauses

    mutating func parsePrimary(field: String?) throws -> Node {
        skipSpaces()
        guard let character = peek else { throw failure("The query ends too early") }
        switch character {
        case "(":
            position += 1
            let inner = try parseSequence(field: field, closing: ")")
            guard peek == ")" else { throw failure("A parenthesis isn’t closed") }
            position += 1
            return parenthesized(inner, field: field)
        case "@":
            position += 1
            let name = readFieldName()
            guard !name.isEmpty else { throw failure("A field’s name is missing after @") }
            if peek == ":" {
                position += 1
                return try parseFieldExpression(name)
            }
            if let operation = readComparison() {
                skipSpaces()
                let token = readToken()
                guard let number = try numberValue(token) else { throw failure("A comparison needs a number") }
                let range: RedisQueryBuilderRange
                switch operation {
                case ">": range = RedisQueryBuilderRange(minimum: number, excludesMinimum: true)
                case ">=": range = RedisQueryBuilderRange(minimum: number)
                case "<": range = RedisQueryBuilderRange(maximum: number, excludesMaximum: true)
                case "<=": range = RedisQueryBuilderRange(maximum: number)
                case "==": range = .equal(to: number)
                default: throw RedisQueryBuilderReadingError("It compares with \(operation), which the builder doesn’t have.")
                }
                return .clause(RedisQueryBuilderClause(field: name, condition: .numeric(range)))
            }
            throw failure("A field needs a “:” after its name")
        case "*":
            if let next = peek(1), !next.isWhitespace, next != ")" { return try parseTerm(field: field) }
            throw RedisQueryBuilderReadingError("“*” can only be the whole query.")
        case "{", "[":
            throw failure("A “\(character)” needs a field before it")
        default:
            if matches("ismissing(") {
                position += "ismissing(".count
                skipSpaces()
                guard peek == "@" else { throw failure("ismissing() takes a field") }
                position += 1
                let name = readFieldName()
                skipSpaces()
                guard peek == ")" else { throw failure("ismissing() isn’t closed") }
                position += 1
                return .clause(RedisQueryBuilderClause(field: name, condition: .missing))
            }
            return try parseTerm(field: field)
        }
    }

    /// A parenthesized sequence: plain words alone make one words clause; single values of one TAG field make one
    /// clause matching all of them; anything else is a group. Inside a field’s parentheses (`@f:(…)`), the
    /// parentheses only scope the field.
    private func parenthesized(_ inner: Node, field: String?) -> Node {
        if case .group(let group, false) = inner, group.match == .all, group.items.count >= 2 {
            let words = group.items.compactMap { item -> String? in
                guard case .clause(let clause) = item, clause.field == field, !clause.isNegated, !clause.isOptional, clause.weight == nil,
                      case .text(let match) = clause.condition, match.mode == .words, match.words.count == 1 else { return nil }
                return match.text
            }
            if words.count == group.items.count {
                return .clause(RedisQueryBuilderClause(field: field, condition: .text(RedisQueryBuilderTextMatch(mode: .words, text: words.joined(separator: " ")))))
            }
            let tags = group.items.compactMap { item -> (String, String, Bool)? in
                guard case .clause(let clause) = item, let name = clause.field, !clause.isNegated, !clause.isOptional, clause.weight == nil,
                      case .tag(let match) = clause.condition, match.values.count == 1, !match.matchesAll else { return nil }
                return (name, match.values[0], match.isPrefix)
            }
            if tags.count == group.items.count, Set(tags.map(\.0)).count == 1, Set(tags.map(\.2)).count == 1 {
                return .clause(RedisQueryBuilderClause(field: tags[0].0, condition: .tag(RedisQueryBuilderTagMatch(values: tags.map(\.1), matchesAll: true,
                                                                                                                  isPrefix: tags[0].2))))
            }
        }
        if field != nil { return inner }
        if case .word(let text, let wordField) = inner {
            return .group(RedisQueryBuilderGroup(items: [.clause(RedisQueryBuilderClause(field: wordField, condition: .text(RedisQueryBuilderTextMatch(text: text))))]),
                          explicit: true)
        }
        switch inner {
        case .group(var group, false):
            group.id = UUID()
            return .group(group, explicit: true)
        default:
            return .group(RedisQueryBuilderGroup(items: [Self.item(inner)]), explicit: true)
        }
    }

    private mutating func parseFieldExpression(_ name: String) throws -> Node {
        guard let character = peek else { throw failure("Nothing follows @\(name):") }
        switch character {
        case "{":
            position += 1
            return .clause(RedisQueryBuilderClause(field: name, condition: try parseTags(field: name)))
        case "[":
            position += 1
            return .clause(RedisQueryBuilderClause(field: name, condition: try parseBrackets(field: name)))
        case "(":
            position += 1
            let inner = try parseSequence(field: name, closing: ")")
            guard peek == ")" else { throw failure("A parenthesis isn’t closed") }
            position += 1
            return parenthesized(inner, field: name)
        default:
            if character.isWhitespace { throw failure("Nothing follows @\(name):") }
            return try parseTerm(field: name)
        }
    }

    /// `{a | b\ c | d*}`, or `{""}` for the empty value.
    private mutating func parseTags(field: String) throws -> RedisQueryBuilderCondition {
        var parts: [String] = []
        var current = ""
        var escaped = false
        while let character = peek {
            position += 1
            if escaped {
                current.append("\\")
                current.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                parts.append(current)
                current = ""
            } else if character == "}" {
                parts.append(current)
                return try tagCondition(parts.map { $0.trimmingCharacters(in: .whitespaces) })
            } else {
                current.append(character)
            }
        }
        throw failure("A tag’s braces aren’t closed")
    }

    private func tagCondition(_ parts: [String]) throws -> RedisQueryBuilderCondition {
        if parts == ["\"\""] { return .empty(.tag) }
        var values: [String] = []
        var prefixes: [Bool] = []
        for part in parts {
            guard !part.isEmpty else { throw RedisQueryBuilderReadingError("A tag list has an empty value.") }
            if part.hasPrefix("*") || part.hasPrefix("w'") {
                throw RedisQueryBuilderReadingError("It matches tags by suffix, substring or pattern, which the builder doesn’t have.")
            }
            let isPrefix = part.hasSuffix("*") && !part.hasSuffix("\\*")
            prefixes.append(isPrefix)
            values.append(RedisSearchSyntax.unescape(isPrefix ? String(part.dropLast()) : part))
        }
        guard Set(prefixes).count == 1 else { throw RedisQueryBuilderReadingError("It mixes prefixes and whole values in one tag list.") }
        return .tag(RedisQueryBuilderTagMatch(values: values, isPrefix: prefixes[0]))
    }

    /// `[min max]`, `[lon lat radius unit]`, `[WITHIN $shape]` or `[VECTOR_RANGE r $vector]`.
    private mutating func parseBrackets(field: String) throws -> RedisQueryBuilderCondition {
        var text = ""
        while let character = peek, character != "]" {
            text.append(character)
            position += 1
        }
        guard peek == "]" else { throw failure("A bracket isn’t closed") }
        position += 1
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = tokens.first else { throw failure("Brackets are empty") }
        if first.uppercased() == "VECTOR_RANGE" {
            guard tokens.count == 3, tokens[2].hasPrefix("$"), let radius = try numberValue(tokens[1]) else {
                throw RedisQueryBuilderReadingError("A vector range is written [VECTOR_RANGE radius $vector].")
            }
            return .vectorRange(RedisQueryBuilderVectorRange(radius: radius, vector: try vector(named: String(tokens[2].dropFirst()), field: field)))
        }
        if let relation = RedisQueryBuilderGeoShape.Relation(rawValue: first.uppercased()) {
            guard tokens.count == 2 else { throw RedisQueryBuilderReadingError("A shape search is written [\(relation.rawValue) $shape].") }
            var wkt = tokens[1]
            if wkt.hasPrefix("$") {
                guard let value = parameters[String(wkt.dropFirst())] else { throw RedisQueryBuilderReadingError("It uses \(wkt), but PARAMS doesn’t give it.") }
                wkt = String(decoding: value, as: UTF8.self)
            }
            return .geoShape(RedisQueryBuilderGeoShape(relation: relation, wkt: wkt))
        }
        if tokens.count == 4, let unit = RedisGeoUnit(rawValue: tokens[3].lowercased()) {
            return .geo(RedisQueryBuilderGeoRadius(longitude: try numberValue(tokens[0]), latitude: try numberValue(tokens[1]),
                                                   radius: try numberValue(tokens[2]), unit: unit))
        }
        guard tokens.count == 2 else { throw RedisQueryBuilderReadingError("A range is written [minimum maximum].") }
        func end(_ token: String) throws -> (Double?, Bool) {
            let exclusive = token.hasPrefix("(")
            let body = exclusive ? String(token.dropFirst()) : token
            guard let value = try numberValue(body) else { throw RedisQueryBuilderReadingError("“\(token)” isn’t a number.") }
            return (value.isInfinite ? nil : value, exclusive && !value.isInfinite)
        }
        let (minimum, excludesMinimum) = try end(tokens[0])
        let (maximum, excludesMaximum) = try end(tokens[1])
        return .numeric(RedisQueryBuilderRange(minimum: minimum, excludesMinimum: excludesMinimum, maximum: maximum, excludesMaximum: excludesMaximum))
    }

    /// A word, phrase, prefix, suffix, substring, fuzzy match or pattern, on a field or on every TEXT field.
    private mutating func parseTerm(field: String?) throws -> Node {
        guard let character = peek else { throw failure("The query ends too early") }
        func clause(_ mode: RedisQueryBuilderTextMatch.Mode, _ text: String, fuzziness: Int = 1) -> Node {
            .clause(RedisQueryBuilderClause(field: field, condition: .text(RedisQueryBuilderTextMatch(mode: mode, text: text, fuzziness: fuzziness))))
        }
        if character == "\"" {
            position += 1
            var text = ""
            while let next = peek, next != "\"" {
                if next == "\\", let escaped = peek(1) {
                    text.append(escaped)
                    position += 2
                    continue
                }
                text.append(next)
                position += 1
            }
            guard peek == "\"" else { throw failure("A quote isn’t closed") }
            position += 1
            if text.isEmpty {
                guard field != nil else { throw RedisQueryBuilderReadingError("An empty phrase needs a field.") }
                return .clause(RedisQueryBuilderClause(field: field, condition: .empty(.text)))
            }
            return clause(.phrase, text)
        }
        if character == "w", peek(1) == "'" {
            position += 2
            var text = ""
            while let next = peek, next != "'" {
                if next == "\\", let escaped = peek(1) {
                    text.append(escaped)
                    position += 2
                    continue
                }
                text.append(next)
                position += 1
            }
            guard peek == "'" else { throw failure("A pattern’s quote isn’t closed") }
            position += 1
            return clause(.wildcard, text)
        }
        if character == "%" {
            var opening = 0
            while peek == "%" { opening += 1; position += 1 }
            let word = readWord()
            var closing = 0
            while peek == "%" { closing += 1; position += 1 }
            guard opening == closing, (1...3).contains(opening), !word.text.isEmpty else { throw failure("A fuzzy match is written %word%, with 1 to 3 %") }
            return clause(.fuzzy, word.text, fuzziness: opening)
        }
        var leadingStar = false
        if character == "*" {
            leadingStar = true
            position += 1
        }
        let word = readWord()
        guard !word.text.isEmpty else { throw failure("“\(peek.map(String.init) ?? "")” can’t start a word") }
        switch (leadingStar, word.trailingStar) {
        case (true, true): return clause(.contains, word.text)
        case (true, false): return clause(.suffix, word.text)
        case (false, true): return clause(.prefix, word.text)
        case (false, false): return .word(word.text, field: field)
        }
    }

    /// A word up to a space or syntax, with escapes taken as the characters they escape, and whether an unescaped
    /// `*` ended it.
    private mutating func readWord() -> (text: String, trailingStar: Bool) {
        var text = ""
        while let character = peek {
            if character == "\\", let escaped = peek(1) {
                text.append(escaped)
                position += 2
                continue
            }
            if character == "*" {
                position += 1
                return (text, true)
            }
            if character.isWhitespace || "()|{}[]\"@:~%=;".contains(character) { break }
            if character == "-" && text.isEmpty { break }
            text.append(character)
            position += 1
        }
        return (text, false)
    }

    /// A field’s name after `@`, with escapes taken as the characters they escape (`@first\ name`).
    private mutating func readFieldName() -> String {
        var name = ""
        while let character = peek {
            if character == "\\", let escaped = peek(1) {
                name.append(escaped)
                position += 2
                continue
            }
            if character.isLetter || character.isNumber || character == "_" || !character.isASCII {
                name.append(character)
                position += 1
            } else {
                break
            }
        }
        return name
    }

    private mutating func readComparison() -> String? {
        for operation in [">=", "<=", "==", "!=", ">", "<"] where matches(operation) {
            position += operation.count
            return operation
        }
        return nil
    }

    private mutating func readToken() -> String {
        var token = ""
        while let character = peek, !character.isWhitespace, character != ")", character != "|" {
            token.append(character)
            position += 1
        }
        return token
    }

    private func matches(_ text: String) -> Bool {
        let target = Array(text)
        guard position + target.count <= characters.count else { return false }
        return zip(characters[position..<(position + target.count)], target).allSatisfy { $0.lowercased() == $1.lowercased() }
    }

    // MARK: Nodes and items

    static func item(_ node: Node) -> RedisQueryBuilderItem {
        switch node {
        case .clause(let clause): return .clause(clause)
        case .group(let group, _): return .group(group)
        case .word(let text, let field):
            return .clause(RedisQueryBuilderClause(field: field, condition: .text(RedisQueryBuilderTextMatch(mode: .words, text: text))))
        }
    }

    static func node(_ item: RedisQueryBuilderItem) -> Node {
        switch item {
        case .clause(let clause): .clause(clause)
        case .group(let group): .group(group, explicit: true)
        }
    }
}

extension RedisQueryBuilderQueryParser.Node {
    /// The group with these nodes as its items.
    func with(_ nodes: [RedisQueryBuilderQueryParser.Node]) -> RedisQueryBuilderQueryParser.Node {
        guard case .group(var group, let explicit) = self else { return self }
        group.items = nodes.map(RedisQueryBuilderQueryParser.item)
        return .group(group, explicit: explicit)
    }
}

// MARK: Keeping IDs

extension RedisQueryBuilder {
    /// Takes the IDs (and vector sources) of `previous`’s items wherever an item here says the same thing.
    mutating func adoptIDs(from previous: RedisQueryBuilder) {
        var clauses: [RedisQueryBuilderClause: [UUID]] = [:]
        var groups: [RedisQueryBuilderGroup: [UUID]] = [:]
        var vectors: [Data: RedisQueryBuilderVectorSource] = [:]
        func collect(_ group: RedisQueryBuilderGroup) {
            groups[group.withZeroIDs(), default: []].append(group.id)
            for item in group.items {
                switch item {
                case .clause(let clause):
                    clauses[clause.withZeroIDs(), default: []].append(clause.id)
                    if case .vectorRange(let range) = clause.condition, let bytes = range.vector.bytes { vectors[bytes] = range.vector.source }
                case .group(let inner): collect(inner)
                }
            }
        }
        collect(previous.root)
        if let search = previous.vectorSearch, let bytes = search.vector.bytes { vectors[bytes] = search.vector.source }
        func adopt(_ group: inout RedisQueryBuilderGroup) {
            for index in group.items.indices {
                switch group.items[index] {
                case .clause(var clause):
                    if case .vectorRange(var range) = clause.condition, let bytes = range.vector.bytes, let source = vectors[bytes] {
                        range.vector.source = source
                        clause.condition = .vectorRange(range)
                    }
                    let key = clause.withZeroIDs()
                    if var ids = clauses[key], !ids.isEmpty {
                        clause.id = ids.removeFirst()
                        clauses[key] = ids
                    }
                    group.items[index] = .clause(clause)
                case .group(var inner):
                    adopt(&inner)
                    let key = inner.withZeroIDs()
                    if var ids = groups[key], !ids.isEmpty {
                        inner.id = ids.removeFirst()
                        groups[key] = ids
                    }
                    group.items[index] = .group(inner)
                }
            }
        }
        adopt(&root)
        root.id = previous.root.id
        if var search = vectorSearch, let bytes = search.vector.bytes, let source = vectors[bytes] {
            search.vector.source = source
            vectorSearch = search
        }
        var steps: [RedisAggregateStep: [UUID]] = [:]
        var reducers: [RedisAggregateReducer: [UUID]] = [:]
        for step in previous.pipeline {
            steps[step.withZeroIDs(), default: []].append(step.id)
            if case .groupBy(let group) = step.operation {
                for reducer in group.reducers { reducers[reducer.withZeroID(), default: []].append(reducer.id) }
            }
        }
        for index in pipeline.indices {
            if case .groupBy(var group) = pipeline[index].operation {
                for position in group.reducers.indices {
                    let key = group.reducers[position].withZeroID()
                    if var ids = reducers[key], !ids.isEmpty {
                        group.reducers[position].id = ids.removeFirst()
                        reducers[key] = ids
                    }
                }
                pipeline[index].operation = .groupBy(group)
            }
            let key = pipeline[index].withZeroIDs()
            if var ids = steps[key], !ids.isEmpty {
                pipeline[index].id = ids.removeFirst()
                steps[key] = ids
            }
        }
    }

    /// The builder with every ID zeroed, for comparing what two builders say.
    func withZeroIDs() -> RedisQueryBuilder {
        var copy = self
        copy.root = root.withZeroIDs()
        copy.pipeline = pipeline.map { $0.withZeroIDs() }
        return copy
    }
}

/// The ID every item gets when IDs are zeroed.
private let zeroID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

extension RedisQueryBuilderClause {
    func withZeroIDs() -> RedisQueryBuilderClause {
        var copy = self
        copy.id = zeroID
        return copy
    }
}

extension RedisQueryBuilderGroup {
    func withZeroIDs() -> RedisQueryBuilderGroup {
        var copy = self
        copy.id = zeroID
        copy.items = items.map { item in
            switch item {
            case .clause(let clause): .clause(clause.withZeroIDs())
            case .group(let group): .group(group.withZeroIDs())
            }
        }
        return copy
    }
}

extension RedisAggregateReducer {
    func withZeroID() -> RedisAggregateReducer {
        var copy = self
        copy.id = zeroID
        return copy
    }
}

extension RedisAggregateStep {
    func withZeroIDs() -> RedisAggregateStep {
        var copy = self
        copy.id = zeroID
        if case .groupBy(var group) = operation {
            group.reducers = group.reducers.map { $0.withZeroID() }
            copy.operation = .groupBy(group)
        }
        return copy
    }
}

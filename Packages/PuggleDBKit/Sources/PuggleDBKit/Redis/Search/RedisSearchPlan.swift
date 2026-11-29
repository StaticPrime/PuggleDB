import Foundation

// MARK: FT.EXPLAIN

/// One step of a query plan, as `FT.EXPLAIN` and `FT.EXPLAINCLI` describe it: an operator with children
/// (intersection, union, not…) or a leaf (a term, a tag, a range…).
public struct RedisSearchPlanNode: Hashable, Sendable, Identifiable {
    /// What a step does.
    public enum Kind: String, Hashable, Sendable {
        /// Documents matching every child.
        case intersect
        /// Documents matching any child.
        case union
        /// Documents not matching the child.
        case not
        /// The child adds to the score but isn’t required.
        case optional
        /// An exact phrase.
        case exact
        /// Values of a TAG field.
        case tag
        /// A range of a NUMERIC field.
        case numeric
        /// A radius around a point.
        case geo
        /// A relation to a shape.
        case geoShape
        /// A vector search (KNN or range).
        case vector
        /// Words starting with a prefix.
        case prefix
        /// Words ending with a suffix.
        case suffix
        /// Words containing a substring.
        case infix
        /// Words within a few edits of a word.
        case fuzzy
        /// Words matching a pattern.
        case wildcard
        /// Documents without the field (`ismissing`).
        case missing
        /// Every document (`*`).
        case all
        /// A word.
        case term
        /// A form of a word the server added (a stem or synonym), written `+word(expanded)`.
        case expandedTerm
        /// Particular documents.
        case ids
        /// A range of words in dictionary order.
        case lexRange
        /// Anything else, as the server wrote it.
        case other
    }

    /// Its position in the tree, counting from the root in reading order.
    public var id: Int
    /// What the step does.
    public var kind: Kind
    /// The step as the server wrote it, without its children: `TAG:@breed {`, `NUMERIC {1.000000 <= @age < 5.000000}`.
    public var text: String
    /// The field it applies to (without the `@`), when it names one.
    public var field: String?
    /// What it matches, when it’s a leaf: the word, tag value, range or pattern.
    public var detail: String?
    /// Attributes written after it (`=> {$weight: 2;}`) and, for a vector search, what the server said about it.
    public var attributes: String?
    /// The steps under it.
    public var children: [RedisSearchPlanNode]

    public init(id: Int, kind: Kind, text: String, field: String? = nil, detail: String? = nil, attributes: String? = nil,
                children: [RedisSearchPlanNode] = []) {
        self.id = id
        self.kind = kind
        self.text = text
        self.field = field
        self.detail = detail
        self.attributes = attributes
        self.children = children
    }

    /// Every step, depth first.
    public var allNodes: [RedisSearchPlanNode] { [self] + children.flatMap(\.allNodes) }
}

/// Reads query plans.
public enum RedisSearchPlan {
    /// The plan in an `FT.EXPLAIN` reply (one string of lines) or an `FT.EXPLAINCLI` reply (a list of lines); nil
    /// when it holds no plan. Several top-level steps (which the server doesn’t send) would come back under an
    /// intersection.
    public static func parse(_ reply: RedisValue) -> RedisSearchPlanNode? {
        let lines: [String]
        if let elements = reply.elements {
            lines = elements.compactMap(\.string).flatMap { $0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }
        } else if let text = reply.string {
            lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        } else {
            return nil
        }
        return parse(lines: lines)
    }

    /// The plan in lines of `FT.EXPLAIN`’s text.
    public static func parse(lines: [String]) -> RedisSearchPlanNode? {
        struct Open {
            var node: RedisSearchPlanNode
        }
        var stack: [Open] = []
        var roots: [RedisSearchPlanNode] = []
        var nextID = 0
        func add(_ node: RedisSearchPlanNode) {
            if stack.isEmpty { roots.append(node) } else { stack[stack.count - 1].node.children.append(node) }
        }
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let balance = line.reduce(0) { $0 + ($1 == "{" ? 1 : $1 == "}" ? -1 : 0) }
            if balance < 0, line.hasPrefix("}") {
                guard var open = stack.popLast() else { continue }
                let rest = line.dropFirst().trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { open.node.attributes = [open.node.attributes, rest].compactMap { $0 }.joined(separator: " ") }
                add(open.node)
            } else if balance > 0, line.hasSuffix("{") {
                let node = makeNode(id: nextID, line: String(line.dropLast()).trimmingCharacters(in: .whitespaces), opening: true, raw: line)
                nextID += 1
                stack.append(Open(node: node))
            } else {
                add(makeNode(id: nextID, line: line, opening: false, raw: line))
                nextID += 1
            }
        }
        while let open = stack.popLast() {
            if stack.isEmpty { roots.append(open.node) } else { stack[stack.count - 1].node.children.append(open.node) }
        }
        guard !roots.isEmpty else { return nil }
        if roots.count == 1 { return roots[0] }
        return RedisSearchPlanNode(id: nextID, kind: .intersect, text: "INTERSECT", children: roots)
    }

    private static func makeNode(id: Int, line: String, opening: Bool, raw: String) -> RedisSearchPlanNode {
        var body = line
        var attributes: String?
        if let arrow = body.range(of: " => ") ?? body.range(of: "=>"), !body.hasPrefix("<") {
            attributes = String(body[arrow.lowerBound...]).trimmingCharacters(in: .whitespaces)
            body = String(body[..<arrow.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        var field: String?
        // "@name:UNION", "@name|story:biscuit", "TAG:@breed", "GEO location:{…}"
        if body.hasPrefix("@"), let colon = body.firstIndex(of: ":") {
            field = String(body[body.index(after: body.startIndex)..<colon])
            body = String(body[body.index(after: colon)...])
        }
        let upper = body.uppercased()
        func word(_ prefix: String) -> Bool { upper.hasPrefix(prefix) }
        var kind: RedisSearchPlanNode.Kind
        var detail: String?
        func braced(_ text: String) -> String? {
            guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else { return nil }
            return String(text[text.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        }
        if body == "<WILDCARD>" || body == "*" {
            kind = .all
        } else if word("INTERSECT") {
            kind = .intersect
        } else if word("UNION") {
            kind = .union
        } else if word("NOT") {
            kind = .not
        } else if word("OPTIONAL") {
            kind = .optional
        } else if word("EXACT") {
            kind = .exact
        } else if word("TAG:") || word("TAG ") {
            kind = .tag
            if let at = body.firstIndex(of: "@") {
                field = String(body[body.index(after: at)...]).trimmingCharacters(in: CharacterSet(charactersIn: " {"))
            }
        } else if word("NUMERIC") {
            kind = .numeric
            detail = braced(body)
            if let detail, let at = detail.firstIndex(of: "@") {
                field = String(detail[detail.index(after: at)...].prefix { !$0.isWhitespace })
            }
        } else if word("GEOSHAPE") {
            kind = .geoShape
            detail = braced(body)
        } else if word("GEO") {
            kind = .geo
            let afterWord = body.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if let colon = afterWord.firstIndex(of: ":") {
                field = String(afterWord[..<colon])
                detail = braced(String(afterWord[colon...]))
            }
        } else if word("VECTOR") {
            kind = .vector
            detail = braced(body)
            if opening { detail = nil }
        } else if word("PREFIX") {
            kind = .prefix
            detail = braced(body)
        } else if word("SUFFIX") {
            kind = .suffix
            detail = braced(body)
        } else if word("INFIX") {
            kind = .infix
            detail = braced(body)
        } else if word("FUZZY") {
            kind = .fuzzy
            detail = braced(body)
        } else if word("WILDCARD") {
            kind = .wildcard
            detail = braced(body)
        } else if word("ISMISSING") {
            kind = .missing
            field = braced(body)
        } else if word("IDS") {
            kind = .ids
            detail = braced(body)
        } else if word("LEXRANGE") {
            kind = .lexRange
            detail = braced(body)
        } else if body.hasPrefix("+"), body.hasSuffix("(expanded)") {
            kind = .expandedTerm
            detail = String(body.dropFirst().dropLast("(expanded)".count))
        } else if body.hasSuffix("(expanded)") {
            kind = .expandedTerm
            detail = String(body.dropLast("(expanded)".count))
        } else if !opening {
            // A word, or a tag value (which can hold spaces).
            kind = .term
            detail = body
        } else {
            kind = .other
        }
        return RedisSearchPlanNode(id: id, kind: kind, text: raw, field: field, detail: detail, attributes: attributes)
    }
}

// MARK: FT.PROFILE

/// A figure in a profile that has no property of its own (“Workers queue time”, “GIL-Time”, “Query type”…).
public struct RedisSearchProfileStatistic: Hashable, Sendable {
    /// The figure’s name, as the server wrote it.
    public var name: String
    /// Its value as sent.
    public var value: String
    /// The value as a number, when it is one.
    public var number: Double?

    public init(name: String, value: String, number: Double? = nil) {
        self.name = name
        self.value = value
        self.number = number
    }
}

/// One iterator or result processor in a profile.
public struct RedisSearchProfileNode: Hashable, Sendable {
    /// “INTERSECT”, “TEXT”, “TAG”, “VECTOR”… for iterators; “Index”, “Scorer”, “Sorter”, “Loader”… for result
    /// processors.
    public var type: String
    /// The word, tag value or range it reads, when it reads one.
    public var term: String?
    /// Time spent, in milliseconds.
    public var time: Double?
    /// How many times it was read (“Counter” before Redis 8; “Number of reading operations” or “Results processed”
    /// since).
    public var counter: Int64?
    /// Which name the counter had.
    public var counterName: String?
    /// How many documents it was expected to match (“Size” before Redis 8; “Estimated number of matches” since).
    public var size: Int64?
    /// Each field a loader read, with its time and count (“Field loads profile”).
    public var fieldLoads: [RedisSearchProfileNode]
    /// Everything else it reported, in order.
    public var details: [RedisSearchProfileStatistic]
    /// The iterators under it.
    public var children: [RedisSearchProfileNode]

    public init(type: String, term: String? = nil, time: Double? = nil, counter: Int64? = nil, counterName: String? = nil, size: Int64? = nil,
                fieldLoads: [RedisSearchProfileNode] = [], details: [RedisSearchProfileStatistic] = [], children: [RedisSearchProfileNode] = []) {
        self.type = type
        self.term = term
        self.time = time
        self.counter = counter
        self.counterName = counterName
        self.size = size
        self.fieldLoads = fieldLoads
        self.details = details
        self.children = children
    }
}

/// What one shard (or the coordinator, or one part of a hybrid search) spent its time on.
public struct RedisSearchProfileShard: Hashable, Sendable {
    /// The shard’s ID in a cluster (“Shard ID”), or a hybrid search’s part (“SEARCH”, “VSIM”); nil otherwise.
    public var name: String?
    /// In milliseconds.
    public var totalTime: Double?
    /// Time spent reading the query, in milliseconds.
    public var parsingTime: Double?
    /// Time spent setting up the result processors, in milliseconds.
    public var pipelineCreationTime: Double?
    /// What the server warned about; empty when it wrote “None”.
    public var warnings: [String]
    /// The tree of index iterators that found the documents.
    public var iterators: RedisSearchProfileNode?
    /// The chain the results passed through, in order (index, scorer, sorter, loader…).
    public var resultProcessors: [RedisSearchProfileNode]
    /// A hybrid search’s parts, each profiled on its own.
    public var parts: [RedisSearchProfileShard]
    /// Everything else it reported (“Workers queue time”, “Total GIL time”, “Coordinator dispatch time [ms]”…).
    public var statistics: [RedisSearchProfileStatistic]

    public init(name: String? = nil, totalTime: Double? = nil, parsingTime: Double? = nil, pipelineCreationTime: Double? = nil, warnings: [String] = [],
                iterators: RedisSearchProfileNode? = nil, resultProcessors: [RedisSearchProfileNode] = [], parts: [RedisSearchProfileShard] = [],
                statistics: [RedisSearchProfileStatistic] = []) {
        self.name = name
        self.totalTime = totalTime
        self.parsingTime = parsingTime
        self.pipelineCreationTime = pipelineCreationTime
        self.warnings = warnings
        self.iterators = iterators
        self.resultProcessors = resultProcessors
        self.parts = parts
        self.statistics = statistics
    }

    /// Whether it says anything at all.
    var isEmpty: Bool {
        name == nil && totalTime == nil && iterators == nil && resultProcessors.isEmpty && parts.isEmpty && statistics.isEmpty
    }
}

/// What `FT.PROFILE` returned: the profiled command’s results, and where each shard spent its time. Reads the format
/// from before Redis 8 (one profile, with a node’s children written after “Child iterators” in RESP2) and the Redis 8
/// format (“Shards” and “Coordinator”), in either protocol.
public struct RedisSearchProfile: Hashable, Sendable {
    /// The profiled command’s results.
    public enum Results: Hashable, Sendable {
        /// A search’s documents.
        case search(RedisSearchResult)
        /// An aggregation’s rows.
        case aggregate(RedisAggregateResult)
        /// A hybrid search’s rows.
        case hybrid(RedisSearchHybridResult)
        /// Results that couldn’t be read.
        case none
    }

    /// What the profiled command returned.
    public var results: Results
    /// One profile per shard (one outside a cluster).
    public var shards: [RedisSearchProfileShard]
    /// The coordinator’s profile, in a cluster or for a hybrid search; nil when it reported nothing.
    public var coordinator: RedisSearchProfileShard?

    public init(results: Results = .none, shards: [RedisSearchProfileShard] = [], coordinator: RedisSearchProfileShard? = nil) {
        self.results = results
        self.shards = shards
        self.coordinator = coordinator
    }

    /// Reads the reply to `command`, an `FT.PROFILE` (which says whether it profiled a search, an aggregation or a
    /// hybrid search, and the search’s options); without the command the kind is worked out from the reply.
    public init(reply: RedisValue, command: RedisCommand? = nil) throws {
        let profiled = command.flatMap { RedisSearchCommandReading.profiledCommand($0.arguments) }
        let kind = profiled?.kind
        let searchCommand = profiled.map { RedisCommand(arguments: $0.arguments) }

        func readResults(_ value: RedisValue) throws -> Results {
            switch kind {
            case "AGGREGATE": return .aggregate(try RedisAggregateResult(reply: value))
            case "HYBRID": return .hybrid(try RedisSearchHybridResult(reply: value))
            case "SEARCH": return .search(try RedisSearchResult(reply: value, command: searchCommand ?? RedisCommand("FT.SEARCH")))
            default: return RedisSearchProfile.guessResults(value)
            }
        }

        if case .map(let mapPairs) = reply {
            let pairs = RedisSearchReplyReading.pairs(.map(mapPairs)) ?? []
            if let profile = RedisSearchReplyReading.exactValue("Profile", in: pairs) {
                // Redis 8: {"Results": …, "Profile": {"Shards": […], "Coordinator": …}}, or a hybrid reply with "Profile" in it.
                if let results = RedisSearchReplyReading.exactValue("Results", in: pairs) {
                    self.results = try readResults(results)
                } else {
                    let rest = mapPairs.filter { $0.key.string != "Profile" }
                    self.results = kind == nil ? .hybrid(try RedisSearchHybridResult(reply: .map(rest))) : try readResults(.map(rest))
                }
                (shards, coordinator) = RedisSearchProfile.readShards(profile)
            } else if let profile = RedisSearchReplyReading.exactValue("profile", in: pairs) {
                // Before Redis 8 (RESP3): the results map with a "profile" entry.
                let rest = mapPairs.filter { $0.key.string != "profile" }
                self.results = try readResults(.map(rest))
                shards = [RedisSearchProfile.readShard(profile)]
                coordinator = nil
            } else {
                throw RedisSearchReplyReading.invalid("Profile")
            }
            return
        }
        guard var elements = reply.elements, !elements.isEmpty else { throw RedisSearchReplyReading.invalid("Profile") }
        if elements.first?.string == "total_results" {
            // A hybrid search (RESP2): its key-value pairs, then the profile.
            let profile = elements.removeLast()
            results = .hybrid(try RedisSearchHybridResult(reply: .array(elements)))
            (shards, coordinator) = RedisSearchProfile.readShards(profile)
            return
        }
        guard elements.count >= 2 else { throw RedisSearchReplyReading.invalid("Profile") }
        results = try readResults(elements[0])
        let profile = elements[1]
        if profile.elements?.first?.string == "Shards" || profile.field("Shards") != nil {
            (shards, coordinator) = RedisSearchProfile.readShards(profile)
        } else {
            shards = [RedisSearchProfile.readShard(profile)]
            coordinator = nil
        }
    }

    /// Guesses what kind of results a profile holds when its command isn’t known.
    private static func guessResults(_ value: RedisValue) -> Results {
        if case .map = value {
            let pairs = RedisSearchReplyReading.pairs(value) ?? []
            let first = RedisSearchReplyReading.value("results", in: pairs)?.elements?.first
            if let first, RedisSearchReplyReading.value("id", in: RedisSearchReplyReading.pairs(first) ?? []) != nil {
                return (try? RedisSearchResult(reply: value, shape: RedisSearchReplyShape())).map(Results.search) ?? .none
            }
            return (try? RedisAggregateResult(reply: value)).map(Results.aggregate) ?? .none
        }
        if let elements = value.elements, elements.count > 1, elements[1].elements != nil {
            return (try? RedisAggregateResult(reply: value)).map(Results.aggregate) ?? .none
        }
        return (try? RedisSearchResult(reply: value, shape: RedisSearchReplyShape())).map(Results.search) ?? .none
    }

    /// Reads Redis 8’s `["Shards", […], "Coordinator", …]` (or its map).
    private static func readShards(_ value: RedisValue) -> ([RedisSearchProfileShard], RedisSearchProfileShard?) {
        let pairs = RedisSearchReplyReading.pairs(value) ?? []
        let shards = (RedisSearchReplyReading.exactValue("Shards", in: pairs)?.elements ?? []).map(readShardOrParts)
        var coordinator: RedisSearchProfileShard?
        if let value = RedisSearchReplyReading.exactValue("Coordinator", in: pairs) {
            let shard = readShard(value)
            coordinator = shard.isEmpty ? nil : shard
        }
        return (shards, coordinator)
    }

    /// A shard, or a hybrid search’s shard of parts (`["SEARCH", {…}, "VSIM", {…}]`).
    private static func readShardOrParts(_ value: RedisValue) -> RedisSearchProfileShard {
        let pairs = RedisSearchReplyReading.pairs(value) ?? []
        let partNames: Set<String> = ["SEARCH", "VSIM"]
        if !pairs.isEmpty, pairs.allSatisfy({ partNames.contains($0.key) }) {
            return RedisSearchProfileShard(parts: pairs.map { pair in
                var part = readShard(pair.value)
                part.name = pair.key
                return part
            })
        }
        return readShard(value)
    }

    /// Reads one profile: a map, a flat key-value list, or the list of `[key, value…]` lists used before Redis 8.
    static func readShard(_ value: RedisValue) -> RedisSearchProfileShard {
        var shard = RedisSearchProfileShard()
        for (key, values) in entries(value) {
            let first = values.first
            switch key {
            case "Shard ID": shard.name = first?.string
            case "Total profile time": shard.totalTime = RedisSearchReplyReading.number(first)
            case "Parsing time": shard.parsingTime = RedisSearchReplyReading.number(first)
            case "Pipeline creation time": shard.pipelineCreationTime = RedisSearchReplyReading.number(first)
            case "Warning":
                shard.warnings = values.flatMap { RedisSearchReplyReading.strings($0) }.filter { $0 != "None" && !$0.isEmpty }
            case "Iterators profile":
                // A node (map or list), or a list holding one node (RESP3 before Redis 8).
                if let node = first {
                    if let elements = node.elements, elements.first?.elements != nil || elements.first?.pairs != nil && isNodeList(node) {
                        shard.iterators = elements.first.map(readNode)
                    } else {
                        shard.iterators = readNode(node)
                    }
                }
            case "Result processors profile":
                let processors = values.count == 1 && isNodeList(values[0]) ? (values[0].elements ?? []) : values
                shard.resultProcessors = processors.map(readNode)
            default:
                if let first {
                    shard.statistics.append(RedisSearchProfileStatistic(name: key, value: RedisSearchReplyReading.display(first),
                                                                        number: RedisSearchReplyReading.number(first)))
                }
            }
        }
        return shard
    }

    /// Whether a value is a list of nodes (each itself a list or map) rather than one node.
    private static func isNodeList(_ value: RedisValue) -> Bool {
        guard let elements = value.elements, let first = elements.first else { return false }
        if case .map = first { return true }
        return first.elements != nil
    }

    /// The entries of a profile: each key with the values that follow it. Maps and flat lists give one value per
    /// key; the format before Redis 8 gives `[key, value…]` lists, where a key can have none (“Warning”) or many
    /// (“Result processors profile”).
    private static func entries(_ value: RedisValue) -> [(String, [RedisValue])] {
        if case .map(let pairs) = value {
            return pairs.compactMap { pair in pair.key.string.map { ($0, [pair.value]) } }
        }
        guard let elements = value.elements else { return [] }
        if elements.allSatisfy({ $0.elements?.first?.string != nil }) && elements.first?.string == nil {
            return elements.compactMap { element in
                guard let list = element.elements, let key = list.first?.string else { return nil }
                return (key, Array(list.dropFirst()))
            }
        }
        var result: [(String, [RedisValue])] = []
        var index = 0
        while index < elements.count {
            guard let key = elements[index].string else { index += 1; continue }
            result.append((key, index + 1 < elements.count ? [elements[index + 1]] : []))
            index += 2
        }
        return result
    }

    /// Reads one iterator or result processor. Before Redis 8 (RESP2), a node’s children follow “Child iterators”
    /// (or “Child iterator”) one after another; since, they come as one list.
    static func readNode(_ value: RedisValue) -> RedisSearchProfileNode {
        var node = RedisSearchProfileNode(type: "")
        var pairs: [(String, RedisValue)] = []
        var children: [RedisValue] = []
        if case .map(let mapPairs) = value {
            pairs = mapPairs.compactMap { pair in pair.key.string.map { ($0, pair.value) } }
        } else if let elements = value.elements {
            var index = 0
            while index < elements.count {
                guard let key = elements[index].string else { index += 1; continue }
                if key == "Child iterators" || key == "Child iterator" {
                    index += 1
                    if index < elements.count, isNodeList(elements[index]) {
                        children += elements[index].elements ?? []
                        index += 1
                    }
                    while index < elements.count, elements[index].elements != nil, !isNodeList(elements[index]) || elements[index].elements?.first?.string != nil {
                        children.append(elements[index])
                        index += 1
                    }
                    continue
                }
                if index + 1 < elements.count { pairs.append((key, elements[index + 1])) }
                index += 2
            }
        }
        for (key, value) in pairs {
            switch key {
            case "Type": node.type = value.string ?? ""
            case "Term": node.term = value.string
            case "Time": node.time = RedisSearchReplyReading.number(value)
            case "Counter", "Number of reading operations", "Results processed":
                node.counter = RedisSearchReplyReading.integer(value)
                node.counterName = key
            case "Size", "Estimated number of matches": node.size = RedisSearchReplyReading.integer(value)
            case "Child iterators", "Child iterator":
                if isNodeList(value) { children += value.elements ?? [] } else { children.append(value) }
            case "Field loads profile":
                node.fieldLoads = (value.elements ?? []).map { load in
                    var loadNode = readNode(load)
                    let loadPairs = RedisSearchReplyReading.pairs(load) ?? []
                    loadNode.type = "Field"
                    loadNode.term = RedisSearchReplyReading.value("Field", in: loadPairs)?.string
                    loadNode.details.removeAll { $0.name == "Field" }
                    return loadNode
                }
            default:
                node.details.append(RedisSearchProfileStatistic(name: key, value: RedisSearchReplyReading.display(value), number: RedisSearchReplyReading.number(value)))
            }
        }
        node.children = children.map(readNode)
        return node
    }
}

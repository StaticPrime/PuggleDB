import Foundation

// MARK: Command docs

/// What the server says about one command: its documentation from `COMMAND DOCS` (Redis 7.0 and later: summary,
/// version, group, complexity, history, deprecation and argument tree), and its traits from `COMMAND` (arity, flags,
/// ACL categories, key positions, tips). On older servers the documentation comes from PuggleDB’s own grammar for
/// common commands, or there is none.
public struct RedisCommandDoc: Hashable, Sendable, Codable, Identifiable {
    /// Where the documentation came from.
    public enum Source: String, Hashable, Sendable, Codable {
        /// The server’s `COMMAND DOCS`.
        case server
        /// PuggleDB’s own grammar, for servers before Redis 7.0.
        case builtIn
        /// Nothing but the command’s traits from `COMMAND`.
        case none
    }

    /// One entry of a command’s history: the version and what changed.
    public struct Change: Hashable, Sendable, Codable {
        public var version: String
        public var text: String

        public init(version: String, text: String) {
            self.version = version
            self.text = text
        }
    }

    /// The command’s full name in capitals: `SET`, `CLIENT LIST`, `FT.SEARCH`.
    public var name: String
    /// The container command, for a subcommand (`CLIENT` for `CLIENT LIST`).
    public var container: String?
    public var summary: String
    /// The version that added it (“2.6.0”).
    public var since: String?
    public var group: RedisCommandGroup
    /// The module it belongs to, as the server names it (“search”, “ReJSON”, “timeseries”, “bf”, “vectorset”).
    public var module: String?
    /// Its time complexity, as the server writes it (“O(1)”, or a sentence).
    public var complexity: String?
    public var history: [Change]
    /// The server’s documentation flags: “deprecated”, “syscmd”.
    public var docFlags: [String]
    public var deprecatedSince: String?
    /// What to use instead, when it’s deprecated (the server writes it with backquotes: “`GEOSEARCH`”).
    public var replacedBy: String?
    public var arguments: [RedisCommandArgument]
    /// The full names of its subcommands, for a container command.
    public var subcommands: [String]
    public var source: Source

    // From COMMAND:

    /// Its arity: the number of arguments counting the name, negative when that’s a minimum.
    public var arity: Int?
    /// The server’s flags: “write”, “readonly”, “denyoom”, “admin”, “noscript”, “blocking”, “fast”, “movablekeys”…
    public var flags: [String]
    /// Its ACL categories, without the `@`: “read”, “string”, “fast”, “dangerous”…
    public var aclCategories: [String]
    /// The first and last argument positions that hold keys, and the step between them (0, 0, 0 for none; a
    /// negative last position counts from the end).
    public var firstKey: Int
    public var lastKey: Int
    public var keyStep: Int
    /// The server’s tips (“request_policy:all_shards”, “nondeterministic_output”…).
    public var tips: [String]
    /// Where its keys are, in Redis 7’s key specifications.
    public var keySpecs: [KeySpec]

    public init(name: String, container: String? = nil, summary: String = "", since: String? = nil, group: RedisCommandGroup = .other,
                module: String? = nil, complexity: String? = nil, history: [Change] = [], docFlags: [String] = [], deprecatedSince: String? = nil,
                replacedBy: String? = nil, arguments: [RedisCommandArgument] = [], subcommands: [String] = [], source: Source = .none,
                arity: Int? = nil, flags: [String] = [], aclCategories: [String] = [], firstKey: Int = 0, lastKey: Int = 0, keyStep: Int = 0,
                tips: [String] = [], keySpecs: [KeySpec] = []) {
        self.name = name
        self.container = container
        self.summary = summary
        self.since = since
        self.group = group
        self.module = module
        self.complexity = complexity
        self.history = history
        self.docFlags = docFlags
        self.deprecatedSince = deprecatedSince
        self.replacedBy = replacedBy
        self.arguments = arguments
        self.subcommands = subcommands
        self.source = source
        self.arity = arity
        self.flags = flags
        self.aclCategories = aclCategories
        self.firstKey = firstKey
        self.lastKey = lastKey
        self.keyStep = keyStep
        self.tips = tips
        self.keySpecs = keySpecs
    }

    public var id: String { name }

    public var isDeprecated: Bool { docFlags.contains("deprecated") || deprecatedSince != nil }

    /// A command the server keeps for itself (replication, cluster bus) or a module’s internal command (its name
    /// starts with `_` after the prefix, or the module documents it without a summary), which the Command Helper
    /// leaves out of its lists.
    public var isInternal: Bool {
        if docFlags.contains("syscmd") || name.hasPrefix("_") { return true }
        if module != nil, source == .server, summary.isEmpty, subcommands.isEmpty { return true }
        if let dot = name.firstIndex(of: "."), name[name.index(after: dot)...].hasPrefix("_"), name != "FT._LIST" { return true }
        return false
    }

    /// Whether its documentation describes its arguments (from the server or PuggleDB’s grammar).
    public var hasArguments: Bool { source != .none }

    /// The server says it writes.
    public var isWrite: Bool { flags.contains("write") }
    /// The server says it may block the connection.
    public var isBlocking: Bool { flags.contains("blocking") }

    /// The words that name it: `["CLIENT", "LIST"]`.
    public var nameWords: [String] { name.split(separator: " ").map(String.init) }

    /// Its syntax without the name: `key value [NX | XX] [GET] …`; empty for a command without arguments.
    public var argumentSyntax: String {
        arguments.map(\.syntax).joined(separator: " ")
    }

    /// Its syntax: `SET key value [NX | XX] [GET] [EX seconds | PX milliseconds | …]`.
    public var syntax: String {
        arguments.isEmpty ? name : name + " " + argumentSyntax
    }

    /// The argument positions (from 1, the name being 0) that hold keys, for a command as typed: from the key
    /// specifications when there are any, else from the first and last key positions and their step.
    public func keyPositions(in command: RedisCommand) -> [Int] {
        let count = command.arguments.count
        let words = command.arguments.map { String(decoding: $0, as: UTF8.self) }
        // A subcommand’s positions count from the container’s name.
        if !keySpecs.isEmpty {
            var positions: [Int] = []
            for spec in keySpecs {
                positions += spec.positions(in: words)
            }
            return Array(Set(positions)).filter { $0 > 0 && $0 < count }.sorted()
        }
        guard firstKey > 0 else { return [] }
        let last = lastKey < 0 ? count + lastKey : lastKey
        let step = max(keyStep, 1)
        return Array(stride(from: firstKey, through: min(last, count - 1), by: step))
    }

    // MARK: Templates

    /// Text to insert for a command, with placeholders to fill in: `SET key value`, the `key` and `value` placeholders
    /// selectable in turn. Optional arguments are left out, or, with `includingOptional`, each written as its syntax in
    /// brackets as a placeholder of its own (to keep or delete).
    public struct Template: Hashable, Sendable {
        public struct Placeholder: Hashable, Sendable {
            /// Its UTF-16 range in `text`.
            public var range: NSRange
            /// The argument it stands for.
            public var name: String
            /// The words that may go there, for a choice (`LEFT`, `RIGHT`).
            public var choices: [String]
            public var isOptional: Bool

            public init(range: NSRange, name: String, choices: [String] = [], isOptional: Bool = false) {
                self.range = range
                self.name = name
                self.choices = choices
                self.isOptional = isOptional
            }
        }

        public var text: String
        public var placeholders: [Placeholder]
    }

    public func template(includingOptional: Bool = false) -> Template {
        var builder = RedisCommandDocTemplateBuilder(text: name)
        for argument in arguments {
            if argument.isOptional {
                guard includingOptional else { continue }
                builder.append(" ")
                builder.placeholder(argument.syntax.hasPrefix("[") ? argument.syntax : "[" + argument.syntax + "]", name: argument.name, isOptional: true)
            } else {
                builder.append(" ")
                builder.add(argument, includingOptional: includingOptional)
            }
        }
        return Template(text: builder.text, placeholders: builder.placeholders)
    }
}

/// Writes a template’s text, keeping track of its placeholders.
struct RedisCommandDocTemplateBuilder {
    var text: String
    var placeholders: [RedisCommandDoc.Template.Placeholder] = []

    mutating func append(_ literal: String) {
        text += literal
    }

    mutating func placeholder(_ shown: String, name: String, choices: [String] = [], isOptional: Bool = false) {
        let location = text.utf16.count
        text += shown
        placeholders.append(.init(range: NSRange(location: location, length: shown.utf16.count), name: name, choices: choices, isOptional: isOptional))
    }

    mutating func add(_ argument: RedisCommandArgument, includingOptional: Bool) {
        if let token = argument.token, argument.kind != .pureToken {
            append(token + " ")
        }
        switch argument.kind {
        case .pureToken:
            append(argument.token ?? argument.name.uppercased())
        case .oneOf:
            let choices = argument.arguments.map(\.syntax)
            placeholder(choices.first ?? argument.placeholderText, name: argument.name, choices: choices)
        case .block:
            var first = true
            for child in argument.arguments {
                if child.isOptional {
                    guard includingOptional else { continue }
                    if !first { append(" ") }
                    placeholder("[" + child.syntax + "]", name: child.name, isOptional: true)
                } else {
                    if !first { append(" ") }
                    add(child, includingOptional: includingOptional)
                }
                first = false
            }
        default:
            placeholder(argument.placeholderText, name: argument.name)
        }
    }
}

extension RedisCommandDoc {
    /// Where a command’s keys are: where to start looking, then how to find them from there (Redis 7’s key
    /// specifications, as `COMMAND` lists them).
    public struct KeySpec: Hashable, Sendable, Codable {
        public enum BeginSearch: Hashable, Sendable, Codable {
            /// At a fixed argument position.
            case index(Int)
            /// After a keyword, searched from a position (negative counts from the end).
            case keyword(String, startFrom: Int)
            case unknown
        }

        public enum FindKeys: Hashable, Sendable, Codable {
            /// Keys run to `lastKey` (relative to the start; -1 means the last argument), every `step` arguments; a
            /// `limit` above 1 takes only that fraction of the remaining arguments.
            case range(lastKey: Int, step: Int, limit: Int)
            /// The argument at `index` counts the keys, which start at `firstKey`, every `step` arguments.
            case keyCount(index: Int, firstKey: Int, step: Int)
            case unknown
        }

        /// The server’s flags for these keys: “RW”, “RO”, “OW”, “RM”, “access”, “update”, “insert”, “delete”…
        public var flags: [String]
        public var notes: String?
        public var beginSearch: BeginSearch
        public var findKeys: FindKeys

        public init(flags: [String] = [], notes: String? = nil, beginSearch: BeginSearch, findKeys: FindKeys) {
            self.flags = flags
            self.notes = notes
            self.beginSearch = beginSearch
            self.findKeys = findKeys
        }

        /// The key positions this specification finds in a command’s words (the name at 0).
        func positions(in words: [String]) -> [Int] {
            let count = words.count
            let start: Int
            switch beginSearch {
            case .index(let index):
                start = index
            case .keyword(let keyword, let startFrom):
                var found: Int?
                if startFrom >= 0 {
                    var index = max(startFrom, 1)
                    while index < count {
                        if words[index].caseInsensitiveCompare(keyword) == .orderedSame { found = index; break }
                        index += 1
                    }
                } else {
                    var index = count + startFrom
                    while index > 0 {
                        if words[index].caseInsensitiveCompare(keyword) == .orderedSame { found = index; break }
                        index -= 1
                    }
                }
                guard let found else { return [] }
                start = found + 1
            case .unknown:
                return []
            }
            guard start > 0, start < count else { return [] }
            switch findKeys {
            case .range(let lastKey, let step, let limit):
                let step = max(step, 1)
                var last: Int
                if lastKey >= 0 {
                    last = start + lastKey
                } else if lastKey == -1, limit > 1 {
                    last = start + (count - start) / limit - 1
                } else {
                    last = count + lastKey
                }
                last = min(last, count - 1)
                guard last >= start else { return [] }
                return Array(stride(from: start, through: last, by: step))
            case .keyCount(let index, let firstKey, let step):
                let countPosition = start + index
                guard countPosition < count, let keys = Int(words[countPosition]), keys > 0 else { return [] }
                let first = start + firstKey
                let step = max(step, 1)
                return (0..<keys).map { first + $0 * step }.filter { $0 < count }
            case .unknown:
                return []
            }
        }
    }
}

// MARK: Arguments

/// One argument in a command’s documentation, and the arguments inside it for a choice or a block.
public struct RedisCommandArgument: Hashable, Sendable, Codable {
    /// What an argument holds.
    public enum Kind: String, Hashable, Sendable, Codable {
        case string
        case integer
        case double
        case key
        case pattern
        case unixTime = "unix-time"
        /// A keyword on its own (`NX`).
        case pureToken = "pure-token"
        /// One of its arguments.
        case oneOf = "oneof"
        /// Its arguments in order.
        case block
        /// A kind this version of PuggleDB doesn’t know.
        case other
    }

    /// The argument’s name in the documentation (“key”, “condition”, “count-block”).
    public var name: String
    public var kind: Kind
    /// The kind as the server wrote it.
    public var typeName: String
    /// The keyword written before it (`EX` for `EX seconds`), or the keyword itself for a pure token.
    public var token: String?
    /// The name shown in syntax, when it differs from `name`.
    public var displayText: String?
    public var isOptional: Bool
    /// It may be given more than once (`key [key ...]`).
    public var isMultiple: Bool
    /// When given more than once, its keyword is written each time (`GET pattern [GET pattern ...]`).
    public var repeatsToken: Bool
    public var since: String?
    public var deprecatedSince: String?
    /// A sentence about it, when the server has one (module commands often do).
    public var summary: String?
    /// The key specification it’s covered by, for a key.
    public var keySpecIndex: Int?
    /// The arguments inside a choice or a block.
    public var arguments: [RedisCommandArgument]

    public init(name: String, kind: Kind, typeName: String? = nil, token: String? = nil, displayText: String? = nil, isOptional: Bool = false,
                isMultiple: Bool = false, repeatsToken: Bool = false, since: String? = nil, deprecatedSince: String? = nil, summary: String? = nil,
                keySpecIndex: Int? = nil, arguments: [RedisCommandArgument] = []) {
        self.name = name
        self.kind = kind
        self.typeName = typeName ?? kind.rawValue
        self.token = token
        self.displayText = displayText
        self.isOptional = isOptional
        self.isMultiple = isMultiple
        self.repeatsToken = repeatsToken
        self.since = since
        self.deprecatedSince = deprecatedSince
        self.summary = summary
        self.keySpecIndex = keySpecIndex
        self.arguments = arguments
    }

    /// The name a value is shown by: its display text, else its name.
    public var placeholderText: String { displayText ?? name }

    /// Whether it holds a value someone types (not a keyword, a choice or a block).
    public var isValue: Bool {
        switch kind {
        case .pureToken, .oneOf, .block: false
        default: true
        }
    }

    /// Its syntax, as the Command Helper shows it: `[EX seconds | PX milliseconds]`, `key [key ...]`,
    /// `[TYPE <NORMAL | MASTER>]`, `GET pattern [GET pattern ...]`.
    public var syntax: String {
        var text = core
        if isMultiple {
            if repeatsToken || token == nil || kind == .pureToken {
                text = text + " [" + text + " ...]"
            } else if let token {
                let value = body
                text = token + " " + value + " [" + value + " ...]"
            }
        }
        return isOptional ? "[" + text + "]" : text
    }

    /// The argument written once, with its keyword.
    private var core: String {
        switch kind {
        case .pureToken:
            return token ?? name.uppercased()
        default:
            if let token { return token + " " + body }
            return body
        }
    }

    /// The argument written once, without its keyword.
    private var body: String {
        switch kind {
        case .pureToken:
            return token ?? name.uppercased()
        case .oneOf:
            let choices = arguments.map(\.syntax).joined(separator: " | ")
            return token != nil || !isOptional ? "<" + choices + ">" : choices
        case .block:
            return arguments.map(\.syntax).joined(separator: " ")
        default:
            return placeholderText
        }
    }
}

// MARK: Groups

/// A group of commands, for the Command Helper’s filter: Redis’s own groups (“String”, “Sorted Set”, “Pub/Sub”…) and
/// one per module or data type a module adds (“Search”, “JSON”, “Time Series”, “Bloom Filter”, “Vector Set”…).
public struct RedisCommandGroup: Hashable, Sendable, Codable, Identifiable, Comparable {
    /// A stable identifier: the server’s group name for Redis’s own groups (“sorted-set”), or a module group’s name
    /// (“search”, “json”, “timeseries”, “bloom”…).
    public var id: String
    public var displayName: String
    /// Whether a module adds it.
    public var isModule: Bool

    public init(id: String, displayName: String, isModule: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.isModule = isModule
    }

    /// Redis’s own groups first, in alphabetical order, then the modules’.
    public static func < (lhs: RedisCommandGroup, rhs: RedisCommandGroup) -> Bool {
        if lhs.isModule != rhs.isModule { return !lhs.isModule }
        return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
    }

    /// Commands PuggleDB can’t place.
    public static let other = RedisCommandGroup(id: "other", displayName: "Other")

    /// One of Redis’s own groups, as `COMMAND DOCS` names it (“generic”, “sorted-set”).
    public static func builtIn(_ name: String) -> RedisCommandGroup {
        let names: [String: String] = [
            "array": "Array", "bitmap": "Bitmap", "cluster": "Cluster", "connection": "Connection", "generic": "Keys", "geo": "Geospatial",
            "hash": "Hash", "hyperloglog": "HyperLogLog", "list": "List", "pubsub": "Pub/Sub", "scripting": "Scripting", "sentinel": "Sentinel",
            "server": "Server", "set": "Set", "sorted-set": "Sorted Set", "stream": "Stream", "string": "String", "transactions": "Transactions",
        ]
        let display = names[name] ?? name.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
        return RedisCommandGroup(id: name, displayName: display)
    }

    /// The group for a module’s command, from the module’s name and the command’s prefix: the probabilistic module’s
    /// commands go to a group per type, and Search’s suggestion commands to their own.
    public static func module(_ module: String?, command name: String) -> RedisCommandGroup? {
        let upper = name.uppercased()
        let prefix = upper.firstIndex(of: ".").map { String(upper[..<$0]) } ?? ""
        switch prefix {
        case "FT", "_FT", "SEARCH":
            return upper.hasPrefix("FT.SUG") ? RedisCommandGroup(id: "suggestion", displayName: "Suggestions", isModule: true)
                : RedisCommandGroup(id: "search", displayName: "Search", isModule: true)
        case "JSON": return RedisCommandGroup(id: "json", displayName: "JSON", isModule: true)
        case "TS", "TIMESERIES": return RedisCommandGroup(id: "timeseries", displayName: "Time Series", isModule: true)
        case "BF": return RedisCommandGroup(id: "bloom", displayName: "Bloom Filter", isModule: true)
        case "CF": return RedisCommandGroup(id: "cuckoo", displayName: "Cuckoo Filter", isModule: true)
        case "CMS": return RedisCommandGroup(id: "cms", displayName: "Count-Min Sketch", isModule: true)
        case "TOPK": return RedisCommandGroup(id: "topk", displayName: "Top-K", isModule: true)
        case "TDIGEST": return RedisCommandGroup(id: "tdigest", displayName: "T-Digest", isModule: true)
        case "GRAPH": return RedisCommandGroup(id: "graph", displayName: "Graph", isModule: true)
        case "RG": return RedisCommandGroup(id: "gears", displayName: "Gears", isModule: true)
        default: break
        }
        guard let module, !module.isEmpty else { return nil }
        switch module.lowercased() {
        case "vectorset": return RedisCommandGroup(id: "vectorset", displayName: "Vector Set", isModule: true)
        case "search", "ft", "searchlight": return RedisCommandGroup(id: "search", displayName: "Search", isModule: true)
        case "rejson", "json": return RedisCommandGroup(id: "json", displayName: "JSON", isModule: true)
        case "timeseries": return RedisCommandGroup(id: "timeseries", displayName: "Time Series", isModule: true)
        default: return RedisCommandGroup(id: "module:" + module.lowercased(), displayName: module, isModule: true)
        }
    }

    /// The group an ACL category points to, for commands without documentation (Redis 6).
    static func fromACLCategories(_ categories: [String]) -> RedisCommandGroup? {
        let map: [String: String] = [
            "string": "string", "hash": "hash", "list": "list", "set": "set", "sortedset": "sorted-set", "stream": "stream", "bitmap": "bitmap",
            "hyperloglog": "hyperloglog", "geo": "geo", "pubsub": "pubsub", "transaction": "transactions", "scripting": "scripting",
            "connection": "connection", "keyspace": "generic",
        ]
        for category in categories {
            if let name = map[category] { return .builtIn(name) }
        }
        for category in categories {
            switch category {
            case "search": return RedisCommandGroup(id: "search", displayName: "Search", isModule: true)
            case "json": return RedisCommandGroup(id: "json", displayName: "JSON", isModule: true)
            case "timeseries": return RedisCommandGroup(id: "timeseries", displayName: "Time Series", isModule: true)
            case "bloom": return RedisCommandGroup(id: "bloom", displayName: "Bloom Filter", isModule: true)
            case "cuckoo": return RedisCommandGroup(id: "cuckoo", displayName: "Cuckoo Filter", isModule: true)
            case "cms": return RedisCommandGroup(id: "cms", displayName: "Count-Min Sketch", isModule: true)
            case "topk": return RedisCommandGroup(id: "topk", displayName: "Top-K", isModule: true)
            case "tdigest": return RedisCommandGroup(id: "tdigest", displayName: "T-Digest", isModule: true)
            default: continue
            }
        }
        if categories.contains("admin") || categories.contains("dangerous") { return .builtIn("server") }
        return nil
    }
}

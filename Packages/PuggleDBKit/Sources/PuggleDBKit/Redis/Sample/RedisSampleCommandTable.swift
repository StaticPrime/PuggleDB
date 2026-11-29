import Foundation

/// Runs one command on the sample server, under its lock.
typealias RedisSampleHandler = @Sendable (RedisSampleServer, RedisSampleCall) -> RedisValue

/// One command the sample server knows: what `COMMAND INFO` and `COMMAND DOCS` say about it, and its handler.
/// Container commands (`CLIENT`, `CONFIG`…) have subcommands instead of a handler.
struct RedisSampleCommandSpec: Sendable {
    /// "get", or "client|list" for a subcommand.
    let name: String
    /// The number of arguments counting the name (and the subcommand), negative for "at least".
    let arity: Int
    let flags: [String]
    /// The first key's position, the last key's (negative counts from the end), and the step between keys.
    let firstKey: Int
    let lastKey: Int
    let keyStep: Int
    /// `COMMAND DOCS`'s group: "string", "generic", "server", "module"…
    let group: String
    let since: String
    let complexity: String
    /// The summary `COMMAND DOCS` gives, in PuggleSoft's own words.
    let summary: String
    /// The arguments, in the mini-language `RedisSampleDocsSyntax` reads.
    let syntax: String
    let extraCategories: [String]
    /// The module the command comes from ("ReJSON"), nil for Redis's own.
    let module: String?
    let handler: RedisSampleHandler?
    var subcommands: [String: RedisSampleCommandSpec]

    /// A spec from the table's compact form: flags and extra categories separated by spaces, subcommands named `container|sub`.
    init(_ name: String, _ arity: Int, _ flags: String, keys: (Int, Int, Int) = (0, 0, 0), group: String, since: String, _ complexity: String,
         _ summary: String, syntax: String = "", categories: String = "", module: String? = nil, subcommands: [RedisSampleCommandSpec] = [],
         handler: RedisSampleHandler? = nil) {
        self.name = name
        self.arity = arity
        self.flags = flags.split(separator: " ").map(String.init)
        firstKey = keys.0
        lastKey = keys.1
        keyStep = keys.2
        self.group = group
        self.since = since
        self.complexity = complexity
        self.summary = summary
        self.syntax = syntax
        extraCategories = categories.split(separator: " ").map(String.init)
        self.module = module
        self.handler = handler
        var table: [String: RedisSampleCommandSpec] = [:]
        for subcommand in subcommands { table[subcommand.name] = subcommand }
        self.subcommands = table
    }

    var isWrite: Bool { flags.contains("write") }

    /// The subcommand's own name ("list" for "client|list").
    var shortName: String { name.split(separator: "|").last.map(String.init) ?? name }

    /// Why a command line doesn't fit the spec.
    struct Refusal: Error {
        let reply: RedisValue
    }

    /// The spec that runs a command line: the subcommand's for a container, after checking the argument count.
    func resolve(_ arguments: [Data]) -> Result<RedisSampleCommandSpec, Refusal> {
        if !subcommands.isEmpty, arguments.count < 2, handler != nil {
            return .success(self)
        }
        if !subcommands.isEmpty {
            guard arguments.count >= 2 else { return .failure(Refusal(reply: RedisSampleError.wrongArity(name))) }
            let subcommand = RedisSampleText.string(arguments[1]).lowercased()
            guard let found = subcommands[name + "|" + subcommand] else {
                return .failure(Refusal(reply: RedisSampleError.unknownSubcommand(arguments[1], of: name)))
            }
            return found.resolve(arguments)
        }
        if (arity > 0 && arguments.count != arity) || (arity < 0 && arguments.count < -arity) {
            return .failure(Refusal(reply: RedisSampleError.wrongArity(name)))
        }
        return .success(self)
    }

    /// The ACL categories, in Redis's order.
    var categories: [String] {
        var set = Set(extraCategories)
        switch group {
        case "generic": set.insert("@keyspace")
        case "string": set.insert("@string")
        case "hash": set.insert("@hash")
        case "list": set.insert("@list")
        case "set": set.insert("@set")
        case "sorted_set": set.insert("@sortedset")
        case "stream": set.insert("@stream")
        case "pubsub": set.insert("@pubsub")
        case "connection": set.insert("@connection")
        case "transactions": set.insert("@transaction")
        default: break
        }
        if module == "ReJSON" { set.insert("@json") }
        if flags.contains("write") { set.insert("@write") } else if flags.contains("readonly") { set.insert("@read") }
        if flags.contains("admin") {
            set.insert("@admin")
            set.insert("@dangerous")
        }
        if flags.contains("fast") { set.insert("@fast") } else if module == nil { set.insert("@slow") }
        if flags.contains("pubsub") { set.insert("@pubsub") }
        let order = ["@keyspace", "@read", "@write", "@set", "@sortedset", "@list", "@hash", "@string", "@bitmap", "@hyperloglog", "@geo",
                     "@stream", "@pubsub", "@admin", "@fast", "@slow", "@blocking", "@dangerous", "@connection", "@transaction",
                     "@scripting", "@json"]
        return order.filter { set.contains($0) }
    }
}

/// The table of commands the sample server runs (filled in `RedisSampleCommandTable+Entries`).
enum RedisSampleCommandTable {
    /// Every top-level command by lowercase name.
    static let commands: [String: RedisSampleCommandSpec] = {
        var table: [String: RedisSampleCommandSpec] = [:]
        for spec in entries { table[spec.name] = spec }
        return table
    }()

    /// Commands a RESP2 client may send while it's subscribed.
    static let allowedWhileSubscribed: Set<String> = ["subscribe", "psubscribe", "ssubscribe", "unsubscribe", "punsubscribe", "sunsubscribe",
                                                      "ping", "quit", "reset"]

    /// Commands that act on a transaction instead of joining it.
    static let transactionControl: Set<String> = ["exec", "discard", "multi", "watch", "quit", "reset"]

    /// Commands whose handler returns one reply per channel, as an array.
    static let multipleReplies: Set<String> = ["subscribe", "psubscribe", "ssubscribe", "unsubscribe", "punsubscribe", "sunsubscribe"]

    /// The flags `COMMAND INFO` reports for a command line (its subcommand's, for a container), nil when the server
    /// doesn't know the command. A read-only session decides with them, as PuggleDB's client does with a real
    /// server's (`RedisCommandSafety.isWrite(_:serverFlags:)`).
    static func flags(for command: RedisCommand) -> Set<String>? {
        guard let first = command.arguments.first, let spec = commands[RedisSampleText.string(first).lowercased()] else { return nil }
        if !spec.subcommands.isEmpty, command.arguments.count > 1 {
            let full = spec.name + "|" + RedisSampleText.string(command.arguments[1]).lowercased()
            return spec.subcommands[full].map { Set($0.flags) }
        }
        return Set(spec.flags)
    }

    /// Whether a read-only connection refuses a command: PuggleDB's fixed rules first, then the sample server's flags,
    /// then PuggleDB's own list for commands the server doesn't know.
    static func changesData(_ command: RedisCommand) -> Bool {
        RedisCommandSafety.isWrite(command, serverFlags: flags(for: command))
    }
}

// MARK: - Docs syntax

/// One argument as `COMMAND DOCS` describes it.
struct RedisSampleDocArgument: Sendable {
    var name: String
    /// "key", "string", "integer", "double", "pattern", "unix-time", "pure-token", "oneof" or "block".
    var type: String
    var token: String?
    var isOptional = false
    var isMultiple = false
    var keySpecIndex: Int?
    var arguments: [RedisSampleDocArgument] = []
}

/// Reads the argument mini-language the command table is written in:
///
/// - a lowercase word is an argument (`key`, `value`); `name:type` gives its type, otherwise it's guessed from the name;
/// - an uppercase word (or a symbol) is a token: alone it's a pure token (`NX`), before an argument or a group it's
///   that argument's token (`EX seconds`, `FIELDS (numfields field...)`); `name=TOKEN` names a pure token;
/// - `[ … ]` is optional and `( … )` a required group: alternatives separated by `|` make a one-of, several arguments
///   a block; `#name` first inside names the group;
/// - `...` after an argument or group means it repeats.
enum RedisSampleDocsSyntax {
    private indirect enum Node {
        case word(String, multiple: Bool)
        case group(optional: Bool, name: String?, alternatives: [[Node]], multiple: Bool)
    }

    private static let integerNames: Set<String> = [
        "seconds", "milliseconds", "count", "numkeys", "numfields", "index", "offset", "start", "end", "stop", "db", "destination-db",
        "cursor", "timeout", "limit", "min-idle-time", "pivot-index", "rank", "len", "maxlen", "entries-read", "retrycount", "unix-time-ms",
        "numerator",
    ]

    /// The argument tree `COMMAND DOCS` gives for a syntax line.
    static func arguments(_ syntax: String) -> [RedisSampleDocArgument] {
        var tokens = tokenize(syntax)
        var position = 0
        let nodes = sequence(&tokens, &position, until: [])
        var keyIndex = 0
        return convert(nodes.first ?? [], keyIndex: &keyIndex)
    }

    /// Splits a syntax line into words, brackets, bars and `...`.
    private static func tokenize(_ syntax: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty {
                if current.hasSuffix("..."), current.count > 3 {
                    tokens.append(String(current.dropLast(3)))
                    tokens.append("...")
                } else {
                    tokens.append(current)
                }
                current = ""
            }
        }
        for character in syntax {
            switch character {
            case " ": flush()
            case "[", "]", "(", ")", "|":
                flush()
                tokens.append(String(character))
            default: current.append(character)
            }
        }
        flush()
        return tokens
    }

    /// Reads alternatives up to a closing bracket.
    private static func sequence(_ tokens: inout [String], _ position: inout Int, until closers: Set<String>) -> [[Node]] {
        var alternatives: [[Node]] = [[]]
        while position < tokens.count {
            let token = tokens[position]
            if closers.contains(token) { return alternatives }
            position += 1
            switch token {
            case "|":
                alternatives.append([])
            case "[", "(":
                let closer = token == "[" ? "]" : ")"
                var name: String?
                if position < tokens.count, tokens[position].hasPrefix("#") {
                    name = String(tokens[position].dropFirst())
                    position += 1
                }
                let inner = sequence(&tokens, &position, until: [closer])
                position += 1
                var multiple = false
                if position < tokens.count, tokens[position] == "..." {
                    multiple = true
                    position += 1
                }
                alternatives[alternatives.count - 1].append(.group(optional: token == "[", name: name, alternatives: inner, multiple: multiple))
            case "...":
                if case .word(let word, _)? = alternatives[alternatives.count - 1].last {
                    alternatives[alternatives.count - 1][alternatives[alternatives.count - 1].count - 1] = .word(word, multiple: true)
                }
            default:
                alternatives[alternatives.count - 1].append(.word(token, multiple: false))
            }
        }
        return alternatives
    }

    /// Whether a word is a token (capitals, a symbol, or `name=TOKEN`) rather than an argument's name.
    private static func isToken(_ word: String) -> Bool {
        if word.contains("=") { return true }
        let letters = word.filter(\.isLetter)
        if letters.isEmpty { return true }
        return letters == letters.uppercased()
    }

    /// An argument from its word, with its type given (`name:type`) or guessed from its name.
    private static func argument(for word: String, multiple: Bool, keyIndex: inout Int) -> RedisSampleDocArgument {
        let parts = word.split(separator: ":", maxSplits: 1).map(String.init)
        let name = parts[0]
        var type: String
        if parts.count > 1 {
            type = parts[1]
        } else if ["key", "newkey", "source", "destination"].contains(name) {
            type = "key"
        } else if integerNames.contains(name) {
            type = "integer"
        } else if name == "pattern" {
            type = "pattern"
        } else if name.hasPrefix("unix-time") {
            type = "unix-time"
        } else {
            type = "string"
        }
        var argument = RedisSampleDocArgument(name: name, type: type, isMultiple: multiple)
        if type == "key" {
            argument.keySpecIndex = keyIndex
            keyIndex += 1
        }
        return argument
    }

    /// A pure token, named after itself or as `name=TOKEN` says.
    private static func pureToken(_ word: String) -> RedisSampleDocArgument {
        if let equals = word.firstIndex(of: "="), equals != word.startIndex {
            return RedisSampleDocArgument(name: String(word[..<equals]), type: "pure-token", token: String(word[word.index(after: equals)...]))
        }
        return RedisSampleDocArgument(name: word.lowercased(), type: "pure-token", token: word)
    }

    /// Turns parsed words and groups into arguments: tokens join the argument or group after them, groups become one-ofs or blocks.
    private static func convert(_ nodes: [Node], keyIndex: inout Int) -> [RedisSampleDocArgument] {
        var result: [RedisSampleDocArgument] = []
        var index = 0
        while index < nodes.count {
            let node = nodes[index]
            if case .word(let word, let multiple) = node, isToken(word) {
                if index + 1 < nodes.count, case .word(let next, let nextMultiple) = nodes[index + 1], !isToken(next) {
                    var argument = argument(for: next, multiple: nextMultiple, keyIndex: &keyIndex)
                    argument.token = word
                    result.append(argument)
                    index += 2
                    continue
                }
                if index + 1 < nodes.count, case .group = nodes[index + 1] {
                    var grouped = convert([nodes[index + 1]], keyIndex: &keyIndex)
                    if grouped.count == 1, grouped[0].type == "block" || grouped[0].type == "oneof" {
                        grouped[0].token = word
                        result.append(grouped[0])
                    } else {
                        result.append(RedisSampleDocArgument(name: word.lowercased(), type: "block", token: word, arguments: grouped))
                    }
                    index += 2
                    continue
                }
                var token = pureToken(word)
                token.isMultiple = multiple
                result.append(token)
                index += 1
                continue
            }
            switch node {
            case .word(let word, let multiple):
                result.append(argument(for: word, multiple: multiple, keyIndex: &keyIndex))
            case .group(let optional, let name, let alternatives, let multiple):
                var argument: RedisSampleDocArgument
                if alternatives.count > 1 {
                    let choices = alternatives.map { alternative -> RedisSampleDocArgument in
                        let converted = convert(alternative, keyIndex: &keyIndex)
                        if converted.count == 1 { return converted[0] }
                        return RedisSampleDocArgument(name: converted.first?.name ?? "block", type: "block", arguments: converted)
                    }
                    argument = RedisSampleDocArgument(name: name ?? choices.first?.name ?? "choice", type: "oneof", arguments: choices)
                } else {
                    let converted = convert(alternatives.first ?? [], keyIndex: &keyIndex)
                    if converted.count == 1 {
                        argument = converted[0]
                        if let name { argument.name = name }
                    } else {
                        argument = RedisSampleDocArgument(name: name ?? converted.first?.name ?? "block", type: "block", arguments: converted)
                    }
                }
                if optional { argument.isOptional = true }
                if multiple { argument.isMultiple = true }
                result.append(argument)
            }
            index += 1
        }
        return result
    }
}

import Foundation

// MARK: PuggleDB’s own grammar

/// Documentation PuggleDB writes itself for common commands, for servers before Redis 7.0 (which have no
/// `COMMAND DOCS`): a summary, the group, the version that added the command and its syntax, read into an argument
/// tree so completions and argument hints work there too. Only commands the server lists in `COMMAND` get it.
enum RedisCommandCatalogGrammar {
    /// One command: its group, the version that added it, its syntax after the name, and what it does.
    struct Entry {
        var group: String
        var since: String
        var syntax: String
        var summary: String
    }

    /// Adds the grammar to commands without documentation; with `onlyKnown` false (the server listed nothing), every
    /// command in the grammar is added.
    static func fill(_ docs: inout [String: RedisCommandDoc], onlyKnown: Bool) {
        for (name, entry) in entries {
            guard docs[name]?.source != .server else { continue }
            let words = name.split(separator: " ").map(String.init)
            let container = words.count > 1 ? words[0] : nil
            // Servers before Redis 7 list container commands without their subcommands.
            guard !onlyKnown || docs[container ?? name] != nil else { continue }
            var doc = docs[name] ?? RedisCommandDoc(name: name, container: container)
            if docs[name] == nil, let container, let parent = docs[container] {
                // Older servers list a container’s keys on the container; its subcommands share them.
                doc.firstKey = parent.firstKey
                doc.lastKey = parent.lastKey
                doc.keyStep = parent.keyStep
                doc.aclCategories = parent.aclCategories
            }
            doc.source = .builtIn
            doc.summary = entry.summary
            doc.since = entry.since
            doc.group = .builtIn(entry.group)
            doc.arguments = parse(entry.syntax)
            docs[name] = doc
            if let container {
                var parent = docs[container] ?? RedisCommandDoc(name: container, group: .builtIn(entry.group))
                if !parent.subcommands.contains(name) { parent.subcommands.append(name) }
                docs[container] = parent
            }
        }
    }

    // MARK: Syntax

    /// One piece of a syntax line before it becomes arguments.
    indirect enum Item: Equatable {
        case word(String)
        /// `[a | b c]`: alternatives, each a sequence.
        case optional([[Item]])
        /// `<a | b>`.
        case choice([[Item]])
        /// Items written again and again (`key [key ...]`).
        case repeated([Item])
    }

    /// Reads a syntax line (`key value [NX | XX] [EX seconds | PX milliseconds]`) into arguments: words in capitals are
    /// keywords, a keyword before a lowercase word gives that value its keyword, `[…]` is optional, `<a | b>` a choice,
    /// and `x [x ...]` repeats.
    static func parse(_ syntax: String) -> [RedisCommandArgument] {
        var tokens = tokenize(syntax)[...]
        let items = sequence(&tokens, until: [])
        return arguments(from: items)
    }

    private static func tokenize(_ syntax: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty { tokens.append(current) }
            current = ""
        }
        var characters = syntax[...]
        while let character = characters.first {
            if characters.hasPrefix("...") {
                flush()
                tokens.append("...")
                characters = characters.dropFirst(3)
                continue
            }
            switch character {
            case " ": flush()
            case "[", "]", "<", ">", "|":
                flush()
                tokens.append(String(character))
            default: current.append(character)
            }
            characters = characters.dropFirst()
        }
        flush()
        return tokens
    }

    private static func sequence(_ tokens: inout ArraySlice<String>, until ends: Set<String>) -> [Item] {
        var items: [Item] = []
        while let token = tokens.first, !ends.contains(token) {
            tokens = tokens.dropFirst()
            switch token {
            case "[":
                let alternatives = alternation(&tokens, closing: "]")
                if alternatives.count == 1, let last = alternatives[0].last, last == .word("...") {
                    let repeated = Array(alternatives[0].dropLast())
                    // `x [x ...]`: the items before are written again; only the last ones that match repeat.
                    if repeated.count <= items.count, Array(items.suffix(repeated.count)) == repeated {
                        items.removeLast(repeated.count)
                        items.append(.repeated(repeated))
                        continue
                    }
                }
                items.append(.optional(alternatives))
            case "<":
                items.append(.choice(alternation(&tokens, closing: ">")))
            default:
                items.append(.word(token))
            }
        }
        return items
    }

    private static func alternation(_ tokens: inout ArraySlice<String>, closing: String) -> [[Item]] {
        var alternatives: [[Item]] = []
        while true {
            alternatives.append(sequence(&tokens, until: [closing, "|"]))
            guard let token = tokens.first else { break }
            tokens = tokens.dropFirst()
            if token == closing { break }
        }
        return alternatives
    }

    /// Whether a word is a keyword: no lowercase letters (`NX`, `MAXLEN`, `=`, `*`).
    private static func isKeyword(_ word: String) -> Bool {
        word != "..." && !word.contains { $0.isLowercase }
    }

    static func arguments(from items: [Item]) -> [RedisCommandArgument] {
        var result: [RedisCommandArgument] = []
        var index = 0
        while index < items.count {
            let item = items[index]
            let next = index + 1 < items.count ? items[index + 1] : nil
            switch item {
            case .word(let word) where isKeyword(word):
                if case .word(let value)? = next, !isKeyword(value) {
                    result.append(valueArgument(named: value, token: word))
                    index += 2
                } else if case .repeated(let inner)? = next, inner.count == 1, case .word(let value) = inner[0], !isKeyword(value) {
                    var argument = valueArgument(named: value, token: word)
                    argument.isMultiple = true
                    result.append(argument)
                    index += 2
                } else {
                    result.append(RedisCommandArgument(name: word.lowercased(), kind: .pureToken, token: word))
                    index += 1
                }
            case .word(let word):
                result.append(valueArgument(named: word, token: nil))
                index += 1
            case .repeated(let inner):
                let innerArguments = arguments(from: inner)
                if innerArguments.count == 1 {
                    var argument = innerArguments[0]
                    argument.isMultiple = true
                    argument.repeatsToken = argument.token != nil && argument.kind != .pureToken
                    result.append(argument)
                } else {
                    result.append(block(innerArguments, isMultiple: true))
                }
                index += 1
            case .optional(let alternatives):
                var argument = self.argument(fromAlternatives: alternatives)
                argument.isOptional = true
                result.append(argument)
                index += 1
            case .choice(let alternatives):
                result.append(self.argument(fromAlternatives: alternatives))
                index += 1
            }
        }
        return result
    }

    private static func argument(fromAlternatives alternatives: [[Item]]) -> RedisCommandArgument {
        let options = alternatives.map { arguments(from: $0) }
        if options.count == 1 {
            return options[0].count == 1 ? options[0][0] : block(options[0], isMultiple: false)
        }
        let children = options.map { $0.count == 1 ? $0[0] : block($0, isMultiple: false) }
        return RedisCommandArgument(name: children.map(\.name).joined(separator: "-"), kind: .oneOf, arguments: children)
    }

    private static func block(_ children: [RedisCommandArgument], isMultiple: Bool) -> RedisCommandArgument {
        RedisCommandArgument(name: children.map(\.name).joined(separator: "-"), kind: .block, isMultiple: isMultiple, arguments: children)
    }

    private static func valueArgument(named name: String, token: String?) -> RedisCommandArgument {
        RedisCommandArgument(name: name, kind: kind(of: name), token: token, displayText: name)
    }

    /// The kind a value’s name suggests.
    private static func kind(of name: String) -> RedisCommandArgument.Kind {
        switch name {
        case "key", "newkey", "destination", "source", "destkey", "sourcekey", "member-key": return .key
        case "pattern": return .pattern
        case "unix-time-seconds", "unix-time-milliseconds": return .unixTime
        case "seconds", "milliseconds", "count", "start", "stop", "end", "index", "offset", "cursor", "numkeys", "db", "destination-db",
             "decrement", "rank", "len", "num-matches", "numreplicas", "timeout-milliseconds", "bit", "client-id", "width", "height":
            return .integer
        case "timeout", "increment", "longitude", "latitude", "radius", "score": return .double
        default: return name.hasSuffix("key") ? .key : .string
        }
    }

    // MARK: The commands

    /// Common commands, in PuggleDB’s words.
    static let entries: [String: Entry] = [
        // Keys
        "DEL": Entry(group: "generic", since: "1.0.0", syntax: "key [key ...]", summary: "Deletes keys and answers with how many of them existed."),
        "UNLINK": Entry(group: "generic", since: "4.0.0", syntax: "key [key ...]", summary: "Deletes keys, freeing their memory in the background."),
        "EXISTS": Entry(group: "generic", since: "1.0.0", syntax: "key [key ...]", summary: "Counts how many of the keys exist."),
        "EXPIRE": Entry(group: "generic", since: "1.0.0", syntax: "key seconds [NX | XX | GT | LT]", summary: "Makes a key expire after a number of seconds."),
        "PEXPIRE": Entry(group: "generic", since: "2.6.0", syntax: "key milliseconds [NX | XX | GT | LT]", summary: "Makes a key expire after a number of milliseconds."),
        "EXPIREAT": Entry(group: "generic", since: "1.2.0", syntax: "key unix-time-seconds [NX | XX | GT | LT]", summary: "Makes a key expire at a moment given in seconds since 1970."),
        "PERSIST": Entry(group: "generic", since: "2.2.0", syntax: "key", summary: "Takes a key’s expiry away, so the key is kept."),
        "TTL": Entry(group: "generic", since: "1.0.0", syntax: "key", summary: "Answers with the seconds before a key expires: -1 when it never does, -2 when it doesn’t exist."),
        "PTTL": Entry(group: "generic", since: "2.6.0", syntax: "key", summary: "Answers with the milliseconds before a key expires."),
        "TYPE": Entry(group: "generic", since: "1.0.0", syntax: "key", summary: "Answers with the type of value a key holds."),
        "KEYS": Entry(group: "generic", since: "1.0.0", syntax: "pattern", summary: "Lists the keys that match a pattern, reading the whole keyspace at once; SCAN is kinder to a busy server."),
        "SCAN": Entry(group: "generic", since: "2.8.0", syntax: "cursor [MATCH pattern] [COUNT count] [TYPE type]", summary: "Walks the keyspace a few keys at a time, starting from a cursor."),
        "RENAME": Entry(group: "generic", since: "1.0.0", syntax: "key newkey", summary: "Gives a key a new name, replacing any key already called that."),
        "RENAMENX": Entry(group: "generic", since: "1.0.0", syntax: "key newkey", summary: "Gives a key a new name only when no key is called that yet."),
        "RANDOMKEY": Entry(group: "generic", since: "1.0.0", syntax: "", summary: "Answers with a key chosen at random."),
        "DUMP": Entry(group: "generic", since: "2.6.0", syntax: "key", summary: "Answers with a key’s value serialized in Redis’s own format."),
        "TOUCH": Entry(group: "generic", since: "3.2.1", syntax: "key [key ...]", summary: "Marks keys as just used and counts how many exist."),
        "COPY": Entry(group: "generic", since: "6.2.0", syntax: "source destination [DB destination-db] [REPLACE]", summary: "Copies a key’s value to another key."),
        "MOVE": Entry(group: "generic", since: "1.0.0", syntax: "key db", summary: "Moves a key to another logical database."),
        "OBJECT ENCODING": Entry(group: "generic", since: "2.2.3", syntax: "key", summary: "Answers with how Redis stores a key’s value inside."),
        "OBJECT IDLETIME": Entry(group: "generic", since: "2.2.3", syntax: "key", summary: "Answers with the seconds since a key was last read or written."),
        "OBJECT FREQ": Entry(group: "generic", since: "4.0.0", syntax: "key", summary: "Answers with how often a key is used, when the server evicts by frequency."),
        // Strings
        "GET": Entry(group: "string", since: "1.0.0", syntax: "key", summary: "Answers with a string key’s value."),
        "SET": Entry(group: "string", since: "1.0.0", syntax: "key value [NX | XX] [GET] [EX seconds | PX milliseconds | EXAT unix-time-seconds | PXAT unix-time-milliseconds | KEEPTTL]",
                     summary: "Sets a string key’s value, optionally only when the key is new or already there, and with an expiry."),
        "SETNX": Entry(group: "string", since: "1.0.0", syntax: "key value", summary: "Sets a key’s value only when the key doesn’t exist yet."),
        "SETEX": Entry(group: "string", since: "2.0.0", syntax: "key seconds value", summary: "Sets a key’s value with an expiry in seconds."),
        "PSETEX": Entry(group: "string", since: "2.6.0", syntax: "key milliseconds value", summary: "Sets a key’s value with an expiry in milliseconds."),
        "MGET": Entry(group: "string", since: "1.0.0", syntax: "key [key ...]", summary: "Answers with the values of several keys."),
        "MSET": Entry(group: "string", since: "1.0.1", syntax: "key value [key value ...]", summary: "Sets several keys at once."),
        "MSETNX": Entry(group: "string", since: "1.0.1", syntax: "key value [key value ...]", summary: "Sets several keys at once, only when none of them exists."),
        "INCR": Entry(group: "string", since: "1.0.0", syntax: "key", summary: "Adds 1 to a key’s whole number, starting from 0."),
        "INCRBY": Entry(group: "string", since: "1.0.0", syntax: "key increment", summary: "Adds a whole number to a key’s value."),
        "INCRBYFLOAT": Entry(group: "string", since: "2.6.0", syntax: "key increment", summary: "Adds a decimal number to a key’s value."),
        "DECR": Entry(group: "string", since: "1.0.0", syntax: "key", summary: "Takes 1 from a key’s whole number."),
        "DECRBY": Entry(group: "string", since: "1.0.0", syntax: "key decrement", summary: "Takes a whole number from a key’s value."),
        "APPEND": Entry(group: "string", since: "2.0.0", syntax: "key value", summary: "Adds text to the end of a key’s value and answers with the new length."),
        "STRLEN": Entry(group: "string", since: "2.2.0", syntax: "key", summary: "Answers with the length of a key’s value in bytes."),
        "GETRANGE": Entry(group: "string", since: "2.4.0", syntax: "key start end", summary: "Answers with part of a key’s value, by byte positions."),
        "SETRANGE": Entry(group: "string", since: "2.2.0", syntax: "key offset value", summary: "Overwrites part of a key’s value from a byte position."),
        "GETSET": Entry(group: "string", since: "1.0.0", syntax: "key value", summary: "Sets a key’s value and answers with the value it had."),
        "GETDEL": Entry(group: "string", since: "6.2.0", syntax: "key", summary: "Answers with a key’s value and deletes the key."),
        "GETEX": Entry(group: "string", since: "6.2.0", syntax: "key [EX seconds | PX milliseconds | EXAT unix-time-seconds | PXAT unix-time-milliseconds | PERSIST]",
                       summary: "Answers with a key’s value and changes its expiry."),
        // Hashes
        "HGET": Entry(group: "hash", since: "2.0.0", syntax: "key field", summary: "Answers with one field’s value in a hash."),
        "HSET": Entry(group: "hash", since: "2.0.0", syntax: "key field value [field value ...]", summary: "Sets fields in a hash and answers with how many were new."),
        "HSETNX": Entry(group: "hash", since: "2.0.0", syntax: "key field value", summary: "Sets a hash field only when the field doesn’t exist yet."),
        "HMSET": Entry(group: "hash", since: "2.0.0", syntax: "key field value [field value ...]", summary: "Sets fields in a hash (HSET does the same)."),
        "HMGET": Entry(group: "hash", since: "2.0.0", syntax: "key field [field ...]", summary: "Answers with several fields’ values in a hash."),
        "HGETALL": Entry(group: "hash", since: "2.0.0", syntax: "key", summary: "Answers with every field and value in a hash."),
        "HDEL": Entry(group: "hash", since: "2.0.0", syntax: "key field [field ...]", summary: "Deletes fields from a hash."),
        "HEXISTS": Entry(group: "hash", since: "2.0.0", syntax: "key field", summary: "Answers whether a hash has a field."),
        "HKEYS": Entry(group: "hash", since: "2.0.0", syntax: "key", summary: "Answers with a hash’s field names."),
        "HVALS": Entry(group: "hash", since: "2.0.0", syntax: "key", summary: "Answers with a hash’s values."),
        "HLEN": Entry(group: "hash", since: "2.0.0", syntax: "key", summary: "Counts a hash’s fields."),
        "HINCRBY": Entry(group: "hash", since: "2.0.0", syntax: "key field increment", summary: "Adds a whole number to a hash field’s value."),
        "HINCRBYFLOAT": Entry(group: "hash", since: "2.6.0", syntax: "key field increment", summary: "Adds a decimal number to a hash field’s value."),
        "HSTRLEN": Entry(group: "hash", since: "3.2.0", syntax: "key field", summary: "Answers with the length of a hash field’s value."),
        "HSCAN": Entry(group: "hash", since: "2.8.0", syntax: "key cursor [MATCH pattern] [COUNT count]", summary: "Walks a hash’s fields a few at a time, starting from a cursor."),
        // Lists
        "LPUSH": Entry(group: "list", since: "1.0.0", syntax: "key element [element ...]", summary: "Adds elements to the start of a list."),
        "RPUSH": Entry(group: "list", since: "1.0.0", syntax: "key element [element ...]", summary: "Adds elements to the end of a list."),
        "LPOP": Entry(group: "list", since: "1.0.0", syntax: "key [count]", summary: "Takes elements from the start of a list."),
        "RPOP": Entry(group: "list", since: "1.0.0", syntax: "key [count]", summary: "Takes elements from the end of a list."),
        "LRANGE": Entry(group: "list", since: "1.0.0", syntax: "key start stop", summary: "Answers with a list’s elements between two positions (-1 is the last)."),
        "LLEN": Entry(group: "list", since: "1.0.0", syntax: "key", summary: "Answers with a list’s length."),
        "LINDEX": Entry(group: "list", since: "1.0.0", syntax: "key index", summary: "Answers with the element at a position in a list."),
        "LSET": Entry(group: "list", since: "1.0.0", syntax: "key index element", summary: "Replaces the element at a position in a list."),
        "LREM": Entry(group: "list", since: "1.0.0", syntax: "key count element", summary: "Removes elements equal to a value from a list."),
        "LTRIM": Entry(group: "list", since: "1.0.0", syntax: "key start stop", summary: "Keeps only the elements between two positions in a list."),
        "LINSERT": Entry(group: "list", since: "2.2.0", syntax: "key <BEFORE | AFTER> pivot element", summary: "Puts an element before or after another in a list."),
        "LPOS": Entry(group: "list", since: "6.0.6", syntax: "key element [RANK rank] [COUNT num-matches] [MAXLEN len]", summary: "Answers with where an element is in a list."),
        "LMOVE": Entry(group: "list", since: "6.2.0", syntax: "source destination <LEFT | RIGHT> <LEFT | RIGHT>", summary: "Moves an element from one end of a list to an end of another."),
        "RPOPLPUSH": Entry(group: "list", since: "1.2.0", syntax: "source destination", summary: "Moves the last element of a list to the start of another."),
        "BLPOP": Entry(group: "list", since: "2.0.0", syntax: "key [key ...] timeout", summary: "Takes the first element of the first list that has one, waiting up to a timeout in seconds (0 waits as long as it takes)."),
        "BRPOP": Entry(group: "list", since: "2.0.0", syntax: "key [key ...] timeout", summary: "Takes the last element of the first list that has one, waiting up to a timeout in seconds."),
        "BLMOVE": Entry(group: "list", since: "6.2.0", syntax: "source destination <LEFT | RIGHT> <LEFT | RIGHT> timeout", summary: "Like LMOVE, waiting up to a timeout for an element."),
        "BRPOPLPUSH": Entry(group: "list", since: "2.2.0", syntax: "source destination timeout", summary: "Like RPOPLPUSH, waiting up to a timeout for an element."),
        // Sets
        "SADD": Entry(group: "set", since: "1.0.0", syntax: "key member [member ...]", summary: "Adds members to a set and answers with how many were new."),
        "SREM": Entry(group: "set", since: "1.0.0", syntax: "key member [member ...]", summary: "Removes members from a set."),
        "SMEMBERS": Entry(group: "set", since: "1.0.0", syntax: "key", summary: "Answers with every member of a set."),
        "SISMEMBER": Entry(group: "set", since: "1.0.0", syntax: "key member", summary: "Answers whether a value is a member of a set."),
        "SMISMEMBER": Entry(group: "set", since: "6.2.0", syntax: "key member [member ...]", summary: "Answers whether each value is a member of a set."),
        "SCARD": Entry(group: "set", since: "1.0.0", syntax: "key", summary: "Counts a set’s members."),
        "SPOP": Entry(group: "set", since: "1.0.0", syntax: "key [count]", summary: "Takes members from a set at random."),
        "SRANDMEMBER": Entry(group: "set", since: "1.0.0", syntax: "key [count]", summary: "Answers with members of a set chosen at random, leaving them there."),
        "SINTER": Entry(group: "set", since: "1.0.0", syntax: "key [key ...]", summary: "Answers with the members every set has."),
        "SUNION": Entry(group: "set", since: "1.0.0", syntax: "key [key ...]", summary: "Answers with the members of all the sets together."),
        "SDIFF": Entry(group: "set", since: "1.0.0", syntax: "key [key ...]", summary: "Answers with the first set’s members that the others don’t have."),
        "SINTERSTORE": Entry(group: "set", since: "1.0.0", syntax: "destination key [key ...]", summary: "Stores the members every set has in another key."),
        "SUNIONSTORE": Entry(group: "set", since: "1.0.0", syntax: "destination key [key ...]", summary: "Stores the members of all the sets in another key."),
        "SDIFFSTORE": Entry(group: "set", since: "1.0.0", syntax: "destination key [key ...]", summary: "Stores the first set’s members that the others don’t have in another key."),
        "SMOVE": Entry(group: "set", since: "1.0.0", syntax: "source destination member", summary: "Moves a member from one set to another."),
        "SSCAN": Entry(group: "set", since: "2.8.0", syntax: "key cursor [MATCH pattern] [COUNT count]", summary: "Walks a set’s members a few at a time, starting from a cursor."),
        // Sorted sets
        "ZADD": Entry(group: "sorted-set", since: "1.2.0", syntax: "key [NX | XX] [GT | LT] [CH] [INCR] score member [score member ...]",
                      summary: "Adds members to a sorted set with their scores, or changes the scores of members already there."),
        "ZRANGE": Entry(group: "sorted-set", since: "1.2.0", syntax: "key start stop [BYSCORE | BYLEX] [REV] [LIMIT offset count] [WITHSCORES]",
                        summary: "Answers with a sorted set’s members in a range of positions, scores or names."),
        "ZREVRANGE": Entry(group: "sorted-set", since: "1.2.0", syntax: "key start stop [WITHSCORES]", summary: "Answers with a sorted set’s members between two positions, highest score first."),
        "ZRANGEBYSCORE": Entry(group: "sorted-set", since: "1.0.5", syntax: "key min max [WITHSCORES] [LIMIT offset count]", summary: "Answers with a sorted set’s members whose scores are in a range."),
        "ZREM": Entry(group: "sorted-set", since: "1.2.0", syntax: "key member [member ...]", summary: "Removes members from a sorted set."),
        "ZSCORE": Entry(group: "sorted-set", since: "1.2.0", syntax: "key member", summary: "Answers with a member’s score in a sorted set."),
        "ZMSCORE": Entry(group: "sorted-set", since: "6.2.0", syntax: "key member [member ...]", summary: "Answers with several members’ scores in a sorted set."),
        "ZCARD": Entry(group: "sorted-set", since: "1.2.0", syntax: "key", summary: "Counts a sorted set’s members."),
        "ZCOUNT": Entry(group: "sorted-set", since: "2.0.0", syntax: "key min max", summary: "Counts the members whose scores are in a range."),
        "ZINCRBY": Entry(group: "sorted-set", since: "1.2.0", syntax: "key increment member", summary: "Adds to a member’s score in a sorted set."),
        "ZRANK": Entry(group: "sorted-set", since: "2.0.0", syntax: "key member", summary: "Answers with a member’s position in a sorted set, lowest score first."),
        "ZREVRANK": Entry(group: "sorted-set", since: "2.0.0", syntax: "key member", summary: "Answers with a member’s position in a sorted set, highest score first."),
        "ZPOPMIN": Entry(group: "sorted-set", since: "5.0.0", syntax: "key [count]", summary: "Takes the members with the lowest scores from a sorted set."),
        "ZPOPMAX": Entry(group: "sorted-set", since: "5.0.0", syntax: "key [count]", summary: "Takes the members with the highest scores from a sorted set."),
        "BZPOPMIN": Entry(group: "sorted-set", since: "5.0.0", syntax: "key [key ...] timeout", summary: "Like ZPOPMIN for the first sorted set that has members, waiting up to a timeout."),
        "BZPOPMAX": Entry(group: "sorted-set", since: "5.0.0", syntax: "key [key ...] timeout", summary: "Like ZPOPMAX for the first sorted set that has members, waiting up to a timeout."),
        "ZREMRANGEBYSCORE": Entry(group: "sorted-set", since: "1.2.0", syntax: "key min max", summary: "Removes the members whose scores are in a range."),
        "ZREMRANGEBYRANK": Entry(group: "sorted-set", since: "2.0.0", syntax: "key start stop", summary: "Removes the members between two positions."),
        "ZSCAN": Entry(group: "sorted-set", since: "2.8.0", syntax: "key cursor [MATCH pattern] [COUNT count]", summary: "Walks a sorted set’s members a few at a time, starting from a cursor."),
        // Streams
        "XADD": Entry(group: "stream", since: "5.0.0", syntax: "key [NOMKSTREAM] [<MAXLEN | MINID> [= | ~] threshold [LIMIT count]] <* | id> field value [field value ...]",
                      summary: "Adds an entry to a stream, optionally trimming the stream as it goes."),
        "XRANGE": Entry(group: "stream", since: "5.0.0", syntax: "key start end [COUNT count]", summary: "Answers with a stream’s entries between two IDs (- and + for either end)."),
        "XREVRANGE": Entry(group: "stream", since: "5.0.0", syntax: "key end start [COUNT count]", summary: "Answers with a stream’s entries between two IDs, newest first."),
        "XLEN": Entry(group: "stream", since: "5.0.0", syntax: "key", summary: "Counts a stream’s entries."),
        "XDEL": Entry(group: "stream", since: "5.0.0", syntax: "key id [id ...]", summary: "Deletes entries from a stream."),
        "XTRIM": Entry(group: "stream", since: "5.0.0", syntax: "key <MAXLEN | MINID> [= | ~] threshold [LIMIT count]", summary: "Trims a stream to a length or a lowest ID."),
        "XREAD": Entry(group: "stream", since: "5.0.0", syntax: "[COUNT count] [BLOCK milliseconds] STREAMS key [key ...] id [id ...]",
                       summary: "Reads entries newer than the IDs from streams, optionally waiting for some to arrive."),
        "XREADGROUP": Entry(group: "stream", since: "5.0.0", syntax: "GROUP group consumer [COUNT count] [BLOCK milliseconds] [NOACK] STREAMS key [key ...] id [id ...]",
                            summary: "Reads entries from streams as a consumer of a group."),
        "XACK": Entry(group: "stream", since: "5.0.0", syntax: "key group id [id ...]", summary: "Marks entries as handled for a consumer group."),
        "XGROUP CREATE": Entry(group: "stream", since: "5.0.0", syntax: "key group <id | $> [MKSTREAM]", summary: "Makes a consumer group for a stream."),
        "XINFO STREAM": Entry(group: "stream", since: "5.0.0", syntax: "key [FULL [COUNT count]]", summary: "Answers with what a stream holds and how it’s stored."),
        // Pub/Sub
        "PUBLISH": Entry(group: "pubsub", since: "2.0.0", syntax: "channel message", summary: "Sends a message to a channel and answers with how many subscribers got it."),
        "PUBSUB CHANNELS": Entry(group: "pubsub", since: "2.8.0", syntax: "[pattern]", summary: "Lists the channels that have subscribers."),
        "PUBSUB NUMSUB": Entry(group: "pubsub", since: "2.8.0", syntax: "[channel [channel ...]]", summary: "Counts each channel’s subscribers."),
        // Server
        "INFO": Entry(group: "server", since: "1.0.0", syntax: "[section [section ...]]", summary: "Answers with a report on the server: its version, memory, clients, replication, keyspace and more."),
        "DBSIZE": Entry(group: "server", since: "1.0.0", syntax: "", summary: "Counts the keys in the logical database."),
        "FLUSHDB": Entry(group: "server", since: "1.0.0", syntax: "[ASYNC | SYNC]", summary: "Deletes every key in the logical database."),
        "FLUSHALL": Entry(group: "server", since: "1.0.0", syntax: "[ASYNC | SYNC]", summary: "Deletes every key in every logical database."),
        "CONFIG GET": Entry(group: "server", since: "2.0.0", syntax: "parameter [parameter ...]", summary: "Answers with configuration settings matching the names or patterns."),
        "CONFIG SET": Entry(group: "server", since: "2.0.0", syntax: "parameter value [parameter value ...]", summary: "Changes configuration settings while the server runs."),
        "CONFIG RESETSTAT": Entry(group: "server", since: "2.0.0", syntax: "", summary: "Sets the statistics INFO reports back to zero."),
        "CONFIG REWRITE": Entry(group: "server", since: "2.8.0", syntax: "", summary: "Writes the running configuration to the configuration file."),
        "CLIENT LIST": Entry(group: "connection", since: "2.4.0", syntax: "[TYPE <NORMAL | MASTER | REPLICA | PUBSUB>] [ID client-id [client-id ...]]",
                             summary: "Lists the connections to the server."),
        "CLIENT SETNAME": Entry(group: "connection", since: "2.6.9", syntax: "connection-name", summary: "Names the connection, as the client list shows it."),
        "CLIENT GETNAME": Entry(group: "connection", since: "2.6.9", syntax: "", summary: "Answers with the connection’s name."),
        "CLIENT ID": Entry(group: "connection", since: "5.0.0", syntax: "", summary: "Answers with the server’s number for the connection."),
        "SLOWLOG GET": Entry(group: "server", since: "2.2.12", syntax: "[count]", summary: "Answers with the slowest recent commands."),
        "SLOWLOG LEN": Entry(group: "server", since: "2.2.12", syntax: "", summary: "Counts the commands in the slow log."),
        "SLOWLOG RESET": Entry(group: "server", since: "2.2.12", syntax: "", summary: "Empties the slow log."),
        "MEMORY USAGE": Entry(group: "server", since: "4.0.0", syntax: "key [SAMPLES count]", summary: "Answers with about how many bytes a key and its value take."),
        "MEMORY STATS": Entry(group: "server", since: "4.0.0", syntax: "", summary: "Answers with a breakdown of the server’s memory."),
        "TIME": Entry(group: "server", since: "2.6.0", syntax: "", summary: "Answers with the server’s clock: seconds and microseconds."),
        "LASTSAVE": Entry(group: "server", since: "1.0.0", syntax: "", summary: "Answers with when the data was last saved to disk."),
        "SAVE": Entry(group: "server", since: "1.0.0", syntax: "", summary: "Saves the data to disk, making other clients wait until it’s done."),
        "BGSAVE": Entry(group: "server", since: "1.0.0", syntax: "[SCHEDULE]", summary: "Saves the data to disk in the background."),
        // Connection
        "PING": Entry(group: "connection", since: "1.0.0", syntax: "[message]", summary: "Answers PONG, or with the message, to show the connection works."),
        "ECHO": Entry(group: "connection", since: "1.0.0", syntax: "message", summary: "Answers with the message."),
        "SELECT": Entry(group: "connection", since: "1.0.0", syntax: "index", summary: "Switches the connection to another logical database."),
        "AUTH": Entry(group: "connection", since: "1.0.0", syntax: "[username] password", summary: "Signs the connection in."),
        // Transactions
        "MULTI": Entry(group: "transactions", since: "1.2.0", syntax: "", summary: "Starts a transaction: the commands after it are queued until EXEC runs them together."),
        "EXEC": Entry(group: "transactions", since: "1.2.0", syntax: "", summary: "Runs the queued commands of a transaction."),
        "DISCARD": Entry(group: "transactions", since: "2.0.0", syntax: "", summary: "Drops the queued commands of a transaction."),
        "WATCH": Entry(group: "transactions", since: "2.2.0", syntax: "key [key ...]", summary: "Makes the next transaction fail if any of the keys changes first."),
        "UNWATCH": Entry(group: "transactions", since: "2.2.0", syntax: "", summary: "Forgets the keys WATCH was keeping an eye on."),
        // Scripting
        "EVAL": Entry(group: "scripting", since: "2.6.0", syntax: "script numkeys [key [key ...]] [arg [arg ...]]", summary: "Runs a Lua script on the server."),
        "EVALSHA": Entry(group: "scripting", since: "2.6.0", syntax: "sha1 numkeys [key [key ...]] [arg [arg ...]]", summary: "Runs a script the server already has, by its SHA-1."),
        "SCRIPT LOAD": Entry(group: "scripting", since: "2.6.0", syntax: "script", summary: "Stores a Lua script on the server and answers with its SHA-1."),
        "SCRIPT EXISTS": Entry(group: "scripting", since: "2.6.0", syntax: "sha1 [sha1 ...]", summary: "Answers whether the server has scripts with these SHA-1s."),
        "SCRIPT FLUSH": Entry(group: "scripting", since: "2.6.0", syntax: "[ASYNC | SYNC]", summary: "Forgets every stored script."),
        // Geospatial
        "GEOADD": Entry(group: "geo", since: "3.2.0", syntax: "key [NX | XX] [CH] longitude latitude member [longitude latitude member ...]", summary: "Adds places to a geospatial index."),
        "GEOPOS": Entry(group: "geo", since: "3.2.0", syntax: "key [member [member ...]]", summary: "Answers with the longitude and latitude of places."),
        "GEODIST": Entry(group: "geo", since: "3.2.0", syntax: "key member1 member2 [M | KM | FT | MI]", summary: "Answers with the distance between two places."),
        "GEOHASH": Entry(group: "geo", since: "3.2.0", syntax: "key [member [member ...]]", summary: "Answers with places’ geohash strings."),
        "GEOSEARCH": Entry(group: "geo", since: "6.2.0",
                           syntax: "key <FROMMEMBER member | FROMLONLAT longitude latitude> <BYRADIUS radius <M | KM | FT | MI> | BYBOX width height <M | KM | FT | MI>> [ASC | DESC] [COUNT count [ANY]] [WITHCOORD] [WITHDIST] [WITHHASH]",
                           summary: "Answers with the places inside a circle or a box."),
        "GEORADIUS": Entry(group: "geo", since: "3.2.0", syntax: "key longitude latitude radius <M | KM | FT | MI> [WITHCOORD] [WITHDIST] [WITHHASH] [COUNT count [ANY]] [ASC | DESC]",
                           summary: "Answers with the places within a distance of a point (GEOSEARCH replaces it)."),
        // HyperLogLog
        "PFADD": Entry(group: "hyperloglog", since: "2.8.9", syntax: "key [element [element ...]]", summary: "Adds elements to a HyperLogLog, which estimates how many different elements it has seen."),
        "PFCOUNT": Entry(group: "hyperloglog", since: "2.8.9", syntax: "key [key ...]", summary: "Answers with the estimated number of different elements."),
        "PFMERGE": Entry(group: "hyperloglog", since: "2.8.9", syntax: "destkey [sourcekey [sourcekey ...]]", summary: "Merges HyperLogLogs into one."),
        // Bitmaps
        "SETBIT": Entry(group: "bitmap", since: "2.2.0", syntax: "key offset value", summary: "Sets or clears one bit of a key’s value."),
        "GETBIT": Entry(group: "bitmap", since: "2.2.0", syntax: "key offset", summary: "Answers with one bit of a key’s value."),
        "BITCOUNT": Entry(group: "bitmap", since: "2.6.0", syntax: "key [start end [BYTE | BIT]]", summary: "Counts the bits set in a key’s value."),
        "BITPOS": Entry(group: "bitmap", since: "2.8.7", syntax: "key bit [start [end [BYTE | BIT]]]", summary: "Answers with the position of the first bit set or clear."),
    ]
}

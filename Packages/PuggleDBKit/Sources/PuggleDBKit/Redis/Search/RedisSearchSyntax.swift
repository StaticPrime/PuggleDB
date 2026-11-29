import Foundation

// MARK: Escaping in search queries

/// The search query language’s rules for writing values into a query: which characters need a backslash, how phrases,
/// wildcard patterns and field names are written, and how index names are quoted on a command line. The visual query
/// builder, completion and hand-written queries all use these, so they agree on what a query means.
public enum RedisSearchSyntax {
    /// Whether a character must be escaped with a backslash in a term, a tag value or a field name: ASCII punctuation
    /// and whitespace (`,.<>{}[]"':;!@#$%^&*()-+=~|/\?` and spaces), which the query parser reads as syntax or as a
    /// word break. Letters, digits, the underscore and every character beyond ASCII are left as they are.
    public static func needsEscape(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return false }
        if scalar.value >= 0x80 { return false }
        if scalar.value <= 0x20 || scalar.value == 0x7F { return true }
        let byte = UInt8(scalar.value)
        if byte >= 0x30 && byte <= 0x39 { return false }
        if byte >= 0x41 && byte <= 0x5A { return false }
        if byte >= 0x61 && byte <= 0x7A { return false }
        return byte != 0x5F
    }

    /// A word written so the parser reads it as one term: each punctuation character and space gets a backslash
    /// (`hello-world` → `hello\-world`).
    public static func escapeTerm(_ text: String) -> String {
        var result = ""
        for character in text {
            if needsEscape(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    /// A tag value written for the inside of `{…}`: punctuation and spaces get a backslash, so `Border Collie` reads
    /// as one tag and `a,b` isn’t split or refused, and a `*` can’t turn the value into a prefix.
    public static func escapeTag(_ value: String) -> String {
        escapeTerm(value)
    }

    /// A phrase in double quotes, with `"` and `\` escaped: `"long walks"`.
    public static func quotePhrase(_ text: String) -> String {
        var result = "\""
        for character in text {
            if character == "\"" || character == "\\" { result.append("\\") }
            result.append(character)
        }
        return result + "\""
    }

    /// A wildcard pattern in `w'…'`, where `*` matches any run of characters and `?` any one character; `'` and `\`
    /// are escaped. Wildcard patterns need DIALECT 2 or later.
    public static func quoteWildcard(_ pattern: String) -> String {
        var result = "w'"
        for character in pattern {
            if character == "'" || character == "\\" { result.append("\\") }
            result.append(character)
        }
        return result + "'"
    }

    /// A field written as a query refers to it: `@name`, with punctuation and spaces in the name escaped
    /// (`@first\ name`).
    public static func fieldReference(_ name: String) -> String {
        "@" + escapeTerm(name)
    }

    /// The text without the backslashes that escape characters in it (`hello\-world` → `hello-world`).
    public static func unescape(_ text: String) -> String {
        var result = ""
        var escaping = false
        for character in text {
            if escaping {
                result.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        if escaping { result.append("\\") }
        return result
    }

    /// An index name written for a command line: bare when that’s safe, else in double quotes with escapes, so
    /// `RedisCommandLine.split` reads it back as the same name (`idx:dogs`, `"my index"`).
    public static func quoteIndexName(_ name: String) -> String {
        RedisCommandLine.quote(Data(name.utf8))
    }

    /// A key-name prefix written for `SCAN … MATCH`: the glob characters `*`, `?`, `[`, `]` and `\` get a backslash,
    /// then `*` is added, so only keys that start with the prefix match.
    public static func scanPattern(forPrefix prefix: String) -> String {
        var result = ""
        for character in prefix {
            if "*?[]\\".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result + "*"
    }

    /// Whether a name can be a query parameter (`$vec`): letters, digits and underscores, not empty.
    public static func isValidParameterName(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy { scalar in
            scalar.value < 0x80 && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_")
        }
    }

    /// A number written for a query or a command: `inf` and `-inf` for the infinities, no “.0” on whole numbers.
    public static func number(_ value: Double) -> String {
        if value == .infinity { return "+inf" }
        return RedisArgument.text(value)
    }
}

// MARK: Reading replies

/// Helpers for reading search replies, which come as flat key-value arrays in RESP2 and as maps in RESP3.
enum RedisSearchReplyReading {
    /// The error for a reply that lacks `what`.
    static func invalid(_ what: String) -> DatabaseError {
        .invalidReply(InvalidReplyError(field: what))
    }

    /// The pairs of a map, or of an even-length key-value array, keyed by text.
    static func pairs(_ value: RedisValue?) -> [(key: String, value: RedisValue)]? {
        guard let pairs = value?.pairs else { return nil }
        return pairs.compactMap { pair in pair.key.string.map { (key: $0, value: pair.value) } }
    }

    /// The pairs of a list that may hold valueless flags among its keys (`["identifier", "a", "SORTABLE", …]`): an
    /// element counts as a flag only where a key is expected and only when it’s one of `flags`, so a field literally
    /// named like a flag is read as the value it is.
    static func pairsAndFlags(_ elements: [RedisValue], flags: Set<String>) -> (pairs: [(key: String, value: RedisValue)], flags: [String]) {
        var pairs: [(key: String, value: RedisValue)] = []
        var found: [String] = []
        var index = 0
        while index < elements.count {
            let key = elements[index].string ?? ""
            if flags.contains(key.uppercased()) {
                found.append(key.uppercased())
                index += 1
                continue
            }
            guard index + 1 < elements.count else {
                found.append(key)
                break
            }
            pairs.append((key: key, value: elements[index + 1]))
            index += 2
        }
        return (pairs, found)
    }

    /// The value for a key among pairs, compared without regard to case.
    static func value(_ key: String, in pairs: [(key: String, value: RedisValue)]) -> RedisValue? {
        pairs.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }

    /// The value for a key among pairs, compared exactly (profiles have both `Results` and `results`).
    static func exactValue(_ key: String, in pairs: [(key: String, value: RedisValue)]) -> RedisValue? {
        pairs.first { $0.key == key }?.value
    }

    /// A list’s strings (a RESP3 set or array, or a RESP2 array).
    static func strings(_ value: RedisValue?) -> [String] {
        value?.elements?.compactMap(\.string) ?? (value?.string.map { [$0] } ?? [])
    }

    /// A number written as text, an integer or a double; nil for `nan`, `-nan` and anything else.
    static func number(_ value: RedisValue?) -> Double? {
        guard let value, let number = value.double, !number.isNaN else { return nil }
        return number
    }

    /// A whole number written as text, an integer or a double.
    static func integer(_ value: RedisValue?) -> Int64? {
        guard let value else { return nil }
        if let int = value.int { return int }
        if let number = value.double, number.isFinite, number.rounded() == number, abs(number) < 9.2e18 { return Int64(number) }
        return nil
    }

    /// A reply written out as text for display: strings as they are, numbers written out, lists in brackets.
    static func display(_ value: RedisValue) -> String {
        switch value {
        case .null: return "nil"
        case .error(let error): return error.message
        case .array(let values), .set(let values), .push(let values):
            return "[" + values.map(display).joined(separator: ", ") + "]"
        case .map(let pairs):
            return "{" + pairs.map { display($0.key) + ": " + display($0.value) }.joined(separator: ", ") + "}"
        default:
            return value.string ?? ""
        }
    }
}

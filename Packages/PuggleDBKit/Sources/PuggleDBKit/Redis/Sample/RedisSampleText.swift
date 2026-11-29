import Foundation

/// Text helpers the sample server shares: Redis's glob patterns, the quoting MONITOR uses, and decoding names.
enum RedisSampleText {
    // MARK: Glob patterns

    /// Whether `name` matches a Redis glob pattern: `*` (any run of bytes), `?` (any one byte), `[abc]`, `[^abc]`,
    /// `[a-z]` (a range either way round), and `\` to take the next byte literally. Bytes are compared as bytes, or
    /// ASCII letters regardless of case when `ignoringCase`.
    static func matches(_ pattern: Data, _ name: Data, ignoringCase: Bool = false) -> Bool {
        if pattern.count == 1, pattern.first == 0x2A { return true }
        let p = [UInt8](pattern)
        let s = [UInt8](name)
        return match(p, 0, s, 0, ignoringCase, depth: 0)
    }

    /// Whether a name matches a glob pattern, both given as text.
    static func matches(_ pattern: String, _ name: String, ignoringCase: Bool = false) -> Bool {
        matches(Data(pattern.utf8), Data(name.utf8), ignoringCase: ignoringCase)
    }

    /// A byte in lowercase when case doesn't matter.
    private static func fold(_ byte: UInt8, _ ignoringCase: Bool) -> UInt8 {
        ignoringCase && byte >= 0x41 && byte <= 0x5A ? byte + 32 : byte
    }

    /// Matches from given positions, trying each length for a `*`.
    private static func match(_ p: [UInt8], _ pStart: Int, _ s: [UInt8], _ sStart: Int, _ ignoringCase: Bool, depth: Int) -> Bool {
        // Deep nesting of stars would take exponential time; a real server gives up the same way.
        guard depth < 1000 else { return false }
        var pi = pStart
        var si = sStart
        while pi < p.count {
            switch p[pi] {
            case 0x2A: // *
                while pi + 1 < p.count, p[pi + 1] == 0x2A { pi += 1 }
                if pi + 1 == p.count { return true }
                var start = si
                while start <= s.count {
                    if match(p, pi + 1, s, start, ignoringCase, depth: depth + 1) { return true }
                    start += 1
                }
                return false
            case 0x3F: // ?
                guard si < s.count else { return false }
                si += 1
                pi += 1
            case 0x5B: // [
                guard si < s.count else { return false }
                pi += 1
                let negate = pi < p.count && p[pi] == 0x5E
                if negate { pi += 1 }
                var matched = false
                let byte = fold(s[si], ignoringCase)
                while pi < p.count {
                    if p[pi] == 0x5C, pi + 1 < p.count {
                        pi += 1
                        if fold(p[pi], ignoringCase) == byte { matched = true }
                        pi += 1
                    } else if p[pi] == 0x5D {
                        break
                    } else if pi + 2 < p.count, p[pi + 1] == 0x2D {
                        var low = fold(p[pi], ignoringCase)
                        var high = fold(p[pi + 2], ignoringCase)
                        if low > high { swap(&low, &high) }
                        if byte >= low, byte <= high { matched = true }
                        pi += 3
                    } else {
                        if fold(p[pi], ignoringCase) == byte { matched = true }
                        pi += 1
                    }
                }
                if negate { matched.toggle() }
                guard matched else { return false }
                if pi < p.count { pi += 1 }
                si += 1
            case 0x5C where pi + 1 < p.count: // \x
                guard si < s.count, fold(p[pi + 1], ignoringCase) == fold(s[si], ignoringCase) else { return false }
                pi += 2
                si += 1
            default:
                guard si < s.count, fold(p[pi], ignoringCase) == fold(s[si], ignoringCase) else { return false }
                pi += 1
                si += 1
            }
        }
        return si == s.count
    }

    /// Whether a pattern has a glob character that isn't escaped, so it can match more than one name.
    static func hasWildcard(_ pattern: Data) -> Bool {
        var escaped = false
        for byte in pattern {
            if escaped {
                escaped = false
            } else if byte == 0x5C {
                escaped = true
            } else if byte == 0x2A || byte == 0x3F || byte == 0x5B {
                return true
            }
        }
        return false
    }

    // MARK: Quoting

    /// Bytes in double quotes as MONITOR and the slow log's tools write them: printable ASCII as is, `\\`, `\"`, `\n`,
    /// `\r`, `\t`, `\a`, `\b`, and `\xHH` for every other byte.
    static func quoted(_ data: Data) -> String {
        var result = "\""
        for byte in data {
            switch byte {
            case 0x5C: result += "\\\\"
            case 0x22: result += "\\\""
            case 0x0A: result += "\\n"
            case 0x0D: result += "\\r"
            case 0x09: result += "\\t"
            case 0x07: result += "\\a"
            case 0x08: result += "\\b"
            case 0x20...0x7E: result.unicodeScalars.append(Unicode.Scalar(byte))
            default: result += String(format: "\\x%02x", byte)
            }
        }
        return result + "\""
    }

    /// Bytes as text for messages (bytes that aren't UTF-8 become U+FFFD).
    static func string(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
}

import Foundation

/// A key-name pattern as `SCAN … MATCH` reads it, as bytes. `*` matches any run of bytes (none too), `?` any one byte,
/// `[abc]`, `[a-z]` and `[^a]` one byte from (or not from) a set, and a backslash makes the byte after it literal. A
/// pattern with no unescaped `*`, `?` or `[` names one key exactly; the key list then looks that key up instead of
/// scanning for it.
public struct RedisPattern: Hashable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
    /// The pattern as the server reads it.
    public var bytes: Data

    public init(_ bytes: Data) { self.bytes = bytes }

    /// Reads a pattern as it’s typed: UTF-8 text in which `\xHH` stands for the byte HH, so keys whose names aren’t
    /// UTF-8 can be found, and every other backslash escape is kept for the pattern (`\*` matches a star). A byte
    /// written `\xHH` is always literal: `\x2a` matches a star, not any run of bytes.
    public init(text: String) {
        let input = Array(text.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        var index = 0
        while index < input.count {
            let byte = input[index]
            guard byte == Self.backslash, index + 1 < input.count else {
                output.append(byte)
                index += 1
                continue
            }
            if input[index + 1] == Self.letterX, index + 3 < input.count,
               let high = Self.hexValue(input[index + 2]), let low = Self.hexValue(input[index + 3]) {
                let value = high << 4 | low
                if Self.isSpecial(value) { output.append(Self.backslash) }
                output.append(value)
                index += 4
            } else {
                output.append(byte)
                output.append(input[index + 1])
                index += 2
            }
        }
        bytes = Data(output)
    }

    public init(stringLiteral value: String) { self.init(text: value) }

    /// Every key: `*`.
    public static let all = RedisPattern(Data([star]))

    /// The pattern that matches exactly this name: `*`, `?`, `[`, `]` and `\` get a backslash before them.
    public static func literal(_ name: RedisKey) -> RedisPattern { literal(name.bytes) }

    /// The pattern that matches exactly these bytes.
    public static func literal(_ name: Data) -> RedisPattern { RedisPattern(Data(escaped(name))) }

    /// The pattern for every key that starts with `prefix`: the prefix escaped, then `*`, so `user:[1]` gives
    /// `user:\[1\]*`.
    public static func prefix(_ prefix: Data) -> RedisPattern {
        RedisPattern(Data(escaped(prefix) + [star]))
    }

    /// Whether it has an unescaped `*`, `?` or `[`, so it can match more than one name.
    public var isGlob: Bool {
        bytes.withUnsafeBytes { pattern in
            var index = 0
            while index < pattern.count {
                switch pattern[index] {
                case Self.backslash: index += 2
                case Self.star, Self.question, Self.open: return true
                default: index += 1
                }
            }
            return false
        }
    }

    /// The one name it matches, when it isn’t a glob: its escapes taken out (`user\:1` is the key `user:1`).
    public var exactName: RedisKey? {
        guard !isGlob else { return nil }
        let pattern = Array(bytes)
        var name: [UInt8] = []
        name.reserveCapacity(pattern.count)
        var index = 0
        while index < pattern.count {
            if pattern[index] == Self.backslash, index + 1 < pattern.count {
                name.append(pattern[index + 1])
                index += 2
            } else {
                name.append(pattern[index])
                index += 1
            }
        }
        return RedisKey(Data(name))
    }

    /// Whether it matches every key: `*` (or several stars).
    public var matchesEverything: Bool {
        !bytes.isEmpty && bytes.allSatisfy { $0 == Self.star }
    }

    /// Whether a key’s name matches, as the server decides it: byte by byte, minding case.
    public func matches(_ key: RedisKey) -> Bool { matches(key.bytes) }

    /// Whether a name matches, as the server decides it.
    public func matches(_ name: Data) -> Bool {
        bytes.withUnsafeBytes { pattern in
            name.withUnsafeBytes { string in Self.match(pattern, string) }
        }
    }

    /// The pattern as text to show and edit: UTF-8 as it is, other bytes and control characters as `\xHH`. Reading the
    /// text back with `init(text:)` gives a pattern that matches the same keys.
    public var text: String {
        let pattern = Array(bytes)
        if let plain = String(bytes: pattern, encoding: .utf8), !plain.unicodeScalars.contains(where: Self.isControl),
           !Self.hasHexLookalike(pattern) {
            return plain
        }
        var result = ""
        var index = 0
        while index < pattern.count {
            let byte = pattern[index]
            if byte == Self.backslash, index + 1 < pattern.count {
                let next = pattern[index + 1]
                if next == Self.letterX, index + 3 < pattern.count, Self.hexValue(pattern[index + 2]) != nil, Self.hexValue(pattern[index + 3]) != nil {
                    // `\x` here is an escaped x, which needs no escape; shown with one, it would read as a byte.
                    index += 1
                    continue
                }
                if next < 0x80, next >= 0x20, next != 0x7F {
                    result += "\\" + String(UnicodeScalar(next))
                    index += 2
                    continue
                }
                if next >= 0x80, Self.scalar(in: pattern, at: index + 1) != nil {
                    result += "\\"
                    index += 1
                    continue
                }
                // The escaped byte is shown as `\xHH`, which is literal already.
                index += 1
                continue
            }
            if let (scalar, length) = Self.scalar(in: pattern, at: index), !Self.isControl(scalar) {
                result.unicodeScalars.append(scalar)
                index += length
            } else {
                result += String(format: "\\x%02x", byte)
                index += 1
            }
        }
        return result
    }

    /// The pattern as text, as `text` writes it.
    public var description: String { text }

    // MARK: Matching

    static let star: UInt8 = 0x2A
    static let question: UInt8 = 0x3F
    static let open: UInt8 = 0x5B
    static let close: UInt8 = 0x5D
    static let backslash: UInt8 = 0x5C
    static let caret: UInt8 = 0x5E
    static let dash: UInt8 = 0x2D
    static let letterX: UInt8 = 0x78

    /// Whether a byte means something in a pattern.
    static func isSpecial(_ byte: UInt8) -> Bool {
        byte == star || byte == question || byte == open || byte == close || byte == backslash
    }

    /// Bytes with a backslash before each one that means something in a pattern.
    static func escaped(_ bytes: Data) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count + 4)
        for byte in bytes {
            if isSpecial(byte) { result.append(backslash) }
            result.append(byte)
        }
        return result
    }

    /// Glob matching as the server does it (stars backtrack to the last one seen), on raw bytes.
    static func match(_ pattern: UnsafeRawBufferPointer, _ string: UnsafeRawBufferPointer) -> Bool {
        var p = 0
        var s = 0
        var starAt = -1
        var starMatch = 0
        while s < string.count {
            if p < pattern.count {
                if pattern[p] == star {
                    while p < pattern.count, pattern[p] == star { p += 1 }
                    if p == pattern.count { return true }
                    starAt = p
                    starMatch = s
                    continue
                }
                let (matched, next) = matchOne(pattern, at: p, byte: string[s])
                if matched {
                    p = next
                    s += 1
                    continue
                }
            }
            guard starAt >= 0 else { return false }
            starMatch += 1
            s = starMatch
            p = starAt
        }
        while p < pattern.count, pattern[p] == star { p += 1 }
        return p == pattern.count
    }

    /// Whether the single-byte element of the pattern at `index` (`?`, a set, an escape or a plain byte) matches
    /// `byte`, and where the element after it starts.
    static func matchOne(_ pattern: UnsafeRawBufferPointer, at index: Int, byte: UInt8) -> (Bool, Int) {
        switch pattern[index] {
        case question:
            return (true, index + 1)
        case backslash where index + 1 < pattern.count:
            return (pattern[index + 1] == byte, index + 2)
        case open:
            var i = index + 1
            let negated = i < pattern.count && pattern[i] == caret
            if negated { i += 1 }
            var matched = false
            while true {
                if i >= pattern.count { break }
                let current = pattern[i]
                if current == backslash, i + 1 < pattern.count {
                    if pattern[i + 1] == byte { matched = true }
                    i += 2
                } else if current == close {
                    i += 1
                    break
                } else if i + 2 < pattern.count, pattern[i + 1] == dash {
                    let low = min(current, pattern[i + 2])
                    let high = max(current, pattern[i + 2])
                    if byte >= low, byte <= high { matched = true }
                    i += 3
                } else {
                    if current == byte { matched = true }
                    i += 1
                }
            }
            return (matched != negated, i)
        default:
            return (pattern[index] == byte, index + 1)
        }
    }

    // MARK: Text

    static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F
    }

    /// Whether the bytes hold an escaped `\x` followed by two hex digits, which shown as is would read back as a byte.
    static func hasHexLookalike(_ bytes: [UInt8]) -> Bool {
        var index = 0
        while index + 3 < bytes.count {
            if bytes[index] == backslash {
                if bytes[index + 1] == letterX, hexValue(bytes[index + 2]) != nil, hexValue(bytes[index + 3]) != nil { return true }
                index += 2
            } else {
                index += 1
            }
        }
        return false
    }

    /// The Unicode scalar whose UTF-8 starts at `index`, and its length in bytes; nil when the bytes there aren’t UTF-8.
    static func scalar(in bytes: [UInt8], at index: Int) -> (Unicode.Scalar, Int)? {
        let first = bytes[index]
        let length: Int
        switch first {
        case 0x00...0x7F: return (Unicode.Scalar(first), 1)
        case 0xC2...0xDF: length = 2
        case 0xE0...0xEF: length = 3
        case 0xF0...0xF4: length = 4
        default: return nil
        }
        guard index + length <= bytes.count,
              let text = String(bytes: bytes[index..<(index + length)], encoding: .utf8),
              let scalar = text.unicodeScalars.first else { return nil }
        return (scalar, length)
    }
}

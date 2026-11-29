import Foundation
import Testing
@testable import PuggleDBKit

/// Key-name patterns: escaping names, reading `\xHH`, telling exact names from globs, and matching as the server does.
@Suite("Redis key patterns", .timeLimit(.minutes(1)))
struct RedisPatternTests {
    private func bytes(_ pattern: RedisPattern) -> [UInt8] { Array(pattern.bytes) }

    @Test("A literal name escapes every byte that means something in a pattern: catches a folder named user[1] deleting user1 too")
    func literalEscapes() {
        #expect(RedisPattern.literal(RedisKey(#"a*b?[c]\d"#)).bytes == Data(#"a\*b\?\[c\]\\d"#.utf8))
        #expect(RedisPattern.literal(RedisKey("user:1")).bytes == Data("user:1".utf8))
        #expect(RedisPattern.prefix(Data("user:[1]".utf8)).text == #"user:\[1\]*"#)
        #expect(RedisPattern.literal(RedisKey(#"a*b?[c]\d"#)).exactName == RedisKey(#"a*b?[c]\d"#))
    }

    @Test("Unescaped *, ? and [ make a glob, escaped ones don’t: catches user\\* scanning everything that starts with user", arguments: [
        ("user:*", true), (#"user\*"#, false), ("a?c", true), ("a[", true), ("a]", false), ("plain", false), (#"a\[b\]"#, false),
        (#"trailing\"#, false), (#"\\*"#, true),
    ])
    func globs(_ text: String, _ isGlob: Bool) {
        #expect(RedisPattern(text: text).isGlob == isGlob)
    }

    @Test("An exact name drops its escapes: catches the lookup asking for user\\:1 instead of user:1")
    func exactNames() {
        #expect(RedisPattern(text: #"user\:1"#).exactName == RedisKey("user:1"))
        #expect(RedisPattern(text: #"a\*b"#).exactName == RedisKey("a*b"))
        #expect(RedisPattern(text: #"a\\b"#).exactName == RedisKey(#"a\b"#))
        #expect(RedisPattern(text: #"end\"#).exactName == RedisKey(#"end\"#))
        #expect(RedisPattern(text: "user:*").exactName == nil)
    }

    @Test("\\xHH stands for a byte, kept literal when it means something: catches binary keys that can’t be filtered")
    func hexEscapes() {
        #expect(bytes(RedisPattern(text: #"\xff\x00ab"#)) == [0xFF, 0x00, 0x61, 0x62])
        #expect(bytes(RedisPattern(text: #"\x2a"#)) == [0x5C, 0x2A])
        #expect(RedisPattern(text: #"\x2a"#).exactName == RedisKey("*"))
        #expect(bytes(RedisPattern(text: #"a\x4"#)) == Array(#"a\x4"#.utf8))
        #expect(bytes(RedisPattern(text: #"\\x41"#)) == Array(#"\\x41"#.utf8))
        #expect(RedisPattern(text: #"\xFF*"#).isGlob)
    }

    @Test("Text reads back to a pattern that matches the same keys: catches binary patterns garbled in the search field", arguments: [
        Data([0xFF, 0x2A, 0x00]), Data("plain:*".utf8), Data(#"a\x41"#.utf8), Data([0x5C, 0xFF, 0x41]), Data("tab\there".utf8), Data(#"\\x41"#.utf8),
        Data("café:*".utf8),
    ])
    func textRoundTrips(_ original: Data) {
        let pattern = RedisPattern(original)
        let reread = RedisPattern(text: pattern.text)
        for name in [Data([0xFF, 0x41, 0x00]), Data("plain:1".utf8), Data("ax41".utf8), Data("A".utf8), Data([0xFF, 0x41]), Data("tab\there".utf8),
                     Data(#"\x41"#.utf8), Data("café:x".utf8), Data([0xFF, 0x2A, 0x00])] {
            #expect(reread.matches(name) == pattern.matches(name), "\(pattern.text) on \(RedisKey(name).text)")
        }
    }

    @Test("Matching follows the server’s glob rules: catches the key list adding a new key the filter doesn’t match", arguments: [
        ("*", "", true), ("*", "abc", true), ("a*", "abc", true), ("a*c", "abbbc", true), ("a*c", "abcd", false), ("*:cart", "user:1:cart", true),
        ("h?llo", "hello", true), ("h?llo", "hllo", false), ("h[ae]llo", "hello", true), ("h[ae]llo", "hillo", false),
        ("h[^e]llo", "hallo", true), ("h[^e]llo", "hello", false), ("h[a-c]llo", "hbllo", true), ("h[c-a]llo", "hbllo", true),
        ("h[a-c]llo", "hdllo", false), (#"a\*b"#, "a*b", true), (#"a\*b"#, "axb", false), (#"[\]]"#, "]", true), ("[ab", "a", true),
        ("a*b*c", "aXbYc", true), ("a*b*c", "aXbY", false), ("", "", true), ("", "a", false), ("**", "anything", true),
        ("user:[0-9]*", "user:7x", true), ("User:*", "user:1", false), (#"end\"#, #"end\"#, true),
    ])
    func matching(_ pattern: String, _ name: String, _ expected: Bool) {
        #expect(RedisPattern(text: pattern).matches(Data(name.utf8)) == expected)
    }

    @Test("Matching works on bytes that aren’t UTF-8: catches binary keys never matching")
    func binaryMatching() {
        let pattern = RedisPattern(text: #"\xff\xfe*"#)
        #expect(pattern.matches(Data([0xFF, 0xFE, 0x01])))
        #expect(!pattern.matches(Data([0xFF, 0x01])))
        #expect(RedisPattern(Data([0x5B, 0x80, 0x2D, 0xFF, 0x5D])).matches(Data([0x90])))
    }

    @Test("Only stars match everything: catches MATCH being dropped for a real pattern")
    func everything() {
        #expect(RedisPattern.all.matchesEverything)
        #expect(RedisPattern(text: "***").matchesEverything)
        #expect(!RedisPattern(text: "*a").matchesEverything)
        #expect(!RedisPattern(text: "").matchesEverything)
    }

    @Test("A filter matches a key by pattern and type, ignoring the type’s case: catches a new hash left out of a hash filter")
    func filterMatching() {
        let filter = RedisKeyFilter(pattern: "user:*", type: .hash)
        #expect(filter.matches(RedisKey("user:1"), type: .hash))
        #expect(filter.matches(RedisKey("user:1"), type: RedisKeyType(rawValue: "HASH")))
        #expect(!filter.matches(RedisKey("user:1"), type: .string))
        #expect(!filter.matches(RedisKey("order:1"), type: .hash))
        #expect(RedisKeyFilter(pattern: "user:*").isFiltering)
        #expect(!RedisKeyFilter.all.isFiltering)
        #expect(RedisKeyFilter(type: .set).isFiltering)
    }
}

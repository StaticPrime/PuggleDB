import Foundation
import Testing
@testable import PuggleDBKit

/// Java’s object serialization read against what a JDK wrote, without loading any class.
@Suite("Redis Java serialization", .timeLimit(.minutes(1)))
struct RedisJavaSerialTests {
    private func decode(_ name: String) throws -> RedisJSONNode {
        try RedisJavaSerial.decode(try RedisFormatFixtures.bytes("Java/" + name))
    }

    @Test("An object shows its class and every serializable class’s fields, superclass first, primitives before objects")
    func object() throws {
        let person = try decode("person.ser")
        #expect(person.children.map(\.label) == ["@class", "species", "active", "age", "flags", "id", "initial", "level", "ratio", "score", "address",
                                                 "avatar", "born", "favorite", "name", "nicknames", "numbers", "scores", "tags"])
        #expect(person["@class"] == .string("Fixtures$Person"))
        #expect(person["species"] == .string("dog"))
        #expect(person["active"] == .bool(true))
        #expect(person["age"] == .number("3"))
        #expect(person["flags"] == .number("7"))
        #expect(person["id"] == .number("1234567890123"))
        #expect(person["initial"] == .string("B"))
        #expect(person["level"] == .number("-2"))
        #expect(person["ratio"] == .number("0.25"))
        #expect(person["score"] == .number("9.5"))
        #expect(person["address"] == .object([.init("@class", .string("Fixtures$Address")), .init("zip", .number("12345")), .init("city", .string("Montréal"))]))
        #expect(person["avatar"] == .string("\u{1}\u{2}" + #"\xff"#))
        #expect(person["born"] == .string("2023-11-14T22:13:20.123Z"))
        #expect(person["favorite"] == .string("GREEN"))
        #expect(person["nicknames"] == .array([.string("Bis"), .string("Cuit")]))
        #expect(person["numbers"] == .array([.number("1"), .number("2"), .number("3")]))
        #expect(person["scores"] == .object([.init("fetch", .number("10")), .init("nap", .number("99"))]))
        #expect(person["tags"] == .array([.string("pug"), .string("nap")]))
        #expect(person["secret"] == nil)
    }

    @Test("Lists, sets and maps show as arrays and objects, whatever class holds them: catches a collection shown as its internals")
    func collections() throws {
        let node = try decode("collections.ser")
        let expected: [(String, RedisJSONNode)] = [
            ("arrayList", .array([.number("1"), .string("two")])), ("linkedList", .array([.string("a"), .string("b")])),
            ("hashSet", .array([.number("1"), .number("2"), .number("3")])), ("linkedHashSet", .array([.string("z"), .string("a")])),
            ("treeSet", .array([.string("a"), .string("b")])), ("treeMap", .object([.init("a", .number("1")), .init("b", .number("2"))])),
            ("hashMap", .object([.init("k", .string("v"))])), ("hashtable", .object([.init("t", .number("1"))])),
            ("arrayDeque", .array([.number("1"), .number("2")])), ("vector", .array([.string("v")])), ("unmodifiable", .array([.string("u")])),
            ("singleton", .array([.string("s")])), ("emptyMap", .object([])), ("asList", .array([.string("p"), .string("q")])),
            ("listOf", .array([.number("1"), .number("2")])), ("mapOf", .object([.init("m", .number("1"))])), ("enumMap", .object([.init("RED", .number("1"))])),
            ("properties", .object([.init("key", .string("value"))])), ("concurrent", .object([.init("c", .number("1"))])),
            ("priorityQueue", .array([.number("1"), .number("3"), .number("2")])), ("copyOnWrite", .array([.string("w")])),
        ]
        #expect(node.children.map(\.label) == expected.map(\.0))
        for (name, value) in expected { #expect(node[name] == value, "\(name)") }
    }

    @Test("Dates, times, durations and UUIDs show as text the way Java writes them")
    func dates() throws {
        #expect(try decode("dates.ser") == .array([
            "2023-11-14T22:13:20.123Z", "2023-11-14T22:13:20.123456789Z", "2023-11-14T22:13:20.123Z", "2026-11-28", "16:05:09.250", "10:15",
            "2026-11-28T16:05:09", "2026-11-28T16:05+01:00[Europe/Paris]", "2026-11-28T16:05:09-05:00", "PT8H6M12.345S", "PT-0.5S", "P1Y2M3D", "2026",
            "2026-11", "--11-28", "+05:30", "123e4567-e89b-12d3-a456-426614174000",
        ].map { .string($0) }))
    }

    @Test("Boxed numbers, BigInteger and BigDecimal show as numbers with every digit")
    func numbers() throws {
        #expect(try decode("numbers.ser") == .array([
            .number("42"), .number("-7"), .number("2.5"), .number("1.5"), .number("3"), .number("-1"), .bool(true), .string("z"),
            .number("123456789012345678901234567890"), .number("-98765432109876543210"), .number("12345.6789"), .number("-0.0001"), .number("0"),
        ]))
    }

    @Test("Objects that refer back to themselves show where they recur, and shared ones show each time")
    func references() throws {
        #expect(try decode("cycle.ser") == .object([
            .init("@class", .string("Fixtures$Node")), .init("name", .string("a")),
            .init("next", .object([.init("@class", .string("Fixtures$Node")), .init("name", .string("b")),
                                   .init("next", .object([.init("@recursive", .string("Fixtures$Node"))]))])),
        ]))
        #expect(try decode("shared.ser") == .array([.array([.string("x")]), .array([.string("x")])]))
    }

    @Test("Strings, enums, arrays, several contents and block data read")
    func contents() throws {
        #expect(try decode("string.ser") == .string("Hello, Java"))
        #expect(try decode("unicode.ser") == .string("nul\u{0} and 🐶 café"))
        #expect(try decode("enum.ser") == .string("RED"))
        #expect(try decode("array.ser") == .array([.array([.string("a"), .string("b")]), .array([.string("c")])]))
        #expect(try decode("two-objects.ser") == .array([.string("first"), .number("2")]))
        #expect(try decode("block-data.ser") == .array([.object([.init("@data", .string("00000007"))]), .string("after")]))
    }

    @Test("What a class’s own writeObject or writeExternal wrote shows as its data")
    func customData() throws {
        #expect(try decode("externalizable.ser") == .object([.init("@class", .string("Fixtures$Point")), .init("@data", .array([.string("0000000300000004")]))]))
        #expect(try decode("custom.ser") == .object([.init("@class", .string("Fixtures$Custom")), .init("count", .number("2")),
                                                     .init("@data", .array([.string("0000002a"), .string("extra")]))]))
    }

    @Test("Java’s modified UTF-8 reads NUL and characters beyond U+FFFF")
    func modifiedUTF8() {
        #expect(RedisJavaSerial.modifiedUTF8([0x61, 0xC0, 0x80, 0x62]) == "a\u{0}b")
        #expect(RedisJavaSerial.modifiedUTF8([0xED, 0xA0, 0xBD, 0xED, 0xB0, 0xB6]) == "🐶")
        #expect(RedisJavaSerial.modifiedUTF8([0xC3, 0xA9]) == "é")
        #expect(RedisJavaSerial.modifiedUTF8([0xFF]) == "\u{FFFD}")
    }

    @Test("Durations are written the way java.time.Duration writes them")
    func durations() {
        #expect(RedisJavaSerial.duration(seconds: 0, nanos: 0) == "PT0S")
        #expect(RedisJavaSerial.duration(seconds: 3600, nanos: 0) == "PT1H")
        #expect(RedisJavaSerial.duration(seconds: 61, nanos: 0) == "PT1M1S")
        #expect(RedisJavaSerial.duration(seconds: -1, nanos: 500_000_000) == "PT-0.5S")
        #expect(RedisJavaSerial.duration(seconds: -2, nanos: 999_000_000) == "PT-1.001S")
        #expect(RedisJavaSerial.duration(seconds: 0, nanos: 1) == "PT0.000000001S")
        #expect(RedisJavaSerial.duration(seconds: -3661, nanos: 0) == "PT-1H-1M-1S")
    }

    @Test("Bytes that aren’t a Java stream are refused with the reason", arguments: [
        ([UInt8](), "it doesn’t start with the Java serialization magic number (AC ED)"),
        ([0xAC, 0xED, 0x00, 0x04], "it’s version 4 of Java serialization, not 5"),
        ([0xAC, 0xED, 0x00, 0x05], "the stream is empty"),
        ([0xAC, 0xED, 0x00, 0x05, 0x74, 0x00, 0x05, 0x61], "a string is longer than the bytes left"),
        ([0xAC, 0xED, 0x00, 0x05, 0x71, 0x00, 0x7E, 0x00, 0x09], "a reference at offset 4 points to nothing"),
        ([0xAC, 0xED, 0x00, 0x05, 0x42], "byte 0x42 at offset 4 isn’t part of a Java serialization stream"),
        ([0xAC, 0xED, 0x00, 0x05, 0x78], "block data ends at offset 4 where none started"),
    ] as [([UInt8], String)])
    func problems(_ bytes: [UInt8], _ reason: String) {
        #expect(throws: RedisFormatProblem(reason)) { try RedisJavaSerial.decode(bytes) }
    }

    @Test("A string reference resolves to the string, and a reference’s handle is read past: catches the stream read out of step after a reference")
    func stringReferences() throws {
        // Two contents: the string “pug”, then a reference to handle 0 (the same string).
        let bytes: [UInt8] = [0xAC, 0xED, 0x00, 0x05, 0x74, 0x00, 0x03, 0x70, 0x75, 0x67, 0x71, 0x00, 0x7E, 0x00, 0x00, 0x74, 0x00, 0x01, 0x21]
        #expect(try RedisJavaSerial.decode(bytes) == .array([.string("pug"), .string("pug"), .string("!")]))
    }

    @Test("The Java format shows trees and can’t be edited, and other bytes show as text")
    func format() throws {
        let value = RedisValueFormat.javaSerialized.decode(try RedisFormatFixtures.data("Java/string.ser"))
        #expect(value.content == .tree(.string("Hello, Java")))
        #expect(!value.isEditable)
        #expect(RedisValueFormat.javaSerialized.decode(Data("plain".utf8)).failure?.rawText == "plain")
    }
}

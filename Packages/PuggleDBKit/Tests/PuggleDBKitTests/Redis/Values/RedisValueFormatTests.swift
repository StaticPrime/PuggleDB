import Foundation
import Testing
@testable import PuggleDBKit

/// The format menu and each format’s reading, editing and saving, with the round trips editing depends on.
@Suite("Redis value formats", .timeLimit(.minutes(1)))
struct RedisValueFormatTests {
    // MARK: The menu

    @Test("The menu lists the fourteen formats in order, grouped, with names")
    func menu() {
        #expect(RedisValueFormat.menuOrder == [.unicode, .ascii, .binary, .hex, .json, .markdown, .messagePack, .pickle, .protobuf, .phpSerialized,
                                               .javaSerialized, .vector32, .vector64, .timestamp])
        #expect(RedisValueFormat.menuGroups.flatMap { $0 } == RedisValueFormat.menuOrder)
        #expect(RedisValueFormat.menuOrder.map(\.displayName) == ["Unicode", "ASCII", "Binary", "Hex", "JSON", "Markdown", "MessagePack", "Pickle",
                                                                  "Protobuf", "PHP Serialized", "Java Serialized", "32-bit Float Vector",
                                                                  "64-bit Float Vector", "Timestamp to Date"])
        #expect(Set(RedisValueFormat.allCases.filter(\.isEditable)) == [.unicode, .ascii, .json, .markdown, .messagePack, .phpSerialized, .timestamp])
        #expect(Set(RedisValueFormat.allCases.filter(\.showsTree)) == [.json, .messagePack, .pickle, .protobuf, .phpSerialized, .javaSerialized,
                                                                       .vector32, .vector64])
        #expect(RedisValueFormat(rawValue: "phpSerialized") == .phpSerialized)
    }

    // MARK: Text formats

    @Test("Unicode shows UTF-8 and saves it back exactly, byte order mark and line endings included")
    func unicode() throws {
        let data = Data("\u{FEFF}line one\r\nline two ☕".utf8)
        let value = RedisValueFormat.unicode.decode(data)
        #expect(value.text == "\u{FEFF}line one\r\nline two ☕")
        #expect(try RedisValueFormat.unicode.encode(try #require(value.editText)) == data)
        #expect(RedisValueFormat.unicode.decode(Data([0x61, 0xFF])).text == "a\u{FFFD}")
        #expect(RedisValueFormat.unicode.editCheck(for: data) == .exact)
        #expect(RedisValueFormat.unicode.editCheck(for: Data([0x61, 0xFF])) == .losesBytes)
    }

    @Test("ASCII edits any bytes exactly: catches binary values that can only be edited lossily")
    func ascii() throws {
        let data = Data([0x00, 0x41, 0xFF, 0x0A, 0x5C])
        let value = RedisValueFormat.ascii.decode(data)
        #expect(value.text == #"\x00A\xff\n\\"#)
        #expect(try RedisValueFormat.ascii.encode(try #require(value.editText)) == data)
        #expect(RedisValueFormat.ascii.editCheck(for: data) == .exact)
        #expect(throws: RedisFormatError.self) { try RedisValueFormat.ascii.encode(#"bad \q"#) }
    }

    @Test("Binary and Hex show every byte and can’t be edited")
    func binaryAndHex() {
        let data = Data([0x41, 0xFF])
        #expect(RedisValueFormat.binary.decode(data).text == "01000001 11111111")
        #expect(RedisValueFormat.hex.decode(data).text == "41ff")
        #expect(!RedisValueFormat.hex.decode(data).isEditable)
        #expect(RedisValueFormat.binary.editCheck(for: data) == .notEditable)
        #expect {
            try RedisValueFormat.hex.encode("41ff")
        } throws: { ($0 as? RedisFormatError)?.kind == .unrepresentable }
    }

    @Test("Markdown shows its source for rendering and saves it as text")
    func markdown() throws {
        let value = RedisValueFormat.markdown.decode(Data("# Biscuit\n\n*pug*".utf8))
        #expect(value.content == .markdown("# Biscuit\n\n*pug*"))
        #expect(try RedisValueFormat.markdown.encode(try #require(value.editText)) == Data("# Biscuit\n\n*pug*".utf8))
        #expect(value.summary() == "# Biscuit⏎⏎*pug*")
    }

    // MARK: JSON

    @Test("JSON shows a tree, edits with four spaces and saves compactly")
    func json() throws {
        let data = Data(#"{"name":"Biscuit","id":123456789012345678901234567890,"toys":["ball"]}"#.utf8)
        let value = RedisValueFormat.json.decode(data)
        #expect(value.tree?["id"] == .number("123456789012345678901234567890"))
        #expect(value.editText == "{\n    \"name\": \"Biscuit\",\n    \"id\": 123456789012345678901234567890,\n    \"toys\": [\n        \"ball\"\n    ]\n}")
        #expect(value.copyText == value.editText)
        #expect(try RedisValueFormat.json.encode(try #require(value.editText)) == data)
        #expect(value.summary(limit: 20) == #"{"name": "Biscuit", …"#)
    }

    @Test("Compact JSON round-trips byte for byte through the editor: catches big numbers, escapes, order or duplicates changed by saving", arguments: [
        #"{"a":1,"a":2}"#, #"[123456789012345678901234567890,1.50,-0,1E+2]"#, #""é\n\/""#, #"{"z":{"y":[{},[],null,true,false]}}"#, "0",
        #""""#, #"{"emoji":"🐶","quote":"\"","back":"\\"}"#, "-1.5e-300",
    ])
    func jsonRoundTrips(_ source: String) throws {
        let data = Data(source.utf8)
        let value = RedisValueFormat.json.decode(data)
        #expect(value.failure == nil)
        #expect(try RedisValueFormat.json.encode(try #require(value.editText)) == data)
        #expect(RedisValueFormat.json.editCheck(for: data) == .exact)
    }

    @Test("Bytes that aren’t JSON show as text with the reason, and saving them asks first")
    func jsonFailures() throws {
        let value = RedisValueFormat.json.decode(Data("{\"a\":}".utf8))
        let failure = try #require(value.failure)
        #expect(failure.rawText == "{\"a\":}")
        #expect(failure.reason == "a value must come next at line 1, column 6")
        #expect(failure.message.hasPrefix("Couldn’t read the value as JSON: "))
        #expect(value.editText == "{\"a\":}")
        #expect {
            try RedisValueFormat.json.encode("{\"a\":}")
        } throws: { ($0 as? RedisFormatError)?.kind == .syntax }
        #expect(RedisValueFormat.json.editCheck(for: Data("{\"a\":}".utf8)) == .exact)
        #expect(RedisValueFormat.json.editCheck(for: Data("{ \"a\": 1 }".utf8)) == .rewrites)
    }

    // MARK: Timestamps

    @Test("Timestamps read in the unit their digits say", arguments: [
        ("1764345909", RedisTimestampUnit.seconds, "2025-11-28T16:05:09Z"),
        ("1764345909250", .milliseconds, "2025-11-28T16:05:09.250Z"),
        ("1764345909250001", .microseconds, "2025-11-28T16:05:09.250001Z"),
        ("1764345909250000001", .nanoseconds, "2025-11-28T16:05:09.250000001Z"),
        ("1764345909.5", .seconds, "2025-11-28T16:05:09.500Z"),
        ("1764345909250.25", .milliseconds, "2025-11-28T16:05:09.250250Z"),
        (" 1764345909 \n", .seconds, "2025-11-28T16:05:09Z"),
        ("-100000000", .seconds, "1966-10-31T14:13:20Z"),
        ("-100000000000", .milliseconds, "1966-10-31T14:13:20Z"),
        ("-100000000.5", .seconds, "1966-10-31T14:13:19.500Z"),
        ("9999999999999999999", .nanoseconds, "2286-11-20T17:46:39.999999999Z"),
    ])
    func timestamps(_ text: String, _ unit: RedisTimestampUnit, _ iso: String) throws {
        let value = RedisValueFormat.timestamp.decode(Data(text.utf8))
        guard case .date(let timestamp) = value.content else {
            Issue.record("\(text) didn’t read as a date")
            return
        }
        #expect(timestamp.unit == unit)
        #expect(timestamp.iso8601 == iso)
        #expect(abs(timestamp.date.timeIntervalSince1970 - (Double(timestamp.seconds) + Double(timestamp.nanoseconds) / 1e9)) < 1e-6)
        #expect(value.editText == text)
        #expect(try RedisValueFormat.timestamp.encode(text) == Data(text.utf8))
    }

    @Test("Numbers that aren’t timestamps show as text: catches eleven-digit numbers or leading zeros read as dates", arguments: [
        "17643459090", "0176434590", "1764345909.", "+1764345909", "1764345909e3", "abc", "", "176434590", "-1764345909", "1.5", "0x6929DA15",
    ])
    func notTimestamps(_ text: String) {
        let value = RedisValueFormat.timestamp.decode(Data(text.utf8))
        #expect(value.failure != nil)
        #expect(value.failure?.rawText == text)
        #expect(value.editText == text)
    }

    // MARK: Vectors

    @Test("Vectors read little-endian floats, and text stays text")
    func vectors() throws {
        var bytes: [UInt8] = []
        for value: Float in [1.5, -0.25, 0, 3.4028235e38] { withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes += $0 } }
        let value = RedisValueFormat.vector32.decode(Data(bytes))
        #expect(value.tree == .array([.number("1.5"), .number("-0.25"), .number("0.0"), .number("3.4028235e+38")]))
        #expect(!value.isEditable)
        var doubles: [UInt8] = []
        for value: Double in [0.1, -1e300] { withUnsafeBytes(of: value.bitPattern.littleEndian) { doubles += $0 } }
        #expect(RedisValueFormat.vector64.decode(Data(doubles)).tree == .array([.number("0.1"), .number("-1e+300")]))
        #expect(RedisValueFormat.vector32.decode(Data("plain text".utf8)).text == "plain text")
        #expect(RedisValueFormat.vector32.decode(Data([0x00, 0x00, 0x80])).failure?.reason == "its length, 3 bytes, isn’t a multiple of 4")
        #expect(RedisValueFormat.vector64.decode(Data([0, 0, 0, 0])).failure != nil)
        var special: [UInt8] = []
        for value: Float in [.nan, -.infinity] { withUnsafeBytes(of: value.bitPattern.littleEndian) { special += $0 } }
        #expect(RedisValueFormat.vector32.decode(Data(special)).tree == .array([.number("NaN"), .number("-Infinity")]))
    }

    @Test("Hash and stream field names never read as vectors: catches binary field names shown as numbers")
    func fieldNamesStayText() {
        let bytes = Data([0x00, 0x00, 0xC0, 0x3F])
        #expect(RedisValueFormat.vector32.decode(bytes, role: .hashField).text == String(decoding: bytes, as: UTF8.self))
        #expect(RedisValueFormat.vector32.decode(bytes, role: .streamField).text != nil)
        #expect(RedisValueFormat.vector32.decode(bytes, role: .hashValue).tree == .array([.number("1.5")]))
        #expect(RedisValueFormat.vector32.decode(bytes, role: .setMember).tree != nil)
        #expect(RedisValueFormat.Role.allCases.filter(\.isFieldName) == [.hashField, .streamField])
    }

    // MARK: Compression

    @Test("A decompressed value shows decompressed and can’t be edited: catches compressed values saved back uncompressed")
    func decompressedValues() throws {
        let compressed = try RedisFormatFixtures.data("Compression/small.json.gz")
        let value = RedisValueFormat.json.decode(compressed, role: .value, compression: .gzip)
        #expect(value.decompressedFrom == .gzip)
        #expect(value.tree?["name"] == .string("Biscuit"))
        #expect(value.editText == nil)
        #expect(!value.isEditable)
        let plain = RedisValueFormat.json.decode(Data(#"{"a":1}"#.utf8), role: .value, compression: .gzip)
        #expect(plain.decompressedFrom == nil)
        #expect(plain.isEditable)
        #expect(RedisValueFormat.unicode.decode(compressed, role: .value, compression: .none).decompressedFrom == nil)
    }

    // MARK: Results

    @Test("Summaries fit a table cell")
    func summaries() {
        let value = RedisFormattedValue(format: .unicode, content: .text("first line\nsecond line"), editText: nil)
        #expect(value.summary(limit: 12) == "first line⏎s…")
        #expect(value.summary(limit: 0) == "first line⏎second line")
        let date = RedisValueFormat.timestamp.decode(Data("1764345909".utf8))
        #expect(date.summary() == "2025-11-28T16:05:09Z")
        #expect(date.copyText == "1764345909")
    }
}

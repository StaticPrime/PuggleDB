import Foundation
import Testing
@testable import PuggleDBKit

/// Escaped text for binary values, the ASCII format’s escapes, hex and bits, and the text checks.
@Suite("Redis text escaping", .timeLimit(.minutes(1)))
struct RedisTextEscapingTests {
    // MARK: Escaped text

    @Test("Escaped text keeps UTF-8 and escapes everything else, the way key names read: catches binary values shown differently from binary keys")
    func escapedText() {
        let samples: [[UInt8]] = [Array("plain".utf8), [0x61, 0xFF, 0x62], Array(#"a\xffb"#.utf8), Array("café ☕".utf8), [0xC3], [0xED, 0xA0, 0x80],
                                  [0xF0, 0x9F, 0x90, 0xB6], [0x00, 0x0A], Array(#"back\slash"#.utf8), []]
        for bytes in samples {
            #expect(RedisTextEscaping.escape(Data(bytes)) == RedisKey(Data(bytes)).text)
        }
        #expect(RedisTextEscaping.escape(Data([0x61, 0xFF, 0x62])) == #"a\xffb"#)
        #expect(RedisTextEscaping.escape(Data(#"a\b"#.utf8)) == #"a\\b"#)
        #expect(RedisTextEscaping.escape(Data("café".utf8)) == "café")
    }

    @Test("Escaped text reads back as exactly the bytes it came from: catches a byte lost or changed when a binary value is shown and copied")
    func escapedTextRoundTrips() throws {
        var random = RedisFormatTestRandom(seed: 1)
        for length in 0..<300 {
            let bytes = Data(random.bytes(length % 40))
            let text = RedisTextEscaping.escape(bytes)
            #expect(RedisTextEscaping.unescape(text) == bytes)
        }
        for byte in 0...255 {
            #expect(RedisTextEscaping.unescape(RedisTextEscaping.escape(Data([UInt8(byte)]))) == Data([UInt8(byte)]))
        }
        #expect(RedisTextEscaping.unescape(#"stray \q"#) == nil)
        #expect(RedisTextEscaping.unescape(#"cut \x4"#) == nil)
        #expect(RedisTextEscaping.unescape(#"ends \"#) == nil)
        #expect(RedisTextEscaping.unescape("no escapes, é") == Data("no escapes, é".utf8))
    }

    // MARK: ASCII

    @Test("ASCII shows printable characters and escapes the rest", arguments: [
        ([UInt8]("Hello".utf8), "Hello"),
        ([0x07, 0x08, 0x09, 0x0A, 0x0D], #"\a\b\t\n\r"#),
        ([0x5C, 0x22], #"\\\""#),
        ([0x00, 0x1F, 0x7F, 0x80, 0xFF], #"\x00\x1f\x7f\x80\xff"#),
        ([UInt8]("é".utf8), #"\xc3\xa9"#),
        ([0x0B, 0x0C], #"\x0b\x0c"#),
    ])
    func asciiEscaping(_ bytes: [UInt8], _ text: String) throws {
        #expect(RedisTextEscaping.asciiEscape(Data(bytes)) == text)
        #expect(try RedisTextEscaping.asciiUnescape(text) == Data(bytes))
    }

    @Test("Every byte survives ASCII and back: catches binary values damaged by editing them in ASCII")
    func asciiIsBinarySafe() throws {
        let everyByte = Data((0...255).map { UInt8($0) })
        #expect(try RedisTextEscaping.asciiUnescape(RedisTextEscaping.asciiEscape(everyByte)) == everyByte)
        var random = RedisFormatTestRandom(seed: 2)
        for length in 0..<200 {
            let bytes = Data(random.bytes(length))
            let text = RedisTextEscaping.asciiEscape(bytes)
            #expect(try RedisTextEscaping.asciiUnescape(text) == bytes)
            #expect(RedisTextEscaping.asciiEscape(try RedisTextEscaping.asciiUnescape(text)) == text)
        }
    }

    @Test("An escaped backslash before n stays a backslash and an n: catches escapes undone one kind at a time, which turns \\\\n into a line break")
    func asciiReadsLeftToRight() throws {
        #expect(try RedisTextEscaping.asciiUnescape(#"\\n"#) == Data([0x5C, 0x6E]))
        #expect(try RedisTextEscaping.asciiUnescape(#"\\x41"#) == Data(#"\x41"#.utf8))
        #expect(try RedisTextEscaping.asciiUnescape(#"\a"#) == Data([0x07]))
        #expect(try RedisTextEscaping.asciiUnescape(#"\xFF\xfF"#) == Data([0xFF, 0xFF]))
        #expect(try RedisTextEscaping.asciiUnescape("café \"quoted\"") == Data("café \"quoted\"".utf8))
    }

    @Test("ASCII text with a stray backslash is refused with its place: catches a Windows path saved as garbage")
    func asciiProblems() {
        for (text, column) in [(#"C:\Users"#, 3), (#"end \"#, 5), (#"\x4"#, 1), (#"ok\xZZ"#, 3)] {
            #expect {
                try RedisTextEscaping.asciiUnescape(text)
            } throws: { error in
                let problem = error as? RedisFormatError
                return problem?.format == .ascii && problem?.kind == .syntax && problem?.position?.column == column
            }
        }
        #expect {
            try RedisTextEscaping.asciiUnescape("line one\nline \\q")
        } throws: { error in
            (error as? RedisFormatError)?.position == RedisFormatError.Position(line: 2, column: 6)
        }
    }

    // MARK: Hex and bits

    @Test("Hex and bits render every byte and read back")
    func hexAndBits() {
        let bytes = Data([0x00, 0x0A, 0xFF, 0x41])
        #expect(RedisTextEscaping.hex(bytes) == "000aff41")
        #expect(RedisTextEscaping.hex(bytes, separator: " ") == "00 0a ff 41")
        #expect(RedisTextEscaping.bits(Data([0x41, 0x0A])) == "01000001 00001010")
        #expect(RedisTextEscaping.bits(Data([0x41, 0x0A]), separator: "") == "0100000100001010")
        #expect(RedisTextEscaping.data(fromHex: "00 0A ff\n41") == bytes)
        #expect(RedisTextEscaping.data(fromHex: "abc") == nil)
        #expect(RedisTextEscaping.data(fromHex: "zz") == nil)
        #expect(RedisTextEscaping.data(fromBits: "01000001 00001010") == Data([0x41, 0x0A]))
        #expect(RedisTextEscaping.data(fromBits: "0100") == nil)
        #expect(RedisTextEscaping.data(fromBits: "01000002") == nil)
        #expect(RedisTextEscaping.hex(Data()) == "")
    }

    // MARK: Checks

    @Test("Text checks tell UTF-8 and printable text from binary data: catches vectors or field names shown as the wrong thing")
    func textChecks() {
        #expect(RedisTextEscaping.isValidUTF8(Data("café ☕ 🐶".utf8)))
        #expect(RedisTextEscaping.isValidUTF8(Data([0xEF, 0xBB, 0xBF, 0x41])))
        #expect(!RedisTextEscaping.isValidUTF8(Data([0xC0, 0x80])))
        #expect(!RedisTextEscaping.isValidUTF8(Data([0xED, 0xA0, 0x80])))
        #expect(!RedisTextEscaping.isValidUTF8(Data([0xF4, 0x90, 0x80, 0x80])))
        #expect(!RedisTextEscaping.isValidUTF8(Data([0xE2, 0x82])))
        #expect(RedisTextEscaping.isPrintableText(Data("tab\tand\nlines\r".utf8)))
        #expect(RedisTextEscaping.isPrintableText(Data()))
        #expect(!RedisTextEscaping.isPrintableText(Data([0x41, 0x00])))
        #expect(!RedisTextEscaping.isPrintableText(Data([0x7F])))
        #expect(!RedisTextEscaping.isPrintableText(Data([0xC2, 0x85])))
        #expect(!RedisTextEscaping.isPrintableText(Data([0x00, 0x00, 0x80, 0x3F])))
        #expect(RedisTextEscaping.validUTF8([0xEF, 0xBB, 0xBF, 0x41]) == "\u{FEFF}A")
    }
}

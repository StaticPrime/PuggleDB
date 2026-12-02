import Foundation

// MARK: Text

/// Text in MySQL’s character sets: bytes to characters (cut at a limit without splitting a character), and whether a
/// character set can hold a text.
enum MySQLText {
    /// Text in a collation’s character set, cut at `limit` characters (nil for no limit), and whether it was cut. Bytes
    /// that aren’t text in the character set read as U+FFFD.
    static func decode(_ bytes: UnsafeRawBufferPointer, collationID: UInt16, limit: Int?) -> (text: String, isTruncated: Bool) {
        decode(bytes, encoding: MySQLCollations.encoding(for: collationID), limit: limit)
    }

    /// Text in an encoding, cut at `limit` characters.
    static func decode(_ bytes: UnsafeRawBufferPointer, encoding: MySQLTextEncoding, limit: Int?) -> (text: String, isTruncated: Bool) {
        let text: String
        switch encoding {
        case .utf8, .binary:
            text = String(decoding: bytes, as: UTF8.self)
        case .latin1:
            text = latin1(bytes)
        case .ascii:
            text = isASCII(bytes) ? String(decoding: bytes, as: UTF8.self) : String(String.UnicodeScalarView(bytes.map { $0 < 0x80 ? Unicode.Scalar($0) : "\u{FFFD}" }))
        case .bytewise:
            text = isASCII(bytes) ? String(decoding: bytes, as: UTF8.self) : String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
        case .utf16BigEndian:
            text = foundation(bytes, encoding: .utf16BigEndian)
        case .utf16LittleEndian:
            text = foundation(bytes, encoding: .utf16LittleEndian)
        case .utf32BigEndian:
            text = foundation(bytes, encoding: .utf32BigEndian)
        case .foundation(let raw):
            text = isASCII(bytes) ? String(decoding: bytes, as: UTF8.self) : foundation(bytes, encoding: String.Encoding(rawValue: raw))
        }
        // Every character takes at least a byte, so text no longer than the limit in bytes is never cut.
        guard let limit, bytes.count > limit else { return (text, false) }
        return cut(text, at: limit)
    }

    /// Text cut at `limit` Unicode scalars (MySQL’s characters), and whether it was cut. The cut moves back to the start
    /// of a grapheme cluster, so a letter never loses its accent or a flag its other half.
    static func cut(_ text: String, at limit: Int?) -> (text: String, isTruncated: Bool) {
        guard let limit, text.utf8.count > limit else { return (text, false) }
        let scalars = text.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: Swift.max(limit, 0), limitedBy: scalars.endIndex), end < scalars.endIndex else {
            return (text, false)
        }
        var boundary = end
        var steps = 0
        while boundary > scalars.startIndex, steps < 32, boundary.samePosition(in: text) == nil {
            scalars.formIndex(before: &boundary)
            steps += 1
        }
        if boundary.samePosition(in: text) == nil { boundary = end }
        return (String(scalars[..<boundary]), true)
    }

    /// Whether every byte is ASCII, checked eight bytes at a time.
    static func isASCII(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let count = bytes.count
        var index = 0
        while index + 8 <= count {
            if bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self) & 0x8080_8080_8080_8080 != 0 { return false }
            index += 8
        }
        while index < count {
            if bytes[index] >= 0x80 { return false }
            index += 1
        }
        return true
    }

    // MARK: latin1

    /// What code page 1252 (cp1252) puts at 0x80–0x9F, as MySQL’s latin1 reads it: its five unassigned bytes (0x81, 0x8D,
    /// 0x8F, 0x90, 0x9D) are the C1 controls of the same number.
    static let latin1High: [UInt32] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]

    /// latin1 bytes as text.
    static func latin1(_ bytes: UnsafeRawBufferPointer) -> String {
        if isASCII(bytes) { return String(decoding: bytes, as: UTF8.self) }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(bytes.count)
        for byte in bytes {
            let value = byte >= 0x80 && byte <= 0x9F ? latin1High[Int(byte - 0x80)] : UInt32(byte)
            scalars.append(Unicode.Scalar(value) ?? "\u{FFFD}")
        }
        return String(scalars)
    }

    /// The latin1 byte for a character; nil for a character latin1 doesn’t have.
    static func latin1Byte(_ scalar: Unicode.Scalar) -> UInt8? {
        let value = scalar.value
        if value < 0x80 || (value >= 0xA0 && value <= 0xFF) { return UInt8(value) }
        if let index = latin1High.firstIndex(of: value) { return UInt8(0x80 + index) }
        return nil
    }

    // MARK: Other encodings

    /// Bytes in a system encoding as text; bytes the encoding can’t read come out as the system’s replacement.
    private static func foundation(_ bytes: UnsafeRawBufferPointer, encoding: String.Encoding) -> String {
        let data = Data(bytes)
        if let text = String(data: data, encoding: encoding) { return text }
        var converted: NSString?
        var lossy: ObjCBool = false
        _ = NSString.stringEncoding(for: data, encodingOptions: [.suggestedEncodingsKey: [encoding.rawValue], .useOnlySuggestedEncodingsKey: true,
                                                                 .allowLossyKey: true], convertedString: &converted, usedLossyConversion: &lossy)
        return converted.map { String($0) } ?? String(decoding: bytes, as: UTF8.self)
    }

    // MARK: Holding text

    /// The first character of `text` a character set can’t hold; nil when it holds them all (or PuggleDB can’t tell).
    static func firstUnheld(in text: String, characterSet: String) -> Unicode.Scalar? {
        switch characterSet {
        case "utf8mb4", "utf16", "utf16le", "utf32", "gb18030", "binary":
            return nil
        case "utf8mb3", "utf8", "ucs2":
            return text.unicodeScalars.first { $0.value > 0xFFFF }
        case "ascii":
            return text.unicodeScalars.first { !$0.isASCII }
        case "latin1":
            return text.unicodeScalars.first { latin1Byte($0) == nil }
        default:
            guard case .foundation(let raw) = MySQLTextEncoding(characterSet: characterSet) else { return nil }
            let encoding = String.Encoding(rawValue: raw)
            if text.canBeConverted(to: encoding) { return nil }
            return text.unicodeScalars.first { !String($0).canBeConverted(to: encoding) }
        }
    }

    /// The bytes text takes in a character set (UTF-8’s count for one PuggleDB doesn’t encode).
    static func byteCount(of text: String, characterSet: String) -> Int {
        switch characterSet {
        case "latin1", "ascii", "binary": return text.unicodeScalars.count
        case "ucs2": return text.unicodeScalars.count * 2
        case "utf16", "utf16le": return text.utf16.count * 2
        case "utf32": return text.unicodeScalars.count * 4
        default:
            guard case .foundation(let raw) = MySQLTextEncoding(characterSet: characterSet), let data = text.data(using: String.Encoding(rawValue: raw)) else {
                return text.utf8.count
            }
            return data.count
        }
    }
}

// MARK: Hex

/// Binary values as `0x` and upper-case hex, and back.
enum MySQLHex {
    /// The hex digits, upper case.
    private static let digits = Array("0123456789ABCDEF".utf8)

    /// `0x…` for the bytes, cut at `limit` bytes, and whether it was cut.
    static func text(_ bytes: UnsafeRawBufferPointer, limit: Int?) -> (text: String, isTruncated: Bool) {
        var count = bytes.count
        var isTruncated = false
        if let limit, count > limit {
            count = Swift.max(limit, 0)
            isTruncated = true
        }
        let text = String(unsafeUninitializedCapacity: 2 + count * 2) { buffer in
            buffer[0] = UInt8(ascii: "0")
            buffer[1] = UInt8(ascii: "x")
            for index in 0..<count {
                buffer[2 + index * 2] = digits[Int(bytes[index] >> 4)]
                buffer[3 + index * 2] = digits[Int(bytes[index] & 0x0F)]
            }
            return 2 + count * 2
        }
        return (text, isTruncated)
    }

    /// The bytes of `0x…` text (either case, an even number of digits, spaces around allowed; `0x` alone is empty); nil
    /// for other text.
    static func bytes(_ text: String) -> [UInt8]? {
        let characters = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard characters.count >= 2, characters[0] == UInt8(ascii: "0"), characters[1] == UInt8(ascii: "x") || characters[1] == UInt8(ascii: "X"),
              characters.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(characters.count / 2 - 1)
        var index = 2
        while index < characters.count {
            guard let high = RelationalDecimalText.hexValue(characters[index]), let low = RelationalDecimalText.hexValue(characters[index + 1]) else {
                return nil
            }
            bytes.append(UInt8(high << 4 | low))
            index += 2
        }
        return bytes
    }
}

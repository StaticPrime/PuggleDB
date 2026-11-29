import Foundation

/// Text for bytes and bytes for text, losing nothing: the escaped text key names and binary strings show as, the
/// ASCII format’s escapes, hex and bits, and the checks that say whether bytes are text at all.
public enum RedisTextEscaping {
    // MARK: Escaped text

    /// The bytes as text: valid UTF-8 as it is, every other byte written `\xHH`, and each backslash doubled whenever
    /// the bytes aren’t plain UTF-8 or hold a backslash, the way key names read. `unescape` gives back exactly the
    /// same bytes, so every distinct value has a distinct text.
    public static func escape(_ data: Data) -> String {
        let bytes = [UInt8](data)
        if !bytes.contains(backslash), let text = validUTF8(bytes) { return text }
        var result = ""
        result.reserveCapacity(bytes.count + 8)
        var index = 0
        while index < bytes.count {
            // Copies the longest run that is valid UTF-8, escaping the byte that ends it.
            var end = index
            while end < bytes.count {
                let length = utf8SequenceLength(bytes, at: end)
                guard length > 0 else { break }
                end += length
            }
            if end > index {
                let run = String(decoding: bytes[index..<end], as: UTF8.self)
                result += run.replacingOccurrences(of: "\\", with: "\\\\")
            }
            if end < bytes.count {
                result += "\\x" + hexPair(bytes[end])
                index = end + 1
            } else {
                index = end
            }
        }
        return result
    }

    /// The bytes `escape` wrote this text from: `\\` is a backslash, `\xHH` a byte, and everything else is UTF-8. Nil
    /// when a backslash starts anything else, since `escape` never writes that.
    public static func unescape(_ text: String) -> Data? {
        let utf8 = Array(text.utf8)
        guard utf8.contains(backslash) else { return Data(utf8) }
        var result: [UInt8] = []
        result.reserveCapacity(utf8.count)
        var index = 0
        while index < utf8.count {
            let byte = utf8[index]
            guard byte == backslash else {
                result.append(byte)
                index += 1
                continue
            }
            guard index + 1 < utf8.count else { return nil }
            switch utf8[index + 1] {
            case backslash:
                result.append(backslash)
                index += 2
            case UInt8(ascii: "x"):
                guard index + 3 < utf8.count, let high = hexValue(utf8[index + 2]), let low = hexValue(utf8[index + 3]) else { return nil }
                result.append(high << 4 | low)
                index += 4
            default:
                return nil
            }
        }
        return Data(result)
    }

    // MARK: ASCII

    /// The bytes as printable ASCII: space through tilde as they are, except `\\` and `\"`; the bell, backspace, tab,
    /// line feed and carriage return as `\a \b \t \n \r`; and every other byte as `\xHH` in lowercase hex.
    public static func asciiEscape(_ data: Data) -> String {
        var result = ""
        result.unicodeScalars.reserveCapacity(data.count)
        for byte in data {
            switch byte {
            case 0x07: result += "\\a"
            case 0x08: result += "\\b"
            case 0x09: result += "\\t"
            case 0x0A: result += "\\n"
            case 0x0D: result += "\\r"
            case backslash: result += "\\\\"
            case UInt8(ascii: "\""): result += "\\\""
            case 0x20...0x7E: result.unicodeScalars.append(Unicode.Scalar(byte))
            default: result += "\\x" + hexPair(byte)
            }
        }
        return result
    }

    /// The bytes ASCII text stands for, reading `\a \b \t \n \r \\ \"` and `\xHH` (two hex digits in either case) as the
    /// bytes they name; any other character is its UTF-8. Throws for a backslash that starts no escape, so a stray one
    /// is never saved by accident.
    public static func asciiUnescape(_ text: String) throws(RedisFormatError) -> Data {
        let utf8 = Array(text.utf8)
        var result: [UInt8] = []
        result.reserveCapacity(utf8.count)
        var index = 0
        while index < utf8.count {
            let byte = utf8[index]
            guard byte == backslash else {
                result.append(byte)
                index += 1
                continue
            }
            let position = RedisFormatError.Position(utf8, offset: index)
            guard index + 1 < utf8.count else {
                throw RedisFormatError(format: .ascii, reason: "it ends with a lone backslash; write a backslash as \\\\", position: position)
            }
            let escape = utf8[index + 1]
            switch escape {
            case UInt8(ascii: "a"): result.append(0x07)
            case UInt8(ascii: "b"): result.append(0x08)
            case UInt8(ascii: "t"): result.append(0x09)
            case UInt8(ascii: "n"): result.append(0x0A)
            case UInt8(ascii: "r"): result.append(0x0D)
            case backslash: result.append(backslash)
            case UInt8(ascii: "\""): result.append(UInt8(ascii: "\""))
            case UInt8(ascii: "x"):
                guard index + 3 < utf8.count, let high = hexValue(utf8[index + 2]), let low = hexValue(utf8[index + 3]) else {
                    throw RedisFormatError(format: .ascii, reason: "\\x must be followed by two hexadecimal digits", position: position)
                }
                result.append(high << 4 | low)
                index += 4
                continue
            default:
                let name = escape < 0x80 ? "\\" + String(Unicode.Scalar(escape)) : "this backslash"
                throw RedisFormatError(format: .ascii, reason: "\(name) isn’t an escape; write a backslash as \\\\", position: position)
            }
            index += 2
        }
        return Data(result)
    }

    // MARK: Hex and bits

    /// Every byte as two lowercase hex digits, with `separator` between bytes ("0a1bff", or "0a 1b ff").
    public static func hex(_ data: Data, separator: String = "") -> String {
        var result = ""
        result.reserveCapacity(data.count * (2 + separator.utf8.count))
        var first = true
        for byte in data {
            if !first, !separator.isEmpty { result += separator }
            first = false
            result += hexPair(byte)
        }
        return result
    }

    /// Every byte as eight bits, most significant first, with `separator` between bytes ("01000001 00001010").
    public static func bits(_ data: Data, separator: String = " ") -> String {
        var result = ""
        result.reserveCapacity(data.count * (8 + separator.utf8.count))
        var first = true
        for byte in data {
            if !first, !separator.isEmpty { result += separator }
            first = false
            for shift in stride(from: 7, through: 0, by: -1) {
                result.unicodeScalars.append(byte >> UInt8(shift) & 1 == 1 ? "1" : "0")
            }
        }
        return result
    }

    /// The bytes hex text names: pairs of hex digits in either case, with any spaces, tabs and line breaks between
    /// them ignored. Nil for any other character or an odd number of digits.
    public static func data(fromHex text: String) -> Data? {
        var result: [UInt8] = []
        var high: UInt8?
        for byte in text.utf8 {
            if isSpace(byte) { continue }
            guard let value = hexValue(byte) else { return nil }
            if let pending = high {
                result.append(pending << 4 | value)
                high = nil
            } else {
                high = value
            }
        }
        return high == nil ? Data(result) : nil
    }

    /// The bytes bits name: groups of eight 0s and 1s, most significant first, with any spaces, tabs and line breaks
    /// ignored. Nil for any other character or a count of bits that isn’t a multiple of eight.
    public static func data(fromBits text: String) -> Data? {
        var result: [UInt8] = []
        var current: UInt8 = 0
        var count = 0
        for byte in text.utf8 {
            if isSpace(byte) { continue }
            guard byte == UInt8(ascii: "0") || byte == UInt8(ascii: "1") else { return nil }
            current = current << 1 | (byte - UInt8(ascii: "0"))
            count += 1
            if count == 8 {
                result.append(current)
                current = 0
                count = 0
            }
        }
        return count == 0 ? Data(result) : nil
    }

    // MARK: Checks

    /// Whether the bytes are valid UTF-8, so text shows them without replacing anything.
    public static func isValidUTF8(_ data: Data) -> Bool {
        isValidUTF8([UInt8](data))
    }

    /// Whether the bytes are text a person would read: valid UTF-8 with no control characters other than tab, line
    /// feed and carriage return (no NUL, no DEL, none of the C1 controls). Empty bytes count as text.
    public static func isPrintableText(_ data: Data) -> Bool {
        guard let text = validUTF8([UInt8](data)) else { return false }
        return isPrintable(text)
    }

    /// Whether text has no control characters other than tab, line feed and carriage return.
    static func isPrintable(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x09, 0x0A, 0x0D: continue
            case 0x00...0x1F, 0x7F...0x9F: return false
            default: continue
            }
        }
        return true
    }

    // MARK: Helpers

    private static let backslash = UInt8(ascii: "\\")
    private static let hexDigits = Array("0123456789abcdef".utf8)

    static func hexPair(_ byte: UInt8) -> String {
        String(decoding: [hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0F)]], as: UTF8.self)
    }

    static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// The bytes as text when they’re valid UTF-8, else nil. Exact: a byte order mark and every other character stay.
    static func validUTF8<Bytes: RandomAccessCollection<UInt8>>(_ bytes: Bytes) -> String? where Bytes.Index == Int {
        isValidUTF8(bytes) ? String(decoding: bytes, as: UTF8.self) : nil
    }

    /// Whether the bytes are valid UTF-8.
    static func isValidUTF8<Bytes: RandomAccessCollection<UInt8>>(_ bytes: Bytes) -> Bool where Bytes.Index == Int {
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if bytes[index] < 0x80 {
                index += 1
                continue
            }
            let length = utf8SequenceLength(bytes, at: index)
            guard length > 0 else { return false }
            index += length
        }
        return true
    }

    /// The length of the valid UTF-8 sequence starting at `index`, or 0 when the byte there doesn’t start one
    /// (overlong forms, surrogates and code points above U+10FFFF are invalid, as the standard says).
    static func utf8SequenceLength<Bytes: RandomAccessCollection<UInt8>>(_ bytes: Bytes, at index: Int) -> Int where Bytes.Index == Int {
        let first = bytes[index]
        func continuation(_ offset: Int, _ range: ClosedRange<UInt8> = 0x80...0xBF) -> Bool {
            index + offset < bytes.endIndex && range.contains(bytes[index + offset])
        }
        switch first {
        case 0x00...0x7F: return 1
        case 0xC2...0xDF: return continuation(1) ? 2 : 0
        case 0xE0: return continuation(1, 0xA0...0xBF) && continuation(2) ? 3 : 0
        case 0xE1...0xEC, 0xEE...0xEF: return continuation(1) && continuation(2) ? 3 : 0
        case 0xED: return continuation(1, 0x80...0x9F) && continuation(2) ? 3 : 0
        case 0xF0: return continuation(1, 0x90...0xBF) && continuation(2) && continuation(3) ? 4 : 0
        case 0xF1...0xF3: return continuation(1) && continuation(2) && continuation(3) ? 4 : 0
        case 0xF4: return continuation(1, 0x80...0x8F) && continuation(2) && continuation(3) ? 4 : 0
        default: return 0
        }
    }
}

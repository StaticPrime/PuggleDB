import Foundation

/// SQLite's binary JSON (JSONB) read back into JSON text, as `json()` would write it: each element is a header (its
/// type in the low four bits, its payload's size in the high four, or in the 1, 2, 4 or 8 big-endian bytes after it)
/// and its payload. JSON5's numbers and escapes come out as plain JSON.
enum SQLiteJSONB {
    /// The JSON text of a whole JSONB value; nil when the bytes aren't one.
    static func text(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty else { return nil }
        var output = ""
        guard let end = element(bytes, at: 0, into: &output), end == bytes.count else { return nil }
        return output
    }

    /// Writes the element at `start` and returns the index past it; nil when it's malformed.
    private static func element(_ bytes: [UInt8], at start: Int, into output: inout String) -> Int? {
        guard start < bytes.count else { return nil }
        let header = bytes[start]
        let type = header & 0x0F
        var size = Int(header >> 4)
        var payload = start + 1
        if size >= 12 {
            let count = [12: 1, 13: 2, 14: 4, 15: 8][size] ?? 0
            guard payload + count <= bytes.count else { return nil }
            var value: UInt64 = 0
            for byte in bytes[payload..<payload + count] { value = value << 8 | UInt64(byte) }
            guard value <= UInt64(bytes.count) else { return nil }
            size = Int(value)
            payload += count
        }
        let end = payload + size
        guard end <= bytes.count else { return nil }
        let content = Array(bytes[payload..<end])
        switch type {
        case 0: output += "null"
        case 1: output += "true"
        case 2: output += "false"
        case 3, 5: output += String(decoding: content, as: UTF8.self)
        case 4: output += integer5(String(decoding: content, as: UTF8.self))
        case 6: output += float5(String(decoding: content, as: UTF8.self))
        case 7, 8: output += "\"" + String(decoding: content, as: UTF8.self) + "\""
        case 9: output += "\"" + escapes5(String(decoding: content, as: UTF8.self)) + "\""
        case 10: output += quoted(String(decoding: content, as: UTF8.self))
        case 11, 12:
            output += type == 11 ? "[" : "{"
            var index = payload
            var count = 0
            while index < end {
                if count > 0 { output += type == 12 && count % 2 == 1 ? ":" : "," }
                guard let next = element(bytes, at: index, into: &output), next <= end else { return nil }
                index = next
                count += 1
            }
            guard type == 11 || count % 2 == 0 else { return nil }
            output += type == 11 ? "]" : "}"
        default: return nil
        }
        return end
    }

    /// A JSON5 integer (`0x1F`, `+5`) as JSON.
    private static func integer5(_ text: String) -> String {
        var digits = Substring(text)
        var sign = ""
        if digits.first == "+" { digits = digits.dropFirst() } else if digits.first == "-" {
            sign = "-"
            digits = digits.dropFirst()
        }
        if digits.lowercased().hasPrefix("0x"), let value = UInt64(digits.dropFirst(2), radix: 16) { return sign + String(value) }
        return sign + digits
    }

    /// A JSON5 number (`.5`, `5.`, `+1.5`, `Infinity`, `NaN`) as JSON: infinities as 9e999, as SQLite writes them, and
    /// NaN as null.
    private static func float5(_ text: String) -> String {
        var number = Substring(text)
        var sign = ""
        if number.first == "+" { number = number.dropFirst() } else if number.first == "-" {
            sign = "-"
            number = number.dropFirst()
        }
        switch number.lowercased() {
        case "infinity", "inf": return sign + "9e999"
        case "nan": return "null"
        default: break
        }
        var result = String(number)
        if result.hasPrefix(".") { result = "0" + result }
        if let dot = result.firstIndex(of: "."), result.index(after: dot) == result.endIndex || !result[result.index(after: dot)].isNumber {
            result.insert("0", at: result.index(after: dot))
        }
        return sign + result
    }

    /// A JSON5 string's body with its escapes as JSON's: `\x41` as `A`, `\'` as `'`, `\v` and `\0` as `\u` escapes,
    /// and escaped line breaks left out.
    private static func escapes5(_ text: String) -> String {
        var result = ""
        var characters = Array(text)[...]
        while let character = characters.popFirst() {
            guard character == "\\", let next = characters.popFirst() else {
                result.append(character)
                continue
            }
            switch next {
            case "x":
                let hex = String(characters.prefix(2))
                characters = characters.dropFirst(2)
                result += "\\u00" + hex
            case "'": result += "'"
            case "v": result += "\\u000b"
            case "0": result += "\\u0000"
            case "\n", "\r\n", "\r", "\u{2028}", "\u{2029}": break
            default: result += "\\" + String(next)
            }
        }
        return result
    }

    /// Text as a JSON string, with what JSON can't hold as it is escaped.
    static func quoted(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{08}": result += "\\b"
            case "\u{0C}": result += "\\f"
            default:
                if scalar.value < 0x20 { result += String(format: "\\u%04x", scalar.value) } else { result.unicodeScalars.append(scalar) }
            }
        }
        return result + "\""
    }
}

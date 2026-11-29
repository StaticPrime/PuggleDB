import Foundation

/// PHP’s `serialize` format, read into trees and written from them.
///
/// Reading takes what PHP’s `unserialize` takes, without needing any class: `N`, `b`, `i`, `d` (with `INF`, `-INF`
/// and `NAN`), `s` and `S` strings, `a` arrays (a list when its keys are 0, 1, 2… in order, else an object),
/// `O` objects as `{"@class": name, …properties}`, `C` custom-serialized objects as `{"@class": name,
/// "@serialized": data}`, `E` enum cases as `{"@enum": "Suit:Hearts"}`, and references as `{"@r": n}` and
/// `{"@R": n}`, and byte strings that aren’t UTF-8 as `{"@bytes": text}` (the bytes as `RedisTextEscaping.escape`
/// writes them). Writing turns those back into what they came from, so a canonical value round-trips byte for byte.
/// Integers keep their digits both ways, however big.
enum RedisPHPSerial {
    // MARK: Reading

    /// The value the bytes hold, which must be one serialized value (spaces and line breaks may follow).
    static func decode(_ bytes: [UInt8]) throws(RedisFormatProblem) -> RedisJSONNode {
        guard !bytes.isEmpty else { throw RedisFormatProblem("it’s empty") }
        return try RedisFormatStack.decode { (limit) throws(RedisFormatProblem) in
            var reader = Reader(input: RedisFormatBytes(bytes), limit: limit)
            let node = try reader.value(depth: 0)
            while !reader.input.isAtEnd, [0x20, 0x09, 0x0A, 0x0D].contains(reader.input.bytes[reader.input.index]) { reader.input.index += 1 }
            guard reader.input.isAtEnd else { throw RedisFormatProblem("there’s more after the end of the value, at offset \(reader.input.index)") }
            return node
        }
    }

    private struct Reader {
        var input: RedisFormatBytes
        /// How deep this reader may go.
        let limit: Int

        mutating func value(depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            try RedisFormatProblem.check(depth: depth, limit: limit)
            let offset = input.index
            let type = try input.byte()
            switch type {
            case UInt8(ascii: "N"):
                try expect(";")
                return .null
            case UInt8(ascii: "b"):
                try expect(":")
                let digits = try until(";")
                guard !digits.isEmpty, digits.allSatisfy(isDigit) else { throw RedisFormatProblem("a boolean at offset \(offset) isn’t 0 or 1") }
                return .bool(digits.contains { $0 != UInt8(ascii: "0") })
            case UInt8(ascii: "i"):
                try expect(":")
                return .number(try integerText(try until(";"), at: offset))
            case UInt8(ascii: "d"):
                try expect(":")
                return try float(try until(";"), at: offset)
            case UInt8(ascii: "s"):
                return RedisPHPSerial.text(try string())
            case UInt8(ascii: "S"):
                return RedisPHPSerial.text(try escapedString())
            case UInt8(ascii: "a"):
                try expect(":")
                let count = try length(until: ":")
                try expect("{")
                let entries = try self.entries(count, depth: depth)
                try expect("}")
                let isList = entries.enumerated().allSatisfy { $0.element.isIntegerKey && $0.element.key == String($0.offset) }
                return isList ? .array(entries.map(\.value)) : .object(entries.map { RedisJSONNode.Member($0.key, $0.value) })
            case UInt8(ascii: "O"):
                let name = RedisFormatText.string(try string(terminator: ":"))
                let count = try length(until: ":")
                try expect("{")
                let entries = try self.entries(count, depth: depth)
                try expect("}")
                return .object([RedisJSONNode.Member("@class", .string(name))] + entries.map { RedisJSONNode.Member($0.key, $0.value) })
            case UInt8(ascii: "C"):
                let name = RedisFormatText.string(try string(terminator: ":"))
                let size = try length(until: ":")
                try expect("{")
                let data = try input.take(size)
                try expect("}")
                return .object([RedisJSONNode.Member("@class", .string(name)), RedisJSONNode.Member("@serialized", .string(RedisFormatText.string(data)))])
            case UInt8(ascii: "E"):
                return .object([RedisJSONNode.Member("@enum", .string(RedisFormatText.string(try string())))])
            case UInt8(ascii: "r"), UInt8(ascii: "R"):
                try expect(":")
                let digits = try until(";")
                guard !digits.isEmpty, digits.allSatisfy(isDigit) else { throw RedisFormatProblem("a reference at offset \(offset) isn’t a number") }
                let name = type == UInt8(ascii: "r") ? "@r" : "@R"
                return .object([RedisJSONNode.Member(name, .number(String(decoding: digits, as: UTF8.self)))])
            default:
                let shown = type >= 0x20 && type < 0x7F ? "“\(Character(Unicode.Scalar(type)))”" : String(format: "byte 0x%02x", type)
                throw RedisFormatProblem("a serialized value can’t start with \(shown) (at offset \(offset))")
            }
        }

        /// An array’s or object’s entries: integer or string keys, each followed by a value.
        private mutating func entries(_ count: Int, depth: Int) throws(RedisFormatProblem) -> [(key: String, isIntegerKey: Bool, value: RedisJSONNode)] {
            guard count <= input.remaining / 4 else { throw RedisFormatProblem("an array says it has \(count) entries, more than the bytes left") }
            var entries: [(key: String, isIntegerKey: Bool, value: RedisJSONNode)] = []
            entries.reserveCapacity(count)
            for _ in 0..<count {
                let offset = input.index
                let keyType = try input.byte()
                let key: String
                let isInteger: Bool
                switch keyType {
                case UInt8(ascii: "i"):
                    try expect(":")
                    key = try integerText(try until(";"), at: offset)
                    isInteger = true
                case UInt8(ascii: "s"):
                    key = RedisFormatText.string(try string())
                    isInteger = false
                case UInt8(ascii: "S"):
                    key = RedisFormatText.string(try escapedString())
                    isInteger = false
                default:
                    throw RedisFormatProblem("a key at offset \(offset) isn’t an integer or a string")
                }
                entries.append((key, isInteger, try value(depth: depth + 1)))
            }
            return entries
        }

        /// The bytes of `:<length>:"<bytes>"` and the terminator after it (`;` for strings, `:` after a class name).
        private mutating func string(terminator: Character = ";") throws(RedisFormatProblem) -> ArraySlice<UInt8> {
            try expect(":")
            let size = try length(until: ":")
            try expect("\"")
            let bytes = try input.take(size)
            guard (try? input.byte()) == UInt8(ascii: "\"") else {
                throw RedisFormatProblem("a string at offset \(bytes.startIndex) isn’t \(size) bytes long, as it says")
            }
            try expect(terminator)
            return bytes
        }

        /// An `S` string: `:<length>:"…";` with `\xx` hex escapes for bytes.
        private mutating func escapedString() throws(RedisFormatProblem) -> ArraySlice<UInt8> {
            try expect(":")
            let size = try length(until: ":")
            try expect("\"")
            var result: [UInt8] = []
            while result.count < size {
                let byte = try input.byte()
                if byte == UInt8(ascii: "\\") {
                    guard let high = RedisTextEscaping.hexValue(try input.byte()), let low = RedisTextEscaping.hexValue(try input.byte()) else {
                        throw RedisFormatProblem("an escaped string has a backslash that isn’t followed by two hex digits")
                    }
                    result.append(high << 4 | low)
                } else {
                    result.append(byte)
                }
            }
            try expect("\"")
            try expect(";")
            return result[...]
        }

        private mutating func expect(_ character: Character) throws(RedisFormatProblem) {
            let offset = input.index
            guard let byte = try? input.byte(), byte == character.asciiValue else {
                throw input.isAtEnd && offset >= input.end ? RedisFormatProblem("it ends too soon")
                    : RedisFormatProblem("“\(character)” should come at offset \(offset)")
            }
        }

        /// The bytes up to a terminator, which is skipped.
        private mutating func until(_ terminator: Character) throws(RedisFormatProblem) -> ArraySlice<UInt8> {
            let start = input.index
            guard let end = input.bytes[start..<input.end].firstIndex(of: terminator.asciiValue!) else { throw RedisFormatProblem("it ends too soon") }
            input.index = end + 1
            return input.bytes[start..<end]
        }

        /// A length or count: digits up to a terminator.
        private mutating func length(until terminator: Character) throws(RedisFormatProblem) -> Int {
            let offset = input.index
            let digits = try until(terminator)
            guard !digits.isEmpty, digits.count <= 12, digits.allSatisfy(isDigit) else {
                throw RedisFormatProblem("a length at offset \(offset) isn’t a number")
            }
            return digits.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
        }

        /// An integer’s text as JSON writes it: no plus sign and no leading zeros, every digit kept.
        private func integerText(_ digits: ArraySlice<UInt8>, at offset: Int) throws(RedisFormatProblem) -> String {
            var body = digits
            var negative = false
            if let sign = body.first, sign == UInt8(ascii: "-") || sign == UInt8(ascii: "+") {
                negative = sign == UInt8(ascii: "-")
                body = body.dropFirst()
            }
            guard !body.isEmpty, body.allSatisfy(isDigit) else { throw RedisFormatProblem("an integer at offset \(offset) isn’t a number") }
            let trimmed = body.drop { $0 == UInt8(ascii: "0") }
            if trimmed.isEmpty { return "0" }
            return (negative ? "-" : "") + String(decoding: trimmed, as: UTF8.self)
        }

        /// A float: digits PHP reads, or `INF`, `-INF` and `NAN`.
        private func float(_ text: ArraySlice<UInt8>, at offset: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            let string = String(decoding: text, as: UTF8.self)
            switch string {
            case "INF": return .number("Infinity")
            case "-INF": return .number("-Infinity")
            case "NAN", "-NAN": return .number("NaN")
            default:
                let allowed = text.allSatisfy { isDigit($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "e") || $0 == UInt8(ascii: "E")
                    || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "+") }
                guard allowed, text.contains(where: isDigit), let value = Double(string) else {
                    throw RedisFormatProblem("a float at offset \(offset) isn’t a number")
                }
                return .float(value)
            }
        }

        private func isDigit(_ byte: UInt8) -> Bool {
            byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
        }
    }

    /// A string value: its text when it’s UTF-8, else `{"@bytes": escaped text}`.
    static func text(_ bytes: ArraySlice<UInt8>) -> RedisJSONNode {
        if let text = RedisTextEscaping.validUTF8(bytes) { return .string(text) }
        return .object([RedisJSONNode.Member("@bytes", .string(RedisTextEscaping.escape(Data(bytes))))])
    }

    // MARK: Writing

    /// The serialized bytes for a tree: lists as arrays keyed 0, 1, 2…, objects as arrays with integer keys where PHP
    /// would use them, the markers reading writes as the objects, enum cases and references they came from, and floats
    /// written the way PHP writes them.
    static func encode(_ node: RedisJSONNode) throws(RedisFormatError) -> Data {
        let write = { @Sendable () throws(RedisFormatError) -> Data in
            var output: [UInt8] = []
            try RedisPHPSerial.write(node, to: &output)
            return Data(output)
        }
        return node.depth <= RedisFormatStack.shallowDepth ? try write() : try RedisFormatStack.onLargeStack(write)
    }

    private static func write(_ node: RedisJSONNode, to output: inout [UInt8]) throws(RedisFormatError) {
        switch node {
        case .null:
            output += Array("N;".utf8)
        case .bool(let value):
            output += Array((value ? "b:1;" : "b:0;").utf8)
        case .number(let text):
            switch text {
            case "NaN": output += Array("d:NAN;".utf8)
            case "Infinity": output += Array("d:INF;".utf8)
            case "-Infinity": output += Array("d:-INF;".utf8)
            default:
                if text.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }) {
                    output += Array(("d:" + phpFloat(Double(text) ?? .nan) + ";").utf8)
                } else {
                    output += Array(("i:" + text + ";").utf8)
                }
            }
        case .string(let text):
            writeString(text, to: &output)
            output.append(UInt8(ascii: ";"))
        case .array(let elements):
            output += Array("a:\(elements.count):{".utf8)
            for (index, element) in elements.enumerated() {
                output += Array("i:\(index);".utf8)
                try write(element, to: &output)
            }
            output.append(UInt8(ascii: "}"))
        case .object(let members):
            try writeObject(members, to: &output)
        }
    }

    private static func writeObject(_ members: [RedisJSONNode.Member], to output: inout [UInt8]) throws(RedisFormatError) {
        if members.count == 1, let only = members.first {
            switch (only.key, only.value) {
            case ("@bytes", .string(let text)):
                guard let bytes = RedisTextEscaping.unescape(text) else {
                    throw RedisFormatError(format: .phpSerialized, reason: "the @bytes text has a backslash that doesn’t start \\\\ or \\xHH")
                }
                output += Array("s:\(bytes.count):\"".utf8) + [UInt8](bytes) + Array("\";".utf8)
                return
            case ("@enum", .string(let value)):
                output.append(UInt8(ascii: "E"))
                output += Array(":\(value.utf8.count):\"".utf8) + Array(value.utf8) + Array("\";".utf8)
                return
            case ("@r", .number(let digits)) where isReferenceNumber(digits):
                output += Array("r:\(digits);".utf8)
                return
            case ("@R", .number(let digits)) where isReferenceNumber(digits):
                output += Array("R:\(digits);".utf8)
                return
            default:
                break
            }
        }
        if let first = members.first, first.key == "@class", case .string(let name) = first.value {
            if members.count == 2, members[1].key == "@serialized", case .string(let data) = members[1].value {
                output += Array("C:\(name.utf8.count):\"".utf8) + Array(name.utf8) + Array("\":\(data.utf8.count):{".utf8) + Array(data.utf8)
                output.append(UInt8(ascii: "}"))
                return
            }
            let properties = members.dropFirst()
            output += Array("O:\(name.utf8.count):\"".utf8) + Array(name.utf8) + Array("\":\(properties.count):{".utf8)
            for property in properties {
                writeString(property.key, to: &output)
                output.append(UInt8(ascii: ";"))
                try write(property.value, to: &output)
            }
            output.append(UInt8(ascii: "}"))
            return
        }
        output += Array("a:\(members.count):{".utf8)
        for member in members {
            if isIntegerKey(member.key) {
                output += Array("i:\(member.key);".utf8)
            } else {
                writeString(member.key, to: &output)
                output.append(UInt8(ascii: ";"))
            }
            try write(member.value, to: &output)
        }
        output.append(UInt8(ascii: "}"))
    }

    /// `s:<length>:"<text>"`, without the semicolon.
    private static func writeString(_ text: String, to output: inout [UInt8]) {
        let utf8 = Array(text.utf8)
        output += Array("s:\(utf8.count):\"".utf8)
        output += utf8
        output.append(UInt8(ascii: "\""))
    }

    private static func isReferenceNumber(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy(\.isASCII) && text.allSatisfy(\.isNumber)
    }

    /// Whether PHP makes this array key an integer: decimal digits without leading zeros, an optional minus sign (but
    /// not “-0”), and a value that fits in 64 bits.
    static func isIntegerKey(_ key: String) -> Bool {
        let utf8 = Array(key.utf8)
        var digits = utf8[...]
        if digits.first == UInt8(ascii: "-") { digits = digits.dropFirst() }
        guard let first = digits.first, digits.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else { return false }
        if first == UInt8(ascii: "0") { return digits.count == 1 && utf8.count == 1 }
        return Int64(key) != nil
    }

    /// A float the way PHP’s `serialize` writes it (`serialize_precision` of -1): the fewest digits that read back as the
    /// same double, “1” rather than “1.0”, an exponent (“1.0E+25”, “1.5E-7”) when the decimal point would be more than 17
    /// places in or more than 3 zeros out, and `INF`, `-INF`, `NAN`.
    static func phpFloat(_ value: Double) -> String {
        if value.isNaN { return "NAN" }
        if value.isInfinite { return value < 0 ? "-INF" : "INF" }
        if value == 0 { return value.sign == .minus ? "-0" : "0" }
        let (digits, point) = shortestDigits(abs(value))
        var result = value < 0 ? "-" : ""
        if point < -3 || point > 17 {
            let exponent = point - 1
            result += String(digits.prefix(1)) + "." + (digits.count > 1 ? String(digits.dropFirst()) : "0")
            result += "E" + (exponent < 0 ? "-" : "+") + String(abs(exponent))
        } else if point <= 0 {
            result += "0." + String(repeating: "0", count: -point) + digits
        } else if digits.count <= point {
            result += digits + String(repeating: "0", count: point - digits.count)
        } else {
            result += String(digits.prefix(point)) + "." + String(digits.dropFirst(point))
        }
        return result
    }

    /// The shortest digits that read back as a positive finite double, and where the decimal point goes: the value is
    /// 0.`digits` × 10^`point`.
    static func shortestDigits(_ value: Double) -> (digits: String, point: Int) {
        let description = value.description
        let parts = description.split(separator: "e", maxSplits: 1)
        let exponent = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        let mantissa = parts[0]
        let whole = mantissa.split(separator: ".", maxSplits: 1)
        var digits = String(whole[0]) + (whole.count > 1 ? String(whole[1]) : "")
        var point = whole[0].count + exponent
        while digits.hasPrefix("0") {
            digits.removeFirst()
            point -= 1
        }
        while digits.hasSuffix("0") { digits.removeLast() }
        return (digits.isEmpty ? "0" : digits, point)
    }
}

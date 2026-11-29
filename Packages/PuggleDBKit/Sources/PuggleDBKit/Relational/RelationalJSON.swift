import Foundation

/// JSON as transfers read and write it: numbers keep their exact text (a decimal column's `12345678901234567890.50`
/// isn't rounded through a double), and objects keep their keys' order.
indirect enum RelationalJSONValue: Hashable, Sendable {
    case null
    case bool(Bool)
    /// The number as written: `-12`, `0.50`, `1e+100`.
    case number(String)
    case string(String)
    case array([RelationalJSONValue])
    case object([RelationalJSONMember])

    /// The value as a column's text: a string's own text, a number's digits, `true` or `false`, JSON text for an
    /// object or an array; nil for null.
    var columnText: String? {
        switch self {
        case .null: nil
        case .bool(let value): value ? "true" : "false"
        case .number(let text): text
        case .string(let text): text
        case .array, .object: String(decoding: RelationalJSONWriter.bytes(self, pretty: false), as: UTF8.self)
        }
    }
}

struct RelationalJSONMember: Hashable, Sendable {
    var key: String
    var value: RelationalJSONValue
}

/// Why JSON text doesn't read, and where: its line and column (from 1, columns in characters).
struct RelationalJSONError: Error, Hashable {
    var message: String
    var line: Int
    var column: Int
}

/// Reads JSON (RFC 8259) strictly: one value, with nothing but white space around it.
struct RelationalJSONParser {
    private let bytes: [UInt8]
    private var index = 0
    /// Nested arrays and objects deeper than this are refused rather than risk the stack.
    static let maxDepth = 512

    private init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    static func parse(_ bytes: [UInt8]) throws(RelationalJSONError) -> RelationalJSONValue {
        var parser = RelationalJSONParser(bytes)
        parser.skipSpace()
        let value = try parser.value(depth: 0)
        parser.skipSpace()
        guard parser.index == bytes.count else { throw parser.error("Found more text after the value") }
        return value
    }

    static func parse(_ text: String) throws(RelationalJSONError) -> RelationalJSONValue {
        try parse(Array(text.utf8))
    }

    private func error(_ message: String) -> RelationalJSONError {
        var line = 1
        var column = 1
        for byte in bytes[..<min(index, bytes.count)] {
            if byte == UInt8(ascii: "\n") {
                line += 1
                column = 1
            } else if byte & 0xC0 != 0x80 {
                column += 1
            }
        }
        return RelationalJSONError(message: message, line: line, column: column)
    }

    private mutating func skipSpace() {
        while index < bytes.count, [UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r")].contains(bytes[index]) {
            index += 1
        }
    }

    private mutating func value(depth: Int) throws(RelationalJSONError) -> RelationalJSONValue {
        guard index < bytes.count else { throw error("The text ends where a value should be") }
        switch bytes[index] {
        case UInt8(ascii: "{"): return try object(depth: depth + 1)
        case UInt8(ascii: "["): return try array(depth: depth + 1)
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "t"): return try word("true", .bool(true))
        case UInt8(ascii: "f"): return try word("false", .bool(false))
        case UInt8(ascii: "n"): return try word("null", .null)
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try number()
        default: throw error("Found \(TransferText.quoted(String(decoding: bytes[index...].prefix(12), as: UTF8.self), limit: 12)) where a value should be")
        }
    }

    private mutating func word(_ text: String, _ value: RelationalJSONValue) throws(RelationalJSONError) -> RelationalJSONValue {
        let utf8 = Array(text.utf8)
        guard bytes.count - index >= utf8.count, Array(bytes[index..<index + utf8.count]) == utf8 else {
            throw error("Found an unknown word where a value should be")
        }
        index += utf8.count
        return value
    }

    private mutating func number() throws(RelationalJSONError) -> RelationalJSONValue {
        let start = index
        if bytes[index] == UInt8(ascii: "-") { index += 1 }
        let numberBytes: [UInt8] = [UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"), UInt8(ascii: "+"), UInt8(ascii: "-")]
        while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) || numberBytes.contains(bytes[index]) {
            index += 1
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        guard RelationalRowsText.isJSONNumber(text) else {
            index = start
            throw error("\(TransferText.quoted(text)) isn’t a number as JSON writes one")
        }
        return .number(text)
    }

    private mutating func string() throws(RelationalJSONError) -> String {
        index += 1
        var result: [UInt8] = []
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "\""):
                index += 1
                return String(decoding: result, as: UTF8.self)
            case UInt8(ascii: "\\"):
                index += 1
                guard index < bytes.count else { throw error("A string never closes") }
                let escaped = bytes[index]
                index += 1
                switch escaped {
                case UInt8(ascii: "\""): result.append(UInt8(ascii: "\""))
                case UInt8(ascii: "\\"): result.append(UInt8(ascii: "\\"))
                case UInt8(ascii: "/"): result.append(UInt8(ascii: "/"))
                case UInt8(ascii: "b"): result.append(0x08)
                case UInt8(ascii: "f"): result.append(0x0C)
                case UInt8(ascii: "n"): result.append(UInt8(ascii: "\n"))
                case UInt8(ascii: "r"): result.append(UInt8(ascii: "\r"))
                case UInt8(ascii: "t"): result.append(UInt8(ascii: "\t"))
                case UInt8(ascii: "u"):
                    var scalar = try hexUnit()
                    if (0xD800...0xDBFF).contains(scalar) {
                        guard bytes.count - index >= 6, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") else {
                            throw error("A \\u escape holds half a character")
                        }
                        index += 2
                        let low = try hexUnit()
                        guard (0xDC00...0xDFFF).contains(low) else { throw error("A \\u escape holds half a character") }
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    } else if (0xDC00...0xDFFF).contains(scalar) {
                        throw error("A \\u escape holds half a character")
                    }
                    guard let value = Unicode.Scalar(scalar) else { throw error("A \\u escape isn’t a character") }
                    UTF8.encode(value) { result.append($0) }
                default:
                    index -= 1
                    throw error("“\\\(String(decoding: [escaped], as: UTF8.self))” isn’t an escape JSON knows")
                }
            case 0x00..<0x20:
                throw error("A string holds a control character or a line break, which JSON writes as an escape")
            default:
                result.append(byte)
                index += 1
            }
        }
        throw error("A string never closes")
    }

    private mutating func hexUnit() throws(RelationalJSONError) -> UInt32 {
        guard bytes.count - index >= 4, let value = UInt32(String(decoding: bytes[index..<index + 4], as: UTF8.self), radix: 16) else {
            throw error("A \\u escape needs four hexadecimal digits")
        }
        index += 4
        return value
    }

    private mutating func array(depth: Int) throws(RelationalJSONError) -> RelationalJSONValue {
        guard depth <= Self.maxDepth else { throw error("Arrays and objects nest deeper than \(Self.maxDepth) levels") }
        index += 1
        var items: [RelationalJSONValue] = []
        skipSpace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
            index += 1
            return .array(items)
        }
        while true {
            skipSpace()
            items.append(try value(depth: depth))
            skipSpace()
            guard index < bytes.count else { throw error("An array never closes") }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                continue
            }
            if bytes[index] == UInt8(ascii: "]") {
                index += 1
                return .array(items)
            }
            throw error("Expected a comma or “]” after an array’s item")
        }
    }

    private mutating func object(depth: Int) throws(RelationalJSONError) -> RelationalJSONValue {
        guard depth <= Self.maxDepth else { throw error("Arrays and objects nest deeper than \(Self.maxDepth) levels") }
        index += 1
        var members: [RelationalJSONMember] = []
        skipSpace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
            index += 1
            return .object(members)
        }
        while true {
            skipSpace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw error("Expected a name in double quotes") }
            let key = try string()
            skipSpace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw error("Expected “:” after a name") }
            index += 1
            skipSpace()
            members.append(RelationalJSONMember(key: key, value: try value(depth: depth)))
            skipSpace()
            guard index < bytes.count else { throw error("An object never closes") }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                continue
            }
            if bytes[index] == UInt8(ascii: "}") {
                index += 1
                return .object(members)
            }
            throw error("Expected a comma or “}” after a value")
        }
    }
}

/// Writes JSON: compact (`{"a":1,"b":[true,null]}`), or pretty with two spaces per level.
enum RelationalJSONWriter {
    static func bytes(_ value: RelationalJSONValue, pretty: Bool, level: Int = 0) -> [UInt8] {
        var output: [UInt8] = []
        write(value, pretty: pretty, level: level, into: &output)
        return output
    }

    static func write(_ value: RelationalJSONValue, pretty: Bool, level: Int, into output: inout [UInt8]) {
        switch value {
        case .null: output += Array("null".utf8)
        case .bool(let bool): output += Array((bool ? "true" : "false").utf8)
        case .number(let text): output += Array(text.utf8)
        case .string(let text): string(text, into: &output)
        case .array(let items):
            guard !items.isEmpty else {
                output += Array("[]".utf8)
                return
            }
            output.append(UInt8(ascii: "["))
            for (index, item) in items.enumerated() {
                if index > 0 { output.append(UInt8(ascii: ",")) }
                if pretty { newLine(level + 1, into: &output) }
                write(item, pretty: pretty, level: level + 1, into: &output)
            }
            if pretty { newLine(level, into: &output) }
            output.append(UInt8(ascii: "]"))
        case .object(let members):
            guard !members.isEmpty else {
                output += Array("{}".utf8)
                return
            }
            output.append(UInt8(ascii: "{"))
            for (index, member) in members.enumerated() {
                if index > 0 { output.append(UInt8(ascii: ",")) }
                if pretty { newLine(level + 1, into: &output) }
                string(member.key, into: &output)
                output.append(UInt8(ascii: ":"))
                if pretty { output.append(UInt8(ascii: " ")) }
                write(member.value, pretty: pretty, level: level + 1, into: &output)
            }
            if pretty { newLine(level, into: &output) }
            output.append(UInt8(ascii: "}"))
        }
    }

    static func newLine(_ level: Int, into output: inout [UInt8]) {
        output.append(UInt8(ascii: "\n"))
        output += Array(repeating: UInt8(ascii: " "), count: level * 2)
    }

    /// A JSON string: quotes and backslashes escaped, control characters as `\n`, `\t`… or `\u00XX`.
    static func string(_ text: String, into output: inout [UInt8]) {
        output.append(UInt8(ascii: "\""))
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "\""): output += [UInt8(ascii: "\\"), UInt8(ascii: "\"")]
            case UInt8(ascii: "\\"): output += [UInt8(ascii: "\\"), UInt8(ascii: "\\")]
            case UInt8(ascii: "\n"): output += [UInt8(ascii: "\\"), UInt8(ascii: "n")]
            case UInt8(ascii: "\r"): output += [UInt8(ascii: "\\"), UInt8(ascii: "r")]
            case UInt8(ascii: "\t"): output += [UInt8(ascii: "\\"), UInt8(ascii: "t")]
            case 0x08: output += [UInt8(ascii: "\\"), UInt8(ascii: "b")]
            case 0x0C: output += [UInt8(ascii: "\\"), UInt8(ascii: "f")]
            case 0x00..<0x20, 0x7F:
                output += Array(("\\u00" + QueryCodeText.hexDigits(byte, width: 2)).utf8)
            default: output.append(byte)
            }
        }
        output.append(UInt8(ascii: "\""))
    }
}

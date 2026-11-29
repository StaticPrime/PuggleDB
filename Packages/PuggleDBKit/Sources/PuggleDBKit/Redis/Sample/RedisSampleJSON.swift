import Foundation

// MARK: Values

/// A JSON value as the sample server's JSON documents hold it: integers kept apart from floats (`JSON.TYPE` says
/// "integer" or "number", and floats always print with a decimal point), and objects that remember insertion order.
enum RedisSampleJSONValue: Equatable {
    case null
    case bool(Bool)
    case integer(Int64)
    /// An integer above `Int64.max` that still fits in 64 bits.
    case unsigned(UInt64)
    case float(Double)
    case string(String)
    case array([RedisSampleJSONValue])
    case object(RedisSampleJSONObject)

    /// `JSON.TYPE`'s name for it.
    var typeName: String {
        switch self {
        case .null: "null"
        case .bool: "boolean"
        case .integer, .unsigned: "integer"
        case .float: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }

    var isNumber: Bool {
        switch self {
        case .integer, .unsigned, .float: true
        default: false
        }
    }

    var doubleValue: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .unsigned(let value): Double(value)
        case .float(let value): value
        default: nil
        }
    }
}

/// A JSON object's members in insertion order. Removing a member moves the last one into its place, as Redis's JSON
/// documents do, so `{"z":1,"a":2,"m":3}` without `z` reads `{"m":3,"a":2}`.
struct RedisSampleJSONObject: Equatable {
    private(set) var keys: [String] = []
    private(set) var values: [String: RedisSampleJSONValue] = [:]

    /// An empty object.
    init() {}

    var count: Int { keys.count }

    subscript(key: String) -> RedisSampleJSONValue? {
        get { values[key] }
        set {
            if let newValue {
                if values.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil, let index = keys.firstIndex(of: key) {
                keys.swapAt(index, keys.count - 1)
                keys.removeLast()
            }
        }
    }

    var members: [(key: String, value: RedisSampleJSONValue)] {
        keys.compactMap { key in values[key].map { (key, $0) } }
    }
}

/// A JSON key's document, held by reference so commands change it in place.
final class RedisSampleJSONDocument {
    var root: RedisSampleJSONValue

    /// A document with this value at its root.
    init(_ root: RedisSampleJSONValue) {
        self.root = root
    }

    /// An independent copy, for `COPY`.
    func copy() -> RedisSampleJSONDocument { RedisSampleJSONDocument(root) }
}

// MARK: Parsing

/// Why a JSON text couldn't be read, worded as Redis's JSON module words it: "expected value at line 1 column 1".
struct RedisSampleJSONParseError: Error {
    var message: String
}

/// Reads JSON text strictly (no trailing commas, comments or NaN), with Redis's JSON error messages.
struct RedisSampleJSONParser {
    private let bytes: [UInt8]
    private var index = 0
    private var line = 1
    private var lineStart = 0
    private static let maximumDepth = 128

    /// A parser over the text's bytes.
    private init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    /// Reads one JSON value (surrounded by nothing but whitespace).
    static func parse(_ data: Data) throws(RedisSampleJSONParseError) -> RedisSampleJSONValue {
        var parser = RedisSampleJSONParser([UInt8](data))
        parser.skipWhitespace()
        let value = try parser.value(depth: 0)
        parser.skipWhitespace()
        if parser.index < parser.bytes.count { throw parser.error("trailing characters", at: parser.index) }
        return value
    }

    /// Columns count from 1 at the line's first byte.
    private func error(_ message: String, at position: Int) -> RedisSampleJSONParseError {
        RedisSampleJSONParseError(message: "\(message) at line \(line) column \(position - lineStart + 1)")
    }

    /// The error for text that ends too soon, at its last column.
    private func endError(_ what: String) -> RedisSampleJSONParseError {
        RedisSampleJSONParseError(message: "EOF while parsing \(what) at line \(line) column \(bytes.count - lineStart)")
    }

    /// Moves past spaces, tabs and line breaks, counting lines.
    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0D: index += 1
            case 0x0A:
                index += 1
                line += 1
                lineStart = index
            default: return
            }
        }
    }

    /// Reads a value of any kind.
    private mutating func value(depth: Int) throws(RedisSampleJSONParseError) -> RedisSampleJSONValue {
        guard index < bytes.count else { throw endError("a value") }
        guard depth < Self.maximumDepth else { throw error("recursion limit exceeded", at: index) }
        switch bytes[index] {
        case 0x7B: return try object(depth: depth)
        case 0x5B: return try array(depth: depth)
        case 0x22: return .string(try string())
        case 0x74: return try literal("true", .bool(true))
        case 0x66: return try literal("false", .bool(false))
        case 0x6E: return try literal("null", .null)
        case 0x2D, 0x30...0x39: return try number()
        default: throw error("expected value", at: index)
        }
    }

    /// Reads `true`, `false` or `null`.
    private mutating func literal(_ word: String, _ value: RedisSampleJSONValue) throws(RedisSampleJSONParseError) -> RedisSampleJSONValue {
        for expected in word.utf8 {
            guard index < bytes.count else { throw endError("a value") }
            guard bytes[index] == expected else { throw error("expected ident", at: index) }
            index += 1
        }
        return value
    }

    /// Reads a number: an integer when it has no fraction or exponent and fits in 64 bits, else a float.
    private mutating func number() throws(RedisSampleJSONParseError) -> RedisSampleJSONValue {
        let start = index
        if bytes[index] == 0x2D {
            index += 1
            guard index < bytes.count else { throw endError("a value") }
            guard bytes[index] >= 0x30, bytes[index] <= 0x39 else { throw error("invalid number", at: index) }
        }
        if bytes[index] == 0x30 {
            index += 1
            if index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 { throw error("invalid number", at: index) }
        } else {
            while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 { index += 1 }
        }
        var isFloat = false
        if index < bytes.count, bytes[index] == 0x2E {
            isFloat = true
            index += 1
            guard index < bytes.count else { throw endError("a value") }
            guard bytes[index] >= 0x30, bytes[index] <= 0x39 else { throw error("invalid number", at: index) }
            while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 { index += 1 }
        }
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
            isFloat = true
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
            guard index < bytes.count else { throw endError("a value") }
            guard bytes[index] >= 0x30, bytes[index] <= 0x39 else { throw error("invalid number", at: index) }
            while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 { index += 1 }
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        if !isFloat {
            if let value = Int64(text) { return .integer(value) }
            if let value = UInt64(text) { return .unsigned(value) }
        }
        guard let value = Double(text), value.isFinite else { throw error("number out of range", at: index - 1) }
        return .float(value)
    }

    /// Reads the four hex digits of a `\u` escape.
    private mutating func hexDigits() throws(RedisSampleJSONParseError) -> UInt32 {
        guard index + 4 <= bytes.count else {
            index = bytes.count
            throw endError("a string")
        }
        var value: UInt32 = 0
        for _ in 0..<4 {
            let byte = bytes[index]
            let digit: UInt32
            switch byte {
            case 0x30...0x39: digit = UInt32(byte - 0x30)
            case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
            case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
            default: throw error("invalid escape", at: index)
            }
            value = value << 4 | digit
            index += 1
        }
        return value
    }

    /// Reads a string, with its escapes and surrogate pairs.
    private mutating func string() throws(RedisSampleJSONParseError) -> String {
        index += 1
        var scalars: [UInt8] = []
        while true {
            guard index < bytes.count else { throw endError("a string") }
            let byte = bytes[index]
            switch byte {
            case 0x22:
                index += 1
                return String(decoding: scalars, as: UTF8.self)
            case 0x5C:
                index += 1
                guard index < bytes.count else { throw endError("a string") }
                let escaped = bytes[index]
                index += 1
                switch escaped {
                case 0x22: scalars.append(0x22)
                case 0x5C: scalars.append(0x5C)
                case 0x2F: scalars.append(0x2F)
                case 0x62: scalars.append(0x08)
                case 0x66: scalars.append(0x0C)
                case 0x6E: scalars.append(0x0A)
                case 0x72: scalars.append(0x0D)
                case 0x74: scalars.append(0x09)
                case 0x75:
                    var code = try hexDigits()
                    if code >= 0xD800, code < 0xDC00, index + 1 < bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 {
                        index += 2
                        let low = try hexDigits()
                        if low >= 0xDC00, low < 0xE000 {
                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        } else {
                            code = 0xFFFD
                        }
                    } else if code >= 0xD800, code < 0xE000 {
                        code = 0xFFFD
                    }
                    scalars.append(contentsOf: Array(String(Unicode.Scalar(code).map(Character.init) ?? "\u{FFFD}").utf8))
                default:
                    throw error("invalid escape", at: index - 1)
                }
            case 0x00...0x1F:
                throw error("control character (\\u0000-\\u001F) found while parsing a string", at: index)
            default:
                scalars.append(byte)
                index += 1
            }
        }
    }

    /// Reads an array.
    private mutating func array(depth: Int) throws(RedisSampleJSONParseError) -> RedisSampleJSONValue {
        index += 1
        var elements: [RedisSampleJSONValue] = []
        skipWhitespace()
        guard index < bytes.count else { throw endError("a list") }
        if bytes[index] == 0x5D {
            index += 1
            return .array([])
        }
        while true {
            elements.append(try value(depth: depth + 1))
            skipWhitespace()
            guard index < bytes.count else { throw endError("a list") }
            switch bytes[index] {
            case 0x2C:
                index += 1
                skipWhitespace()
                guard index < bytes.count else { throw endError("a value") }
                if bytes[index] == 0x5D { throw error("trailing comma", at: index) }
            case 0x5D:
                index += 1
                return .array(elements)
            default:
                throw error("expected `,` or `]`", at: index)
            }
        }
    }

    /// Reads an object (a repeated name keeps the last value).
    private mutating func object(depth: Int) throws(RedisSampleJSONParseError) -> RedisSampleJSONValue {
        index += 1
        var members = RedisSampleJSONObject()
        skipWhitespace()
        guard index < bytes.count else { throw endError("an object") }
        if bytes[index] == 0x7D {
            index += 1
            return .object(members)
        }
        while true {
            guard index < bytes.count else { throw endError("an object") }
            guard bytes[index] == 0x22 else { throw error("key must be a string", at: index) }
            let key = try string()
            skipWhitespace()
            guard index < bytes.count else { throw endError("an object") }
            guard bytes[index] == 0x3A else { throw error("expected `:`", at: index) }
            index += 1
            skipWhitespace()
            members[key] = try value(depth: depth + 1)
            skipWhitespace()
            guard index < bytes.count else { throw endError("an object") }
            switch bytes[index] {
            case 0x2C:
                index += 1
                skipWhitespace()
                guard index < bytes.count else { throw endError("an object") }
                if bytes[index] == 0x7D { throw error("trailing comma", at: index) }
            case 0x7D:
                index += 1
                return .object(members)
            default:
                throw error("expected `,` or `}`", at: index)
            }
        }
    }
}

// MARK: Writing

/// Writes JSON compactly, or spread out with `JSON.GET`'s INDENT, NEWLINE and SPACE strings.
struct RedisSampleJSONWriter {
    var indent = ""
    var newline = ""
    var space = ""

    static let compact = RedisSampleJSONWriter()

    /// The value written out.
    func text(_ value: RedisSampleJSONValue) -> String {
        var output = ""
        write(value, level: 0, into: &output)
        return output
    }

    /// The value written out, as bytes.
    func data(_ value: RedisSampleJSONValue) -> Data { Data(text(value).utf8) }

    /// Writes a value at a nesting level.
    private func write(_ value: RedisSampleJSONValue, level: Int, into output: inout String) {
        switch value {
        case .null: output += "null"
        case .bool(let flag): output += flag ? "true" : "false"
        case .integer(let number): output += String(number)
        case .unsigned(let number): output += String(number)
        case .float(let number): output += RedisSampleNumbers.jsonText(number)
        case .string(let text): Self.writeString(text, into: &output)
        case .array(let elements):
            guard !elements.isEmpty else {
                output += "[]"
                return
            }
            output += "["
            for (offset, element) in elements.enumerated() {
                if offset > 0 { output += "," }
                output += newline + String(repeating: indent, count: level + 1)
                write(element, level: level + 1, into: &output)
            }
            output += newline + String(repeating: indent, count: level) + "]"
        case .object(let object):
            guard object.count > 0 else {
                output += "{}"
                return
            }
            output += "{"
            for (offset, member) in object.members.enumerated() {
                if offset > 0 { output += "," }
                output += newline + String(repeating: indent, count: level + 1)
                Self.writeString(member.key, into: &output)
                output += ":" + space
                write(member.value, level: level + 1, into: &output)
            }
            output += newline + String(repeating: indent, count: level) + "}"
        }
    }

    /// Writes a string in quotes, escaping quotes, backslashes and control characters.
    static func writeString(_ text: String, into output: inout String) {
        output += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\u{08}": output += "\\b"
            case "\u{0C}": output += "\\f"
            default:
                if scalar.value < 0x20 {
                    output += String(format: "\\u%04x", scalar.value)
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        output += "\""
    }
}

// MARK: Memory

extension RedisSampleJSONValue {
    /// What `JSON.DEBUG MEMORY` reports for this value: a pointer for the value itself plus what it keeps on the
    /// heap (long strings, floats, arrays and objects).
    var debugMemory: Int { 8 + heapBytes }

    /// Bytes rounded up to a multiple of 8.
    private static func roundedUp(_ bytes: Int) -> Int { (bytes + 7) / 8 * 8 }

    private var heapBytes: Int {
        switch self {
        case .null, .bool: return 0
        case .integer(let value): return abs(value) < 1 << 31 ? 0 : 8
        case .unsigned: return 8
        case .float: return 8
        case .string(let text): return text.utf8.count <= 7 ? 0 : Self.roundedUp(text.utf8.count + 8)
        case .array(let elements):
            guard !elements.isEmpty else { return 0 }
            let integers = elements.compactMap { element -> Int64? in if case .integer(let value) = element { value } else { nil } }
            if integers.count == elements.count, integers.allSatisfy({ abs($0) < 1 << 31 }) {
                let width = integers.allSatisfy { $0 >= -128 && $0 <= 127 } ? 1 : (integers.allSatisfy { $0 >= -32768 && $0 <= 32767 } ? 2 : 4)
                return 8 + Self.roundedUp(elements.count * width)
            }
            var capacity = 4
            while capacity < elements.count { capacity *= 2 }
            return 8 + 8 * capacity + elements.reduce(0) { $0 + $1.heapBytes }
        case .object(let object):
            guard object.count > 0 else { return 0 }
            return 8 + 16 * object.count + object.members.reduce(0) { total, member in
                total + RedisSampleJSONValue.string(member.key).heapBytes + member.value.heapBytes
            }
        }
    }
}

import Foundation

// MARK: Values

/// A JSON value read exactly: numbers keep the text the server wrote (so big integers and long decimals lose no
/// digit), and objects keep their members’ order, duplicates included.
public indirect enum RedisJSONDocumentValue: Hashable, Sendable {
    /// An object: its members, in order.
    case object([RedisJSONDocumentMember])
    /// An array: its items, in order.
    case array([RedisJSONDocumentValue])
    /// A string, its escapes read.
    case string(String)
    /// A number, as its exact text (`12345678901234567890`, `1.50`, `-2e-7`).
    case number(String)
    /// `true` or `false`.
    case bool(Bool)
    /// `null`.
    case null

    /// Reads JSON text, or says why it isn’t JSON and where.
    public init(parsing text: String) throws(RedisJSONDocumentError) {
        self = try RedisJSONDocumentReader.read(Array(text.utf8))
    }

    /// Reads JSON text from bytes (UTF-8).
    public init(parsing data: Data) throws(RedisJSONDocumentError) {
        self = try RedisJSONDocumentReader.read(Array(data))
    }

    /// The type JSON.TYPE would name: a number without a fraction or exponent is an integer.
    public var type: RedisJSONDocumentType {
        switch self {
        case .object: .object
        case .array: .array
        case .string: .string
        case .number(let text): text.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }) ? .number : .integer
        case .bool: .boolean
        case .null: .null
        }
    }

    /// Members of an object, items of an array, characters (Unicode scalars) of a string; nil for other values.
    public var count: Int? {
        switch self {
        case .object(let members): members.count
        case .array(let items): items.count
        case .string(let text): text.unicodeScalars.count
        default: nil
        }
    }

    /// The value as compact JSON, numbers written as they were read.
    public var text: String {
        var output = ""
        RedisJSONDocumentWriter.write(self, to: &output, indent: nil, depth: 0)
        return output
    }

    /// The value as JSON laid out on lines, nested values indented by `indent` spaces; empty objects and arrays stay
    /// `{}` and `[]`.
    public func pretty(indent: Int = 2) -> String {
        var output = ""
        RedisJSONDocumentWriter.write(self, to: &output, indent: String(repeating: " ", count: max(0, indent)), depth: 0)
        return output
    }

    /// The value of an object’s member (the first, when the name repeats), or of an array’s item.
    public subscript(component: RedisJSONPath.Component) -> RedisJSONDocumentValue? {
        switch (self, component) {
        case (.object(let members), .member(let name)): members.first { $0.name == name }?.value
        case (.array(let items), .index(let index)): items.indices.contains(index) ? items[index] : nil
        default: nil
        }
    }

    /// The value at a path, nil when the path leads nowhere.
    public func value(at path: RedisJSONPath) -> RedisJSONDocumentValue? {
        var current: RedisJSONDocumentValue? = self
        for component in path.components { current = current?[component] }
        return current
    }
}

/// A member of an object: its name and value.
public struct RedisJSONDocumentMember: Hashable, Sendable {
    /// The member’s name.
    public var name: String
    /// The member’s value.
    public var value: RedisJSONDocumentValue

    /// A member from its name and value.
    public init(name: String, value: RedisJSONDocumentValue) {
        self.name = name
        self.value = value
    }
}

/// A JSON value’s type, as `JSON.TYPE` names it.
public enum RedisJSONDocumentType: String, Hashable, Sendable, CaseIterable {
    /// An object (`{…}`).
    case object
    /// An array (`[…]`).
    case array
    /// A string.
    case string
    /// A number without a fraction or exponent.
    case integer
    /// A number with a fraction or exponent.
    case number
    /// `true` or `false`.
    case boolean
    /// `null`.
    case null

    /// Whether values of this type hold others (objects and arrays).
    public var isContainer: Bool { self == .object || self == .array }
}

// MARK: Reading

/// A JSON reader that keeps numbers as their text and members in order, and says where text stops being JSON. It
/// keeps open containers on a stack of its own rather than recursing, so nesting can’t exhaust a thread’s stack.
enum RedisJSONDocumentReader {
    /// How deeply values may nest: twice what Redis allows in a JSON document (128 levels).
    static let maximumDepth = 256

    /// A container being read: an object’s members so far and the name of the member being read, or an array’s items.
    private struct Open {
        var isObject: Bool
        var members: [RedisJSONDocumentMember] = []
        var items: [RedisJSONDocumentValue] = []
        var name = ""
    }

    static func read(_ bytes: [UInt8]) throws(RedisJSONDocumentError) -> RedisJSONDocumentValue {
        var index = 0
        var stack: [Open] = []
        while true {
            // Reads the start of a value: a scalar whole, or a container’s opening (and, when it’s empty, its close).
            skipSpace(bytes, &index)
            guard index < bytes.count else { throw problem("A value is missing", bytes, index) }
            var value: RedisJSONDocumentValue
            switch bytes[index] {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                let isObject = bytes[index] == UInt8(ascii: "{")
                guard stack.count < maximumDepth else { throw problem("Values nest too deeply", bytes, index) }
                index += 1
                skipSpace(bytes, &index)
                if index < bytes.count, bytes[index] == UInt8(ascii: isObject ? "}" : "]") {
                    index += 1
                    value = isObject ? .object([]) : .array([])
                } else {
                    var open = Open(isObject: isObject)
                    if isObject { open.name = try readName(bytes, &index) }
                    stack.append(open)
                    continue
                }
            case UInt8(ascii: "\""):
                value = .string(try readString(bytes, &index))
            case UInt8(ascii: "t"):
                try expectWord("true", bytes, &index)
                value = .bool(true)
            case UInt8(ascii: "f"):
                try expectWord("false", bytes, &index)
                value = .bool(false)
            case UInt8(ascii: "n"):
                try expectWord("null", bytes, &index)
                value = .null
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                value = .number(try readNumber(bytes, &index))
            default:
                throw problem("A value must be an object, array, string, number, true, false or null", bytes, index)
            }
            // Puts the value in the container it’s in, closing containers that end after it.
            while true {
                guard var open = stack.popLast() else {
                    skipSpace(bytes, &index)
                    if index < bytes.count { throw problem("There’s more after the end of the value", bytes, index) }
                    return value
                }
                if open.isObject {
                    open.members.append(RedisJSONDocumentMember(name: open.name, value: value))
                } else {
                    open.items.append(value)
                }
                skipSpace(bytes, &index)
                guard index < bytes.count else {
                    throw problem(open.isObject ? "The object isn’t closed with }" : "The array isn’t closed with ]", bytes, index)
                }
                if bytes[index] == UInt8(ascii: ",") {
                    index += 1
                    if open.isObject { open.name = try readName(bytes, &index) }
                    stack.append(open)
                    break
                }
                guard bytes[index] == UInt8(ascii: open.isObject ? "}" : "]") else {
                    throw problem(open.isObject ? "A comma or } must follow a member" : "A comma or ] must follow an item", bytes, index)
                }
                index += 1
                value = open.isObject ? .object(open.members) : .array(open.items)
            }
        }
    }

    /// A member’s name and the colon after it.
    private static func readName(_ bytes: [UInt8], _ index: inout Int) throws(RedisJSONDocumentError) -> String {
        skipSpace(bytes, &index)
        guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw problem("A member’s name must be a string in double quotes", bytes, index) }
        let name = try readString(bytes, &index)
        skipSpace(bytes, &index)
        guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw problem("A colon must follow a member’s name", bytes, index) }
        index += 1
        return name
    }

    /// A number in JSON’s grammar (`-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`), as its text.
    private static func readNumber(_ bytes: [UInt8], _ index: inout Int) throws(RedisJSONDocumentError) -> String {
        let start = index
        func digits() -> Int {
            let first = index
            while index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") { index += 1 }
            return index - first
        }
        if bytes[index] == UInt8(ascii: "-") { index += 1 }
        guard index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") else {
            throw problem("A minus sign must be followed by digits", bytes, index)
        }
        if bytes[index] == UInt8(ascii: "0") {
            index += 1
            if index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") {
                throw problem("A number can’t start with 0 followed by more digits", bytes, index)
            }
        } else {
            _ = digits()
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            guard digits() > 0 else { throw problem("A decimal point must be followed by digits", bytes, index) }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard digits() > 0 else { throw problem("An exponent must have digits", bytes, index) }
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    /// A string in double quotes, its escapes read.
    private static func readString(_ bytes: [UInt8], _ index: inout Int) throws(RedisJSONDocumentError) -> String {
        index += 1
        var scalars = String.UnicodeScalarView()
        var run = index
        func flush(to end: Int) throws(RedisJSONDocumentError) {
            guard run < end else { return }
            guard let text = String(bytes: bytes[run..<end], encoding: .utf8) else { throw problem("A string isn’t valid UTF-8", bytes, run) }
            scalars.append(contentsOf: text.unicodeScalars)
        }
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                try flush(to: index)
                index += 1
                return String(scalars)
            }
            if byte < 0x20 { throw problem("A string can’t hold a control character; write it as an escape such as \\n", bytes, index) }
            if byte == UInt8(ascii: "\\") {
                try flush(to: index)
                guard index + 1 < bytes.count else { break }
                let escape = bytes[index + 1]
                index += 2
                switch escape {
                case UInt8(ascii: "\""): scalars.append("\"")
                case UInt8(ascii: "\\"): scalars.append("\\")
                case UInt8(ascii: "/"): scalars.append("/")
                case UInt8(ascii: "b"): scalars.append("\u{08}")
                case UInt8(ascii: "f"): scalars.append("\u{0C}")
                case UInt8(ascii: "n"): scalars.append("\n")
                case UInt8(ascii: "r"): scalars.append("\r")
                case UInt8(ascii: "t"): scalars.append("\t")
                case UInt8(ascii: "u"):
                    let unit = try readHex(bytes, &index)
                    if (0xD800...0xDBFF).contains(unit) {
                        guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") else {
                            throw problem("A \\u escape of a high surrogate must be followed by one of a low surrogate", bytes, index)
                        }
                        index += 2
                        let low = try readHex(bytes, &index)
                        guard (0xDC00...0xDFFF).contains(low),
                              let scalar = Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)) else {
                            throw problem("A \\u escape of a high surrogate must be followed by one of a low surrogate", bytes, index)
                        }
                        scalars.append(scalar)
                    } else {
                        guard let scalar = Unicode.Scalar(unit) else { throw problem("A \\u escape can’t be a lone low surrogate", bytes, index) }
                        scalars.append(scalar)
                    }
                default:
                    throw problem("A backslash must start one of the escapes \\\" \\\\ \\/ \\b \\f \\n \\r \\t \\u", bytes, index - 2)
                }
                run = index
                continue
            }
            index += 1
        }
        throw problem("A string isn’t closed with a double quote", bytes, index)
    }

    private static func readHex(_ bytes: [UInt8], _ index: inout Int) throws(RedisJSONDocumentError) -> UInt32 {
        guard index + 4 <= bytes.count else { throw problem("A \\u escape needs four hex digits", bytes, index) }
        var value: UInt32 = 0
        for offset in 0..<4 {
            let byte = bytes[index + offset]
            let digit: UInt32
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - UInt8(ascii: "a") + 10)
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - UInt8(ascii: "A") + 10)
            default: throw problem("A \\u escape needs four hex digits", bytes, index + offset)
            }
            value = value << 4 | digit
        }
        index += 4
        return value
    }

    private static func expectWord(_ word: String, _ bytes: [UInt8], _ index: inout Int) throws(RedisJSONDocumentError) {
        let expected = Array(word.utf8)
        guard index + expected.count <= bytes.count, Array(bytes[index..<(index + expected.count)]) == expected else {
            throw problem("A value must be an object, array, string, number, true, false or null", bytes, index)
        }
        index += expected.count
    }

    private static func skipSpace(_ bytes: [UInt8], _ index: inout Int) {
        while index < bytes.count, bytes[index] == 0x20 || bytes[index] == 0x0A || bytes[index] == 0x0D || bytes[index] == 0x09 { index += 1 }
    }

    /// The error for a problem at a byte offset, counted in characters from 1.
    private static func problem(_ reason: String, _ bytes: [UInt8], _ byteIndex: Int) -> RedisJSONDocumentError {
        let position = String(decoding: bytes[..<min(max(0, byteIndex), bytes.count)], as: UTF8.self).count + 1
        return .invalidJSON(reason: reason, position: position)
    }
}

// MARK: Writing

/// Writes values as JSON: strings escaped the way JSON requires (quotes, backslashes and control characters), other
/// characters as they are, numbers as their text. Like the reader, it keeps its place on a stack of its own.
enum RedisJSONDocumentWriter {
    /// What’s left to write: a value (a container’s member or item comes after a comma unless it’s the first, on a line
    /// of its own when laid out), or the end of a container.
    private enum Step {
        case value(RedisJSONDocumentValue, depth: Int, name: String?, isChild: Bool, comma: Bool)
        case close(String, depth: Int)
    }

    static func write(_ value: RedisJSONDocumentValue, to output: inout String, indent: String?, depth: Int) {
        var steps: [Step] = [.value(value, depth: depth, name: nil, isChild: false, comma: false)]
        while let step = steps.popLast() {
            switch step {
            case .close(let bracket, let depth):
                newline(&output, indent: indent, depth: depth)
                output += bracket
            case .value(let value, let depth, let name, let isChild, let comma):
                if comma { output += "," }
                if isChild { newline(&output, indent: indent, depth: depth) }
                if let name {
                    writeString(name, to: &output)
                    output += indent == nil ? ":" : ": "
                }
                switch value {
                case .object(let members):
                    guard !members.isEmpty else { output += "{}"; continue }
                    output += "{"
                    steps.append(.close("}", depth: depth))
                    for (offset, member) in members.enumerated().reversed() {
                        steps.append(.value(member.value, depth: depth + 1, name: member.name, isChild: true, comma: offset > 0))
                    }
                case .array(let items):
                    guard !items.isEmpty else { output += "[]"; continue }
                    output += "["
                    steps.append(.close("]", depth: depth))
                    for (offset, item) in items.enumerated().reversed() {
                        steps.append(.value(item, depth: depth + 1, name: nil, isChild: true, comma: offset > 0))
                    }
                case .string(let text): writeString(text, to: &output)
                case .number(let text): output += text
                case .bool(let flag): output += flag ? "true" : "false"
                case .null: output += "null"
                }
            }
        }
    }

    /// A string in double quotes with JSON’s escapes.
    static func writeString(_ text: String, to output: inout String) {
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

    private static func newline(_ output: inout String, indent: String?, depth: Int) {
        guard let indent else { return }
        output += "\n" + String(repeating: indent, count: depth)
    }
}

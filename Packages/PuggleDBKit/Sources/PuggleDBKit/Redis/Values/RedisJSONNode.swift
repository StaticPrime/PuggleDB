import Foundation

/// A value as a tree, the way the tree formats show it: JSON, and everything MessagePack, Pickle, Protobuf, PHP and
/// Java decode to. Objects keep their members in order, duplicates and all; numbers keep their exact text, so big
/// integers and long decimals survive.
public enum RedisJSONNode: Hashable, Sendable {
    case object([Member])
    case array([RedisJSONNode])
    case string(String)
    /// A number as its text: JSON’s digits (“12”, “-0.5”, “1e+21”, “123456789012345678901234567890”), or `NaN`,
    /// `Infinity` and `-Infinity` for the floats binary formats hold that JSON has no way to write.
    case number(String)
    case bool(Bool)
    case null

    /// One member of an object.
    public struct Member: Hashable, Sendable {
        /// The member’s name.
        public var key: String
        public var value: RedisJSONNode

        /// A member with a name and a value.
        public init(_ key: String, _ value: RedisJSONNode) {
            self.key = key
            self.value = value
        }
    }

    /// The deepest nesting PuggleDB reads: a value nested deeper shows as text, which keeps every tree within what can be
    /// shown, compared and freed safely.
    public static let maxDepth = 256
}

// MARK: Building

extension RedisJSONNode {
    /// A whole number, written in decimal.
    public static func integer<Value: BinaryInteger>(_ value: Value) -> RedisJSONNode {
        .number(String(value))
    }

    /// A 64-bit float, written with the fewest digits that read back as the same float, and always with a decimal
    /// point or an exponent so it reads back as a float (“1.0”, “0.1”, “1e+100”); `NaN`, `Infinity` and `-Infinity` for
    /// what JSON can’t write.
    public static func float(_ value: Double) -> RedisJSONNode {
        .number(floatText(value))
    }

    /// A 32-bit float, written with the fewest digits that read back as the same 32-bit float (“0.1”, not
    /// “0.10000000149011612”).
    public static func float(_ value: Float) -> RedisJSONNode {
        if value.isNaN { return .number("NaN") }
        if value.isInfinite { return .number(value < 0 ? "-Infinity" : "Infinity") }
        return .number(value.description)
    }

    static func floatText(_ value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
        return value.description
    }
}

// MARK: Reading

extension RedisJSONNode {
    /// Whether it’s an object or an array.
    public var isContainer: Bool {
        switch self {
        case .object, .array: true
        default: false
        }
    }

    /// An object’s members or an array’s elements, labeled by key or by index (“0”, “1”…), in order.
    public var children: [(label: String, node: RedisJSONNode)] {
        switch self {
        case .object(let members): members.map { ($0.key, $0.value) }
        case .array(let elements): elements.enumerated().map { (String($0.offset), $0.element) }
        default: []
        }
    }

    /// How many members or elements it has; 0 for a scalar.
    public var count: Int {
        switch self {
        case .object(let members): members.count
        case .array(let elements): elements.count
        default: 0
        }
    }

    /// The value of an object’s first member with this key.
    public subscript(key: String) -> RedisJSONNode? {
        if case .object(let members) = self { return members.first { $0.key == key }?.value }
        return nil
    }

    /// An array’s element at an index.
    public subscript(index: Int) -> RedisJSONNode? {
        if case .array(let elements) = self, elements.indices.contains(index) { return elements[index] }
        return nil
    }

    /// A string’s text.
    public var stringValue: String? {
        if case .string(let text) = self { text } else { nil }
    }

    /// A number’s text.
    public var numberText: String? {
        if case .number(let text) = self { text } else { nil }
    }

    /// How deeply it nests: 1 for a scalar or an empty container. Worked out without recursion.
    var depth: Int {
        var deepest = 0
        var pending: [(RedisJSONNode, Int)] = [(self, 1)]
        while let (node, level) = pending.popLast() {
            deepest = max(deepest, level)
            switch node {
            case .object(let members): pending += members.map { ($0.value, level + 1) }
            case .array(let elements): pending += elements.map { ($0, level + 1) }
            default: break
            }
        }
        return deepest
    }
}

// MARK: Text

extension RedisJSONNode {
    /// The value as JSON text. An `indent` of 0 writes it compactly, with no spaces at all; otherwise each member or
    /// element is on a line of its own, indented by `indent` spaces a level, members as `"key": value`, and empty
    /// containers as `{}` and `[]`. Strings are escaped the way JSON serializers do (quotes, backslashes and control
    /// characters only); numbers are written as their text.
    public func text(indent: Int = 4) -> String {
        var output = ""
        write(to: &output, indent: max(indent, 0), level: 0, oneLine: false)
        return output
    }

    /// The value as compact JSON text, with no spaces.
    public var compactText: String { text(indent: 0) }

    /// The value as JSON on one line, with a space after each colon and comma, for previews.
    public var oneLineText: String {
        var output = ""
        write(to: &output, indent: 0, level: 0, oneLine: true)
        return output
    }

    /// What’s left to write: a node at a level, or punctuation already worked out.
    private enum Pending {
        case node(RedisJSONNode, level: Int)
        case text(String)
    }

    /// Writes the value without recursion, so no nesting can exhaust the stack.
    private func write(to output: inout String, indent: Int, level: Int, oneLine: Bool) {
        var pending = [Pending.node(self, level: level)]
        let separator = oneLine ? ", " : ","
        let colon = indent > 0 || oneLine ? ": " : ":"
        while let next = pending.popLast() {
            switch next {
            case .text(let text):
                output += text
            case .node(let node, let level):
                switch node {
                case .object(let members) where !members.isEmpty:
                    output += "{"
                    pending.append(.text(Self.newline(indent: indent, level: level) + "}"))
                    for (index, member) in members.enumerated().reversed() {
                        pending.append(.node(member.value, level: level + 1))
                        var prefix = index > 0 ? separator : ""
                        prefix += Self.newline(indent: indent, level: level + 1)
                        Self.writeString(member.key, to: &prefix)
                        pending.append(.text(prefix + colon))
                    }
                case .array(let elements) where !elements.isEmpty:
                    output += "["
                    pending.append(.text(Self.newline(indent: indent, level: level) + "]"))
                    for (index, element) in elements.enumerated().reversed() {
                        pending.append(.node(element, level: level + 1))
                        pending.append(.text((index > 0 ? separator : "") + Self.newline(indent: indent, level: level + 1)))
                    }
                case .object: output += "{}"
                case .array: output += "[]"
                case .string(let text): Self.writeString(text, to: &output)
                case .number(let text): output += text
                case .bool(let value): output += value ? "true" : "false"
                case .null: output += "null"
                }
            }
        }
    }

    private static func newline(indent: Int, level: Int) -> String {
        indent > 0 ? "\n" + String(repeating: " ", count: indent * level) : ""
    }

    /// A string as a JSON string literal, in double quotes.
    static func quoted(_ text: String) -> String {
        var output = ""
        writeString(text, to: &output)
        return output
    }

    /// Writes a JSON string literal: `\"`, `\\`, `\b`, `\f`, `\n`, `\r` and `\t`, other control characters as `\u00XX`
    /// in lowercase hex, and everything else as it is.
    static func writeString(_ text: String, to output: inout String) {
        output += "\""
        let needsEscaping = text.utf8.contains { $0 < 0x20 || $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\\") }
        guard needsEscaping else {
            output += text
            output += "\""
            return
        }
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\u{08}": output += "\\b"
            case "\u{0C}": output += "\\f"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\u{00}"..."\u{1F}": output += "\\u00" + RedisTextEscaping.hexPair(UInt8(scalar.value))
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
    }
}

import Foundation

/// A JSON value as the stand-in reads and writes AWS's JSON bodies. Numbers are kept as the text JSONSerialization
/// reads them as ("1.0" reads as 1), and item data is never written back through it: DynamoDB's own numbers are strings
/// inside items, and data-plane bodies are edited on their bytes (`DynamoDBStandInJSONBytes`). It's `Sendable`, so
/// errors and replies carry it across tasks.
package indirect enum DynamoDBStandInJSON: Sendable, Hashable {
    case null
    case bool(Bool)
    /// A number, as its text: "25", "0.5".
    case number(String)
    case string(String)
    case array([DynamoDBStandInJSON])
    case object([String: DynamoDBStandInJSON])

    /// The value `data` holds; nil when it isn't JSON.
    package init?(data: Data) {
        guard let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        self.init(any: any)
    }

    /// The value of something `JSONSerialization` read.
    package init(any: Any) {
        switch any {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
            self = .bool(number.boolValue)
        case let number as NSNumber:
            self = .number(number.stringValue)
        case let text as String:
            self = .string(text)
        case let list as [Any]:
            self = .array(list.map(DynamoDBStandInJSON.init(any:)))
        case let object as [String: Any]:
            self = .object(object.mapValues(DynamoDBStandInJSON.init(any:)))
        default:
            self = .null
        }
    }

    // MARK: Reading

    /// The member `key` of an object; nil for anything else, or when it has none. Setting it on an object sets or (with
    /// nil) removes the member; on anything else it changes nothing.
    package subscript(key: String) -> DynamoDBStandInJSON? {
        get {
            if case .object(let members) = self { return members[key] }
            return nil
        }
        set {
            guard case .object(var members) = self else { return }
            members[key] = newValue
            self = .object(members)
        }
    }

    /// The text of a string; nil for anything else.
    package var string: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    /// A whole number, from a number or its text; nil for anything else.
    package var int: Int? {
        switch self {
        case .number(let text), .string(let text): Int(text)
        default: nil
        }
    }

    package var bool: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    package var array: [DynamoDBStandInJSON]? {
        if case .array(let values) = self { return values }
        return nil
    }

    package var object: [String: DynamoDBStandInJSON]? {
        if case .object(let members) = self { return members }
        return nil
    }

    // MARK: Writing

    /// The value as compact JSON, members in key order.
    package var data: Data {
        var bytes: [UInt8] = []
        write(into: &bytes)
        return Data(bytes)
    }

    /// The value as compact JSON text.
    package var text: String {
        String(decoding: data, as: UTF8.self)
    }

    private func write(into bytes: inout [UInt8]) {
        switch self {
        case .null: bytes += Array("null".utf8)
        case .bool(let value): bytes += Array((value ? "true" : "false").utf8)
        case .number(let text): bytes += Array(text.utf8)
        case .string(let text): Self.write(text, into: &bytes)
        case .array(let values):
            bytes.append(UInt8(ascii: "["))
            for (index, value) in values.enumerated() {
                if index > 0 { bytes.append(UInt8(ascii: ",")) }
                value.write(into: &bytes)
            }
            bytes.append(UInt8(ascii: "]"))
        case .object(let members):
            bytes.append(UInt8(ascii: "{"))
            for (index, key) in members.keys.sorted().enumerated() {
                if index > 0 { bytes.append(UInt8(ascii: ",")) }
                Self.write(key, into: &bytes)
                bytes.append(UInt8(ascii: ":"))
                members[key]?.write(into: &bytes)
            }
            bytes.append(UInt8(ascii: "}"))
        }
    }

    /// A JSON string: quotes, backslashes and control characters escaped, everything else as UTF-8.
    private static func write(_ text: String, into bytes: inout [UInt8]) {
        bytes.append(UInt8(ascii: "\""))
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "\""): bytes += [UInt8(ascii: "\\"), UInt8(ascii: "\"")]
            case UInt8(ascii: "\\"): bytes += [UInt8(ascii: "\\"), UInt8(ascii: "\\")]
            case 0x0A: bytes += [UInt8(ascii: "\\"), UInt8(ascii: "n")]
            case 0x0D: bytes += [UInt8(ascii: "\\"), UInt8(ascii: "r")]
            case 0x09: bytes += [UInt8(ascii: "\\"), UInt8(ascii: "t")]
            case 0..<0x20:
                let hex = Array("0123456789abcdef".utf8)
                bytes += Array("\\u00".utf8) + [hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]]
            default: bytes.append(byte)
            }
        }
        bytes.append(UInt8(ascii: "\""))
    }
}

extension DynamoDBStandInJSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    package init(stringLiteral value: String) { self = .string(value) }
    package init(integerLiteral value: Int) { self = .number(String(value)) }
    package init(booleanLiteral value: Bool) { self = .bool(value) }
    package init(arrayLiteral elements: DynamoDBStandInJSON...) { self = .array(elements) }
    package init(dictionaryLiteral elements: (String, DynamoDBStandInJSON)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    package init(nilLiteral: ()) { self = .null }
}

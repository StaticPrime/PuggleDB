import Foundation

extension BSONType {
    /// The type's name as the results show it: "String", "Int32", "ObjectId", "Object", "Array", …
    public var displayName: String {
        switch self {
        case .double: "Double"
        case .string: "String"
        case .document: "Object"
        case .array: "Array"
        case .binary: "Binary"
        case .undefined: "Undefined"
        case .objectId: "ObjectId"
        case .bool: "Boolean"
        case .date: "Date"
        case .null: "Null"
        case .regex: "Regular Expression"
        case .dbPointer: "DBPointer"
        case .javascript: "JavaScript"
        case .symbol: "Symbol"
        case .javascriptWithScope: "JavaScript with Scope"
        case .int32: "Int32"
        case .timestamp: "Timestamp"
        case .int64: "Int64"
        case .decimal128: "Decimal128"
        case .minKey: "MinKey"
        case .maxKey: "MaxKey"
        }
    }

    /// The type's `$type` alias, as queries name it: "string", "int", "long", "objectId", …
    public var queryAlias: String {
        switch self {
        case .double: "double"
        case .string: "string"
        case .document: "object"
        case .array: "array"
        case .binary: "binData"
        case .undefined: "undefined"
        case .objectId: "objectId"
        case .bool: "bool"
        case .date: "date"
        case .null: "null"
        case .regex: "regex"
        case .dbPointer: "dbPointer"
        case .javascript: "javascript"
        case .symbol: "symbol"
        case .javascriptWithScope: "javascriptWithScope"
        case .int32: "int"
        case .timestamp: "timestamp"
        case .int64: "long"
        case .decimal128: "decimal"
        case .minKey: "minKey"
        case .maxKey: "maxKey"
        }
    }

    /// The types people pick from when they change a value's type or ask for one in a query, most common first.
    public static let editableTypes: [BSONType] = [
        .string, .int32, .int64, .double, .decimal128, .bool, .date, .objectId, .null, .document, .array, .binary,
        .regex, .timestamp, .javascript, .minKey, .maxKey,
    ]

    /// Whether the type is a number (Int32, Int64, Double or Decimal128).
    public var isNumber: Bool {
        switch self {
        case .int32, .int64, .double, .decimal128: true
        default: false
        }
    }
}

extension BSONValue {
    /// The type's name, with UUIDs named as such: "UUID" for a standard (subtype 4) binary UUID.
    public var typeDisplayName: String {
        if case .binary(let binary) = self, binary.uuid != nil { return "UUID" }
        return type.displayName
    }

    /// How a value reads in a table cell or a tree row: short, on one line. Objects and arrays are summarized
    /// ("{ 3 fields }", "[ 5 elements ]"); everything else is its shell-syntax text, except strings, which show bare,
    /// and long text, which ends in "…" after `limit` characters.
    public func cellText(limit: Int = 300) -> String {
        let text: String
        switch self {
        case .document(let document):
            text = document.isEmpty ? "{ }" : "{ \(document.count) \(document.count == 1 ? "field" : "fields") }"
        case .array(let elements):
            text = elements.isEmpty ? "[ ]" : "[ \(elements.count) \(elements.count == 1 ? "element" : "elements") ]"
        case .string(let string):
            text = string.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        default:
            text = ShellSyntax.format(self)
        }
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    /// Whether the value has children to show (an object or array with something in it).
    public var hasChildren: Bool {
        switch self {
        case .document(let document): !document.isEmpty
        case .array(let elements): !elements.isEmpty
        default: false
        }
    }

    /// The value's children as (key, value) pairs: an object's fields, or an array's elements keyed "0", "1", …
    public var children: [(key: String, value: BSONValue)] {
        switch self {
        case .document(let document): document.map { ($0.key, $0.value) }
        case .array(let elements): elements.enumerated().map { (String($0.offset), $0.element) }
        default: []
        }
    }
}

/// A field's place in a document: its keys from the top, `["address", "city"]` or `["tags", "0"]`.
public struct FieldPath: Hashable, Sendable, Codable, CustomStringConvertible {
    public var keys: [String]

    public init(_ keys: [String]) {
        self.keys = keys
    }

    /// From dotted text: "address.city".
    public init(dotted: String) {
        keys = dotted.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    }

    /// "address.city", as queries name fields.
    public var dotted: String { keys.joined(separator: ".") }
    public var description: String { dotted }
    public var isEmpty: Bool { keys.isEmpty }
    public var last: String? { keys.last }

    public func appending(_ key: String) -> FieldPath { FieldPath(keys + [key]) }

    /// The same path with array positions left out ("items.0.price" → "items.price"), as a query names a field
    /// inside the elements of an array.
    public func withoutArrayIndexes(in document: BSONDocument) -> FieldPath {
        var result: [String] = []
        var current: BSONValue? = .document(document)
        for key in keys {
            switch current {
            case .array(let elements)?:
                if let index = Int(key), elements.indices.contains(index) {
                    current = elements[index]
                    continue
                }
                current = nil
                result.append(key)
            case .document(let inner)?:
                current = inner[key]
                result.append(key)
            default:
                current = nil
                result.append(key)
            }
        }
        return FieldPath(result)
    }
}

extension BSONDocument {
    /// The value at a path, following objects by key and arrays by position; nil if there's nothing there.
    public func value(at path: FieldPath) -> BSONValue? {
        var current: BSONValue = .document(self)
        for key in path.keys {
            switch current {
            case .document(let document):
                guard let next = document[key] else { return nil }
                current = next
            case .array(let elements):
                guard let index = Int(key), elements.indices.contains(index) else { return nil }
                current = elements[index]
            default:
                return nil
            }
        }
        return current
    }

    /// A copy with the value at `path` replaced (or added, at the end of its object), creating objects on the way
    /// when they're missing. Returns nil when the path runs into a value that isn't an object or array, or past an
    /// array's end.
    public func setting(_ value: BSONValue, at path: FieldPath) -> BSONDocument? {
        guard let first = path.keys.first else { return nil }
        let rest = FieldPath(Array(path.keys.dropFirst()))
        var copy = self
        if rest.isEmpty {
            copy[first] = value
            return copy
        }
        let child = self[first] ?? .document([:])
        guard let updated = child.setting(value, at: rest) else { return nil }
        copy[first] = updated
        return copy
    }

    /// A copy without the field at `path` (an array element is removed, closing the gap). Nil when there's no such
    /// field.
    public func removing(at path: FieldPath) -> BSONDocument? {
        guard let first = path.keys.first, let child = self[first] else { return nil }
        var copy = self
        if path.keys.count == 1 {
            copy[first] = nil
            return copy
        }
        guard let updated = child.removing(at: FieldPath(Array(path.keys.dropFirst()))) else { return nil }
        copy[first] = updated
        return copy
    }

    /// A copy with a field renamed in place, keeping its position. Nil when there's no such field or the new name
    /// is taken.
    public func renaming(_ key: String, to newKey: String) -> BSONDocument? {
        // Names are matched byte for byte, as everywhere in BSONDocument: "é" written two ways is two different names.
        let isSameName = key.utf8.elementsEqual(newKey.utf8)
        guard let index = elements.firstIndex(where: { $0.key.utf8.elementsEqual(key.utf8) }), self[newKey] == nil || isSameName else {
            return nil
        }
        var elements = self.elements
        elements[index].key = newKey
        return BSONDocument(elements: elements)
    }
}

extension BSONValue {
    fileprivate func setting(_ value: BSONValue, at path: FieldPath) -> BSONValue? {
        switch self {
        case .document(let document):
            return document.setting(value, at: path).map(BSONValue.document)
        case .array(var elements):
            guard let first = path.keys.first, let index = Int(first), elements.indices.contains(index) else { return nil }
            let rest = FieldPath(Array(path.keys.dropFirst()))
            if rest.isEmpty {
                elements[index] = value
            } else {
                guard let updated = elements[index].setting(value, at: rest) else { return nil }
                elements[index] = updated
            }
            return .array(elements)
        default:
            return nil
        }
    }

    fileprivate func removing(at path: FieldPath) -> BSONValue? {
        switch self {
        case .document(let document):
            return document.removing(at: path).map(BSONValue.document)
        case .array(var elements):
            guard let first = path.keys.first, let index = Int(first), elements.indices.contains(index) else { return nil }
            let rest = FieldPath(Array(path.keys.dropFirst()))
            if rest.isEmpty {
                elements.remove(at: index)
            } else {
                guard let updated = elements[index].removing(at: rest) else { return nil }
                elements[index] = updated
            }
            return .array(elements)
        default:
            return nil
        }
    }
}

/// The columns a table of documents shows: every field name that appears at the top level of any of them, in the
/// order they first appear, `_id` first.
public enum TableColumns {
    public static func keys(of documents: [BSONDocument]) -> [String] {
        var seen: Set<String> = []
        var keys: [String] = []
        for document in documents {
            for element in document where seen.insert(element.key).inserted {
                keys.append(element.key)
            }
        }
        if let index = keys.firstIndex(of: "_id"), index > 0 {
            keys.remove(at: index)
            keys.insert("_id", at: 0)
        }
        return keys
    }
}

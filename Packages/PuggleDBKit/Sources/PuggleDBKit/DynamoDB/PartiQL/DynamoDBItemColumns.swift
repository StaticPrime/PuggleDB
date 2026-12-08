import Foundation

/// Items laid out in columns, for a grid: one column per attribute seen, the key attributes first (the partition key,
/// then the sort key) and the rest in the order they first appear; each row an item's values by column, nil where the
/// item hasn't the attribute. A column knows every type its values had, since an attribute can hold a string in one
/// item and a number in the next.
public struct DynamoDBItemColumns: Hashable, Sendable {
    public struct Column: Hashable, Sendable {
        public var name: String
        /// The types its values had, in the order first seen.
        public var types: [DynamoDBValueType]
        /// It's one of the table's (or index's) key attributes.
        public var isKey: Bool

        public init(name: String, types: [DynamoDBValueType] = [], isKey: Bool = false) {
            self.name = name
            self.types = types
            self.isKey = isKey
        }

        /// Its type in words: "Number", "String or Number", "Map"; "" before any value.
        public var typeName: String {
            switch types.count {
            case 0: ""
            case 1: types[0].displayName
            case 2: types[0].displayName + " or " + types[1].displayName
            default: "Mixed (" + types.map(\.rawValue).joined(separator: ", ") + ")"
            }
        }

        /// Its only type, when every value had the same one.
        public var type: DynamoDBValueType? { types.count == 1 ? types[0] : nil }
    }

    public var columns: [Column]
    /// Each item's values, in column order; nil where it hasn't the attribute.
    public var rows: [[DynamoDBValue?]]

    /// The items' columns; `keys` are the key attributes' names, partition key first.
    public init(items: [DynamoDBItem], keys: [String] = []) {
        var order: [String] = []
        var seen: Set<String> = []
        var types: [String: [DynamoDBValueType]] = [:]
        for item in items {
            for attribute in item.attributes {
                if seen.insert(attribute.name).inserted { order.append(attribute.name) }
                if !(types[attribute.name] ?? []).contains(attribute.value.type) { types[attribute.name, default: []].append(attribute.value.type) }
            }
        }
        let keyNames = keys.filter(seen.contains)
        let names = keyNames + order.filter { !keyNames.contains($0) }
        columns = names.map { Column(name: $0, types: types[$0] ?? [], isKey: keyNames.contains($0)) }
        rows = items.map { item in names.map { item[$0] } }
    }

    /// A value as a grid cell's text: a string as it is, a number's exact text, `true` or `false`, `NULL`, binary data
    /// in base64, and a map, list or set as compact JSON (a set as an array).
    public static func cellText(_ value: DynamoDBValue) -> String {
        switch value {
        case .string(let text): text
        case .number(let number): number.text
        case .bool(let flag): flag ? "true" : "false"
        case .null: "NULL"
        case .binary(let data): data.base64EncodedString()
        case .stringSet, .numberSet, .binarySet, .map, .list: DynamoDBPlainJSON.text(value)
        }
    }

    /// The value a cell's text stands for in a column of `type`: the reverse of `cellText` (a set's array read back as
    /// the set); nil when the text doesn't read as one.
    public static func value(fromCellText text: String, type: DynamoDBValueType) -> DynamoDBValue? {
        switch type {
        case .string: return .string(text)
        case .number: return DynamoDBValue.number(text)
        case .bool: return text == "true" ? .bool(true) : text == "false" ? .bool(false) : nil
        case .null: return text == "NULL" ? .null : nil
        case .binary: return Data(base64Encoded: text).map { .binary($0) }
        case .map, .list:
            guard let value = try? DynamoDBPlainJSON.value(from: text), value.type == type else { return nil }
            return value
        case .stringSet, .numberSet, .binarySet:
            guard case .list(let items)? = try? DynamoDBPlainJSON.value(from: text) else { return nil }
            switch type {
            case .stringSet:
                let texts = items.compactMap(\.stringValue)
                return texts.count == items.count && !texts.isEmpty ? .stringSet(texts) : nil
            case .numberSet:
                let numbers = items.compactMap(\.numberValue)
                return numbers.count == items.count && !numbers.isEmpty ? .numberSet(numbers) : nil
            default:
                let blobs = items.compactMap { $0.stringValue.flatMap { Data(base64Encoded: $0) } }
                return blobs.count == items.count && !blobs.isEmpty ? .binarySet(blobs) : nil
            }
        }
    }
}

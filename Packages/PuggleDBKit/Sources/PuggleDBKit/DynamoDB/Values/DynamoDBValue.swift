import Foundation

/// The ten types a DynamoDB attribute value can have, by the tags DynamoDB JSON uses for them.
public enum DynamoDBValueType: String, Hashable, Sendable, Codable, CaseIterable {
    case string = "S"
    case number = "N"
    case binary = "B"
    case stringSet = "SS"
    case numberSet = "NS"
    case binarySet = "BS"
    case map = "M"
    case list = "L"
    case null = "NULL"
    case bool = "BOOL"

    /// What the item views call it: "String", "Number Set".
    public var displayName: String {
        switch self {
        case .string: "String"
        case .number: "Number"
        case .binary: "Binary"
        case .stringSet: "String Set"
        case .numberSet: "Number Set"
        case .binarySet: "Binary Set"
        case .map: "Map"
        case .list: "List"
        case .null: "Null"
        case .bool: "Boolean"
        }
    }

    /// Whether a table's or an index's key attribute may have it: only S, N and B.
    public var isKeyType: Bool {
        self == .string || self == .number || self == .binary
    }

    /// Whether it's one of the three set types.
    public var isSet: Bool {
        self == .stringSet || self == .numberSet || self == .binarySet
    }
}

/// One DynamoDB attribute value (`AttributeValue`): a string, a number kept as its exact text, binary data, a set of
/// any of the three, a map, a list, null or a Boolean.
///
/// Sets keep the order they were read in, for showing, but compare as sets: `["a","b"]` equals `["b","a"]`. Maps keep
/// their attributes in order and compare regardless of it (`DynamoDBItem`). Numbers compare by value.
public indirect enum DynamoDBValue: Hashable, Sendable {
    case string(String)
    case number(DynamoDBNumber)
    case binary(Data)
    case stringSet([String])
    case numberSet([DynamoDBNumber])
    case binarySet([Data])
    case map(DynamoDBItem)
    case list([DynamoDBValue])
    case null
    case bool(Bool)

    /// Its type.
    public var type: DynamoDBValueType {
        switch self {
        case .string: .string
        case .number: .number
        case .binary: .binary
        case .stringSet: .stringSet
        case .numberSet: .numberSet
        case .binarySet: .binarySet
        case .map: .map
        case .list: .list
        case .null: .null
        case .bool: .bool
        }
    }

    /// A number from its text; nil when the text isn't a number.
    public static func number(_ text: String) -> DynamoDBValue? {
        DynamoDBNumber(text).map { .number($0) }
    }

    /// The string, for S; nil otherwise.
    public var stringValue: String? {
        if case .string(let text) = self { text } else { nil }
    }

    /// The number, for N; nil otherwise.
    public var numberValue: DynamoDBNumber? {
        if case .number(let number) = self { number } else { nil }
    }

    /// The map, for M; nil otherwise.
    public var mapValue: DynamoDBItem? {
        if case .map(let map) = self { map } else { nil }
    }

    /// The list, for L; nil otherwise.
    public var listValue: [DynamoDBValue]? {
        if case .list(let list) = self { list } else { nil }
    }

    /// How many levels deep it nests: 1 for a scalar or a set, one more for each map or list around a value. DynamoDB
    /// takes at most 32.
    public var depth: Int {
        switch self {
        case .map(let map): 1 + (map.attributes.map(\.value.depth).max() ?? 0)
        case .list(let list): 1 + (list.map(\.depth).max() ?? 0)
        default: 1
        }
    }

    /// The bytes it counts for in an item's size, as DynamoDB counts them: a string's UTF-8 bytes, binary data's own
    /// bytes, a number's stored size, 1 for null and a Boolean, the sum of a set's elements, and for a map or a list 3
    /// bytes plus 1 per element plus the elements (and a map's names).
    public var storedSize: Int {
        switch self {
        case .string(let text): text.utf8.count
        case .number(let number): number.storedSize
        case .binary(let data): data.count
        case .stringSet(let texts): texts.reduce(0) { $0 + $1.utf8.count }
        case .numberSet(let numbers): numbers.reduce(0) { $0 + $1.storedSize }
        case .binarySet(let items): items.reduce(0) { $0 + $1.count }
        case .map(let map): 3 + map.attributes.reduce(0) { $0 + 1 + $1.name.utf8.count + $1.value.storedSize }
        case .list(let list): 3 + list.reduce(0) { $0 + 1 + $1.storedSize }
        case .null, .bool: 1
        }
    }

    public static func == (lhs: DynamoDBValue, rhs: DynamoDBValue) -> Bool {
        switch (lhs, rhs) {
        case (.string(let a), .string(let b)): a == b
        case (.number(let a), .number(let b)): a == b
        case (.binary(let a), .binary(let b)): a == b
        case (.stringSet(let a), .stringSet(let b)): a.count == b.count && Set(a) == Set(b)
        case (.numberSet(let a), .numberSet(let b)): a.count == b.count && Set(a) == Set(b)
        case (.binarySet(let a), .binarySet(let b)): a.count == b.count && Set(a) == Set(b)
        case (.map(let a), .map(let b)): a == b
        case (.list(let a), .list(let b)): a == b
        case (.null, .null): true
        case (.bool(let a), .bool(let b)): a == b
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(type)
        switch self {
        case .string(let text): hasher.combine(text)
        case .number(let number): hasher.combine(number)
        case .binary(let data): hasher.combine(data)
        // Sets hash by their elements in any order: equal sets hash alike.
        case .stringSet(let texts): hasher.combine(Set(texts))
        case .numberSet(let numbers): hasher.combine(Set(numbers))
        case .binarySet(let items): hasher.combine(Set(items))
        case .map(let map): hasher.combine(map)
        case .list(let list): hasher.combine(list)
        case .null: break
        case .bool(let value): hasher.combine(value)
        }
    }
}

extension DynamoDBValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral {
    public init(stringLiteral value: String) {
        self = .string(value)
    }

    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }

    public init(integerLiteral value: Int) {
        self = .number(DynamoDBNumber(value))
    }
}

/// An attribute: its name and value.
public struct DynamoDBAttribute: Hashable, Sendable {
    public var name: String
    public var value: DynamoDBValue

    public init(name: String, value: DynamoDBValue) {
        self.name = name
        self.value = value
    }
}

/// Attribute names and their values, in the order they were read or added: an item, a key, or a map value (M). Each
/// name appears once. Two items with the same attributes are equal whatever their order, as DynamoDB sees them.
public struct DynamoDBItem: Hashable, Sendable, ExpressibleByDictionaryLiteral {
    /// The attributes, in order.
    public private(set) var attributes: [DynamoDBAttribute]

    /// An item of `attributes`; a name given again replaces the earlier value where it was.
    public init(_ attributes: [DynamoDBAttribute] = []) {
        self.attributes = []
        for attribute in attributes { self[attribute.name] = attribute.value }
    }

    /// An item of the pairs, in order.
    public init(dictionaryLiteral elements: (String, DynamoDBValue)...) {
        self.init(elements.map { DynamoDBAttribute(name: $0.0, value: $0.1) })
    }

    /// The attributes' names, in order.
    public var names: [String] { attributes.map(\.name) }

    public var count: Int { attributes.count }

    public var isEmpty: Bool { attributes.isEmpty }

    /// The value of the attribute named `name`. Setting a value replaces it where it is, or adds it at the end;
    /// setting nil removes it.
    public subscript(name: String) -> DynamoDBValue? {
        get { attributes.first { $0.name == name }?.value }
        set {
            let index = attributes.firstIndex { $0.name == name }
            switch (index, newValue) {
            case (let index?, let value?): attributes[index].value = value
            case (let index?, nil): attributes.remove(at: index)
            case (nil, let value?): attributes.append(DynamoDBAttribute(name: name, value: value))
            case (nil, nil): break
            }
        }
    }

    /// The item with only the attributes named in `names`, in the item's order: a key from an item.
    public func only(_ names: some Sequence<String>) -> DynamoDBItem {
        let wanted = Set(names)
        return DynamoDBItem(attributes.filter { wanted.contains($0.name) })
    }

    /// The item's size as DynamoDB counts it against the 400 KB limit: each attribute's name in UTF-8 plus its value's
    /// stored size.
    public var storedSize: Int {
        attributes.reduce(0) { $0 + $1.name.utf8.count + $1.value.storedSize }
    }

    /// DynamoDB's limit on an item's size: 400 KB.
    public static let maxStoredSize = 400 * 1024

    public static func == (lhs: DynamoDBItem, rhs: DynamoDBItem) -> Bool {
        guard lhs.attributes.count == rhs.attributes.count else { return false }
        if lhs.attributes == rhs.attributes { return true }
        return lhs.attributes.allSatisfy { rhs[$0.name] == $0.value }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(attributes.count)
        for attribute in attributes.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
            hasher.combine(attribute.name)
            hasher.combine(attribute.value)
        }
    }
}

/// An ordered BSON document. Order is part of the value: sort specs, index
/// keys and command documents depend on it, so this is never a `Dictionary`. Duplicate keys
/// read from the wire are kept as they are.
public struct BSONDocument: Sendable, Hashable, RandomAccessCollection, ExpressibleByDictionaryLiteral {
    public private(set) var elements: [BSONElement]

    public init() {
        elements = []
    }

    public init(elements: [BSONElement]) {
        self.elements = elements
    }

    /// Dictionary literals keep their source order: `["find": .string("orders"), "limit": .int32(50)]`.
    public init(dictionaryLiteral pairs: (String, BSONValue)...) {
        elements = pairs.map { BSONElement(key: $0.0, value: $0.1) }
    }

    // MARK: Collection

    public var startIndex: Int { elements.startIndex }
    public var endIndex: Int { elements.endIndex }
    public subscript(position: Int) -> BSONElement { elements[position] }

    // MARK: Keys

    public var keys: [String] { elements.map(\.key) }

    /// The value of the first element with this key. Setting replaces that element's value in
    /// place (keeping its position) or appends; setting nil removes it.
    public subscript(key: String) -> BSONValue? {
        get { elements.first { $0.key.utf8.elementsEqual(key.utf8) }?.value }
        set {
            let index = elements.firstIndex { $0.key.utf8.elementsEqual(key.utf8) }
            switch (index, newValue) {
            case let (index?, value?): elements[index].value = value
            case let (index?, nil): elements.remove(at: index)
            case let (nil, value?): elements.append(BSONElement(key: key, value: value))
            case (nil, nil): break
            }
        }
    }

    public mutating func append(_ key: String, _ value: BSONValue) {
        elements.append(BSONElement(key: key, value: value))
    }

    /// Returns a copy with the element appended, for building command documents fluently.
    public func appending(_ key: String, _ value: BSONValue) -> BSONDocument {
        var copy = self
        copy.append(key, value)
        return copy
    }
}

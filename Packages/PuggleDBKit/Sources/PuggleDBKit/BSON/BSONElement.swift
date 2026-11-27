/// One key/value pair of a `BSONDocument`. Keys compare by UTF-8 bytes, like values.
public struct BSONElement: Sendable, Hashable {
    public var key: String
    public var value: BSONValue

    public init(key: String, value: BSONValue) {
        self.key = key
        self.value = value
    }

    public static func == (lhs: BSONElement, rhs: BSONElement) -> Bool {
        lhs.key.utf8.elementsEqual(rhs.key.utf8) && lhs.value == rhs.value
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(value)
    }
}

extension BSONValue {
    /// Any integer-valued number: Int32, Int64, or a Double with no fraction. For reading counts
    /// and IDs from replies, whose numeric type varies between servers and proxies.
    public var exactInteger: Int? {
        switch self {
        case .int32(let int): Int(int)
        case .int64(let int): Int(exactly: int)
        case .double(let double): Int(exactly: double)
        default: nil
        }
    }

    public var stringValue: String? {
        if case .string(let string) = self { string } else { nil }
    }

    public var documentValue: BSONDocument? {
        if case .document(let document) = self { document } else { nil }
    }

    public var arrayValue: [BSONValue]? {
        if case .array(let elements) = self { elements } else { nil }
    }

    /// An integer as the smallest BSON type that holds it, the way the shell sends command numbers.
    public static func integer(_ value: Int) -> BSONValue {
        Int32(exactly: value).map(BSONValue.int32) ?? .int64(Int64(value))
    }
}

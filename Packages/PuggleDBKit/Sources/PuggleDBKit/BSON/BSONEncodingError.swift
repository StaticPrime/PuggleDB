/// A value BSON can't represent: null bytes where the format uses NUL-terminated strings.
public enum BSONEncodingError: Error, Sendable, Hashable {
    case nullInFieldName(String)
    case nullInRegex(pattern: String, options: String)
    /// Documents and arrays nest deeper than the limit (`BSONNesting`).
    case nestedTooDeeply
}

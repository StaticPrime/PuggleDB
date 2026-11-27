/// BSON bytes that can't be read even with a liberal reading of the spec.
public struct BSONDecodingError: Error, Sendable, Hashable, CustomStringConvertible {
    public var reason: String
    /// Byte offset where reading failed.
    public var offset: Int
    /// The bytes are well formed, but a string or field name isn't valid UTF-8, so a lenient
    /// reading (`BSONDocument.readingInvalidUTF8`) can still show them.
    public var isInvalidUTF8: Bool

    public init(_ reason: String, offset: Int, isInvalidUTF8: Bool = false) {
        self.reason = reason
        self.offset = offset
        self.isInvalidUTF8 = isInvalidUTF8
    }

    public var description: String { "Invalid BSON at byte \(offset): \(reason)" }
}

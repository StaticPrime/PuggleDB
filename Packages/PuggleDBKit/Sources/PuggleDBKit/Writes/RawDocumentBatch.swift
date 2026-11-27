/// One document as its encoded BSON bytes, which is how documents reach the write port: nothing
/// between the caller and the server re-encodes them, so no type can drift.
public struct EncodedDocument: Hashable, Sendable {
    /// Exactly one framed document: a length prefix that matches, and a trailing NUL.
    public let bytes: ArraySlice<UInt8>

    /// Encodes a document, which may nest MongoDB's 100 levels and no deeper (`BSONNesting`).
    public init(_ document: BSONDocument) throws(BSONEncodingError) {
        bytes = ArraySlice(try document.bsonBytes(maxLevels: BSONNesting.maxLevels))
    }

    /// Takes bytes from elsewhere (a file being imported) as they are, once their framing checks out. Their
    /// contents aren't read: the server checks them as it does every write.
    public init(bytes: some Collection<UInt8>) throws(BSONDecodingError) {
        let bytes = ArraySlice(bytes)
        try Self.checkFraming(bytes)
        self.bytes = bytes
    }

    /// Bytes framed by construction (a slice of a batch's buffer, a statement Core built), so
    /// they aren't checked again.
    init(framed bytes: ArraySlice<UInt8>) {
        self.bytes = bytes
    }

    public var count: Int { bytes.count }

    /// The document itself, read strictly, for code that needs its values (the fake server).
    public func decoded() throws(BSONDecodingError) -> BSONDocument {
        try BSONDocument(bsonBytes: bytes, maxLevels: BSONNesting.maxLevels)
    }

    /// One document's framing: at least 5 bytes, a length prefix equal to the byte count, and a
    /// trailing NUL. A torn file fails here instead of reaching a server.
    static func checkFraming(_ bytes: ArraySlice<UInt8>) throws(BSONDecodingError) {
        guard bytes.count >= 5 else { throw BSONDecodingError("a document needs at least 5 bytes, not \(bytes.count)", offset: 0) }
        let start = bytes.startIndex
        // Little-endian, assembled byte by byte.
        let length = Int(Int32(bitPattern: UInt32(bytes[start])
            | UInt32(bytes[start + 1]) << 8
            | UInt32(bytes[start + 2]) << 16
            | UInt32(bytes[start + 3]) << 24))
        guard length == bytes.count else {
            throw BSONDecodingError("the length prefix says \(length) bytes, but the document has \(bytes.count)", offset: 0)
        }
        guard bytes[bytes.endIndex - 1] == 0 else { throw BSONDecodingError("the document doesn't end with a NUL byte", offset: bytes.count - 1) }
    }
}

/// Documents laid end to end in one buffer, as the write port takes them: a batch of
/// thousands costs one allocation, and an import can fill one straight from a file.
public struct RawDocumentBatch: Hashable, Sendable, RandomAccessCollection {
    public private(set) var bytes: [UInt8] = []
    private var ranges: [Range<Int>] = []

    public init() {}

    public init(_ documents: [BSONDocument]) throws(BSONEncodingError) {
        for document in documents {
            try append(document)
        }
    }

    public mutating func append(_ document: BSONDocument) throws(BSONEncodingError) {
        append(try EncodedDocument(document))
    }

    public mutating func append(_ document: EncodedDocument) {
        let start = bytes.count
        bytes.append(contentsOf: document.bytes)
        ranges.append(start..<bytes.count)
    }

    /// Bytes from elsewhere, kept as they are once their framing checks out.
    public mutating func append(encoded bytes: some Collection<UInt8>) throws(BSONDecodingError) {
        append(try EncodedDocument(bytes: bytes))
    }

    /// The total size of the documents.
    public var byteCount: Int { bytes.count }

    public var startIndex: Int { ranges.startIndex }
    public var endIndex: Int { ranges.endIndex }

    public subscript(position: Int) -> EncodedDocument {
        EncodedDocument(framed: bytes[ranges[position]])
    }
}

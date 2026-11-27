/// A document read for display (`BSONDocument.readingForDisplay`), which shows what it can
/// instead of failing: text that isn't valid UTF-8 with U+FFFD, and values nested past
/// the reader's limit as empty documents. Neither may ever be written back from its text.
public struct BSONDisplayRead: Hashable, Sendable {
    public var document: BSONDocument
    /// Key paths of the strings and field names shown with U+FFFD, as
    /// `BSONDocument.readingInvalidUTF8` reports them. None inside a truncated value.
    public var replacedPaths: [[String]]
    /// Key paths of the values nested past the limit, each now an empty document at its place.
    public var truncatedPaths: [[String]]

    public init(document: BSONDocument, replacedPaths: [[String]], truncatedPaths: [[String]]) {
        self.document = document
        self.replacedPaths = replacedPaths
        self.truncatedPaths = truncatedPaths
    }

    /// `paths` from a cursor reply (`cursor.firstBatch.<i>…` or `cursor.nextBatch.<i>…`), by
    /// batch index, each made relative to its document. Other paths are left out.
    public static func pathsByBatchDocument(_ paths: [[String]]) -> [Int: [[String]]] {
        var byDocument: [Int: [[String]]] = [:]
        for path in paths where path.count >= 3 && path[0] == "cursor" && (path[1] == "firstBatch" || path[1] == "nextBatch") {
            guard let index = Int(path[2]), index >= 0 else { continue }
            byDocument[index, default: []].append(Array(path.dropFirst(3)))
        }
        return byDocument
    }
}

extension BSONDocument {
    /// Reads a server reply for display: as strict as `readingInvalidUTF8` about everything but
    /// two things. Text that isn't valid UTF-8 shows with U+FFFD, and a document, array or
    /// code-with-scope that would open past `maxLevels` becomes an empty document, with its key
    /// path in `truncatedPaths`, so a page never fails on a document nested too deeply.
    /// Bytes inside a truncated value are still checked, with the same errors and offsets.
    ///
    /// - Parameter maxLevels: the deepest level kept, counting the reply as 1. The default,
    ///   `BSONNesting.maxReplyLevels` (103), keeps a cursor reply's documents to MongoDB's 100
    ///   levels, since they sit three levels down.
    public static func readingForDisplay(
        bsonBytes: some Collection<UInt8>,
        maxLevels: Int = BSONNesting.maxReplyLevels
    ) throws(BSONDecodingError) -> BSONDisplayRead {
        var reader = BSONBytesReader(bytes: Array(bsonBytes), maxLevels: maxLevels, replacingInvalidUTF8: true, truncatingPastMaxLevels: true)
        let document = try reader.readDocument()
        guard reader.isAtEnd else { throw BSONDecodingError("extra bytes after the document", offset: reader.offset) }
        return BSONDisplayRead(document: document, replacedPaths: reader.replacedPaths, truncatedPaths: reader.truncatedPaths)
    }
}

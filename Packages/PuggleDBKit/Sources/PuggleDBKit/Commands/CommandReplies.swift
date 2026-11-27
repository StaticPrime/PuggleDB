/// Reads the parts of successful replies the app uses, as pure functions. A reply missing
/// a field it must have is an `InvalidReplyError`, never a crash or a silent empty result.
public enum CommandReplies {
    /// A batch of a cursor: `cursor.firstBatch` or `cursor.nextBatch`, and the cursor ID
    /// (0 once the server has closed it).
    public struct CursorBatch: Hashable, Sendable {
        public var documents: [BSONDocument]
        public var cursorID: Int64
        /// Indexes into `documents` of those shown with U+FFFD for text that wasn't UTF-8.
        public var documentsWithReplacedText: Set<Int> = []
        /// Key paths, by index into `documents`, of values nested past 100 levels and shown as
        /// empty documents.
        public var truncatedNesting: [Int: [[String]]] = [:]

        public var isExhausted: Bool { cursorID == 0 }
    }

    /// - Parameters:
    ///   - replacedPaths: from a display read of the reply (`BSONDocument.readingForDisplay`), so
    ///     documents with replaced text can be marked.
    ///   - truncatedPaths: from the same read, so documents nested too deeply can be marked.
    public static func cursorBatch(
        _ reply: BSONDocument,
        replacedPaths: [[String]] = [],
        truncatedPaths: [[String]] = []
    ) throws(InvalidReplyError) -> CursorBatch {
        guard let cursor = reply["cursor"]?.documentValue else { throw InvalidReplyError(field: "cursor") }
        guard let batch = (cursor["firstBatch"] ?? cursor["nextBatch"])?.arrayValue else { throw InvalidReplyError(field: "cursor.firstBatch") }
        let cursorID: Int64
        switch cursor["id"] {
        case .int64(let id)?: cursorID = id
        case .int32(let id)?: cursorID = Int64(id)
        default: throw InvalidReplyError(field: "cursor.id")
        }
        var documents: [BSONDocument] = []
        documents.reserveCapacity(batch.count)
        for element in batch {
            guard let document = element.documentValue else { throw InvalidReplyError(field: "cursor.firstBatch") }
            documents.append(document)
        }
        var marked: Set<Int> = []
        for path in replacedPaths where path.count >= 3 && path[0] == "cursor" && (path[1] == "firstBatch" || path[1] == "nextBatch") {
            if let index = Int(path[2]), documents.indices.contains(index) { marked.insert(index) }
        }
        let truncated = BSONDisplayRead.pathsByBatchDocument(truncatedPaths).filter { documents.indices.contains($0.key) }
        return CursorBatch(documents: documents, cursorID: cursorID, documentsWithReplacedText: marked, truncatedNesting: truncated)
    }

    /// `count`'s `n`.
    public static func count(_ reply: BSONDocument) throws(InvalidReplyError) -> Int {
        guard let count = reply["n"]?.exactInteger, count >= 0 else { throw InvalidReplyError(field: "n") }
        return count
    }

    /// `listDatabases`'s names, in the server's order.
    public static func databases(_ reply: BSONDocument) throws(InvalidReplyError) -> [DatabaseSummary] {
        guard let entries = reply["databases"]?.arrayValue else { throw InvalidReplyError(field: "databases") }
        return try entries.map { entry throws(InvalidReplyError) in
            guard let name = entry.documentValue?["name"]?.stringValue else { throw InvalidReplyError(field: "databases.name") }
            return DatabaseSummary(name: name)
        }
    }

    /// Collections and views from `listCollections` batches, without `system.*`.
    public static func collections(_ documents: [BSONDocument]) throws(InvalidReplyError) -> [CollectionSummary] {
        var collections: [CollectionSummary] = []
        for document in documents {
            guard let name = document["name"]?.stringValue else { throw InvalidReplyError(field: "name") }
            let summary = CollectionSummary(name: name, kind: .init(serverType: document["type"]?.stringValue))
            if !summary.isSystem { collections.append(summary) }
        }
        return collections
    }

    /// `buildInfo`'s version, such as "8.2.2".
    public static func serverVersion(_ reply: BSONDocument) throws(InvalidReplyError) -> String {
        guard let version = reply["version"]?.stringValue else { throw InvalidReplyError(field: "version") }
        return version
    }
}

/// A successful reply without a field the app needs.
public struct InvalidReplyError: Error, Hashable, Sendable, CustomStringConvertible {
    public var field: String

    public init(field: String) {
        self.field = field
    }

    public var description: String {
        "The server’s reply is missing “\(field)”."
    }
}

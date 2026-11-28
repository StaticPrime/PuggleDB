import Foundation

/// A file in a GridFS bucket, from its `<bucket>.files` document. Read leniently, so a document that isn't quite
/// GridFS still lists with what it has: a missing name is "", a missing length or chunk size 0.
public struct GridFSFile: Hashable, Sendable, Identifiable {
    public var id: BSONValue
    public var filename: String
    /// Bytes.
    public var length: Int64
    public var chunkSize: Int
    public var uploadDate: Date?
    public var metadata: BSONDocument?
    /// `metadata.contentType`, else the older top-level `contentType`.
    public var contentType: String?
    /// The older `md5`, when the file has one.
    public var md5: String?
    public var aliases: [String]
    /// The whole `.files` document.
    public var document: BSONDocument

    /// Nil only for a document without an `_id`.
    public init?(document: BSONDocument) {
        guard let id = document["_id"] else { return nil }
        self.id = id
        filename = document["filename"]?.stringValue ?? ""
        length = StatusReading.int64(document["length"]) ?? 0
        chunkSize = StatusReading.int(document["chunkSize"]) ?? 0
        uploadDate = StatusReading.date(document["uploadDate"])
        metadata = document["metadata"]?.documentValue
        contentType = metadata?["contentType"]?.stringValue ?? document["contentType"]?.stringValue
        md5 = document["md5"]?.stringValue
        aliases = document["aliases"]?.arrayValue?.compactMap(\.stringValue) ?? []
        self.document = document
    }
}

/// A search of a bucket's files, as the GridFS view's search field makes it.
public struct GridFSSearch: Hashable, Sendable {
    public enum Field: String, Hashable, Sendable, CaseIterable {
        /// Names containing the text, ignoring case.
        case filename
        /// The file's `_id`: an ObjectId's hex, or any value in shell syntax.
        case id
        /// Types containing the text, ignoring case, in `metadata.contentType` or the older `contentType`.
        case contentType
        /// A date ("2024-03-01", or with a time). Without a zone, it's the Mac's local time.
        case uploadedBefore
        case uploadedAfter
        /// A size in bytes, or with a unit ("200 KB", "1.5 MB"): KB, MB and GB are powers of 1,000, KiB, MiB and GiB
        /// of 1,024.
        case smallerThan
        case largerThan
        case md5

        /// "File Name", "ID", "Type", "Uploaded Before"…
        public var displayName: String {
            switch self {
            case .filename: "File Name"
            case .id: "ID"
            case .contentType: "Type"
            case .uploadedBefore: "Uploaded Before"
            case .uploadedAfter: "Uploaded After"
            case .smallerThan: "Smaller Than"
            case .largerThan: "Larger Than"
            case .md5: "MD5"
            }
        }
    }

    public var field: Field
    public var text: String

    public init(field: Field = .filename, text: String = "") {
        self.field = field
        self.text = text
    }

    /// The `.files` filter: empty for empty text. Throws a readable message (`GridFSError.invalidSearch`) when the text
    /// doesn't read for the field (a date or size that isn't one).
    public func filter() throws -> BSONDocument {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [:] }
        switch field {
        case .filename:
            return ["filename": Self.containing(text)]
        case .id:
            return ["_id": Self.identifier(text)]
        case .contentType:
            return ["$or": .array([.document(["metadata.contentType": Self.containing(text)]), .document(["contentType": Self.containing(text)])])]
        case .uploadedBefore:
            return ["uploadDate": .document(["$lt": .date(BSONDate(try Self.date(text)))])]
        case .uploadedAfter:
            return ["uploadDate": .document(["$gt": .date(BSONDate(try Self.date(text)))])]
        case .smallerThan:
            return ["length": .document(["$lt": try Self.size(text)])]
        case .largerThan:
            return ["length": .document(["$gt": try Self.size(text)])]
        case .md5:
            // MD5s are written in lowercase hex.
            let isHex = text.count == 32 && text.allSatisfy(\.isHexDigit)
            return ["md5": .string(isHex ? text.lowercased() : text)]
        }
    }
}

/// A GridFS bucket: files stored as a `<name>.files` document each, and their bytes in `<name>.chunks` documents.
/// Everything follows MongoDB's GridFS specification, so files written here read anywhere, and the other way around.
public struct GridFSBucket: Sendable {
    /// 255 KiB, the specification's default.
    public static let defaultChunkSize = 255 * 1024

    public let session: any MongoSession
    public let database: String
    /// "fs" for the default bucket.
    public let name: String

    public init(session: any MongoSession, database: String, name: String = "fs") {
        self.session = session
        self.database = database
        self.name = name
    }

    public var filesCollection: CollectionNamespace { CollectionNamespace(database: database, collection: name + ".files") }
    public var chunksCollection: CollectionNamespace { CollectionNamespace(database: database, collection: name + ".chunks") }

    /// A page of the bucket's files. `_id` breaks ties in the sort (and is the sort when there's none), so pages never
    /// share or skip a file.
    public func files(matching filter: BSONDocument = [:], sort: BSONDocument? = nil, window: PageWindow) async throws -> [GridFSFile] {
        var order = sort ?? [:]
        if order["_id"] == nil { order.append("_id", .int32(1)) }
        let page = try await session.page(of: filesCollection, spec: QuerySpec(filter: filter, sort: order), window: window)
        return page.documents.compactMap(GridFSFile.init(document:))
    }

    public func count(matching filter: BSONDocument = [:]) async throws -> Int {
        try await session.count(of: filesCollection, spec: QuerySpec(filter: filter))
    }

    /// Stores a file's contents, a chunk batch at a time, then its `.files` document (so a file appears only once
    /// it's whole). Stopping or failing deletes the chunks already written; a stop throws `GridFSError.stopped`.
    /// Progress counts bytes and chunks. A content type goes in `metadata` as `contentType`.
    public func upload(contentsOf url: URL, filename: String, metadata: BSONDocument? = nil, chunkSize: Int = defaultChunkSize,
                       stop: TransferStopSignal = TransferStopSignal(), progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> GridFSFile {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // A file that can't seek (a pipe) is read to its end without a size to expect.
        let size = try? handle.seekToEnd()
        if size != nil { try handle.seek(toOffset: 0) }
        return try await store(
            from: { count in try Self.read(count, from: handle) },
            expectedBytes: size.flatMap { Int64(exactly: $0) },
            filename: filename,
            metadata: metadata,
            chunkSize: chunkSize,
            stop: stop,
            progress: progress
        )
    }

    public func upload(_ data: Data, filename: String, metadata: BSONDocument? = nil, chunkSize: Int = defaultChunkSize) async throws -> GridFSFile {
        var start = data.startIndex
        return try await store(
            from: { count in
                let end = data.index(start, offsetBy: count, limitedBy: data.endIndex) ?? data.endIndex
                defer { start = end }
                return data[start..<end]
            },
            expectedBytes: Int64(data.count),
            filename: filename,
            metadata: metadata,
            chunkSize: chunkSize,
            stop: TransferStopSignal(),
            progress: { _ in }
        )
    }

    /// Writes a file's contents to `url` (replacing a file there), checking each chunk's number and size. A stopped
    /// or failed download leaves no file: it's written elsewhere on the same volume first, then moved into place.
    /// A stop throws `GridFSError.stopped`. Progress counts bytes and chunks.
    public func download(_ file: GridFSFile, to url: URL, stop: TransferStopSignal = TransferStopSignal(),
                         progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws {
        // A folder is never replaced by a file.
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path, NSURLErrorKey: url])
        }
        let (temporary, folder) = Self.temporaryLocation(for: url)
        defer {
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }
        do {
            // An empty file to write into, or the system's reason there can't be one there.
            try Data().write(to: temporary)
            let handle = try FileHandle(forWritingTo: temporary)
            do {
                try await readChunks(of: file, byteLimit: nil, stop: stop, progress: progress) { data in
                    try handle.write(contentsOf: data)
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            try Self.moveIntoPlace(temporary, at: url)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// A file's contents (its first `limit` bytes, when given), for a preview. Only the chunks those bytes are in are
    /// read.
    public func data(of file: GridFSFile, limit: Int64? = nil) async throws -> Data {
        var data = Data()
        try await readChunks(of: file, byteLimit: limit, stop: nil, progress: nil) { data.append($0) }
        return data
    }

    /// Deletes a file: its `.files` document, then its chunks. A file that isn't there throws
    /// `GridFSError.fileNotFound`, after deleting any chunks left without it.
    public func delete(_ id: BSONValue) async throws {
        let file = try await session.delete([DeleteStatement(filter: Self.fileFilter(id), limit: .one)], in: filesCollection, options: WriteOptions())
        try Self.check(file)
        try Self.check(try await session.delete([DeleteStatement(filter: Self.chunksFilter(id), limit: .all)], in: chunksCollection, options: WriteOptions()))
        if file.deleted == 0 { throw GridFSError.fileNotFound(id) }
    }

    /// A file that isn't there throws `GridFSError.fileNotFound`.
    public func rename(_ id: BSONValue, to filename: String) async throws {
        try await updateFile(id, ["$set": .document(["filename": .string(filename)])])
    }

    /// Replaces a file's `metadata` (nil removes it). A file that isn't there throws `GridFSError.fileNotFound`.
    public func setMetadata(_ metadata: BSONDocument?, of id: BSONValue) async throws {
        if let metadata {
            try await updateFile(id, ["$set": .document(["metadata": .document(metadata)])])
        } else {
            try await updateFile(id, ["$unset": .document(["metadata": .string("")])])
        }
    }

    private func updateFile(_ id: BSONValue, _ operators: BSONDocument) async throws {
        let statement = UpdateStatement(filter: Self.fileFilter(id), update: .operators(operators))
        let result = try await session.update([statement], in: filesCollection, options: WriteOptions())
        try Self.check(result)
        if result.matched == 0 { throw GridFSError.fileNotFound(id) }
    }

    /// Makes the specification's indexes, if they aren't there: `{ filename: 1, uploadDate: 1 }` on the files and a
    /// unique `{ files_id: 1, n: 1 }` on the chunks. As the specification has it, only while the files collection is
    /// empty (checked on the primary), so a bucket in use is never touched, and a user who may only read isn't refused.
    /// Indexes with the same keys count, whatever their names. Uploads call it first.
    public func ensureIndexes() async throws {
        guard try await filesCollectionIsEmpty() else { return }
        try await createMissingIndexes()
    }

    /// Makes a bucket: its two collections (either may exist already), with their indexes.
    public static func create(named name: String, in database: String, session: any MongoSession) async throws -> GridFSBucket {
        let bucket = GridFSBucket(session: session, database: database, name: name)
        for namespace in [bucket.filesCollection, bucket.chunksCollection] {
            do {
                try await session.createCollection(namespace, options: [:])
            } catch let error as DatabaseError where error.serverCode == 48 {
                // NamespaceExists: it's there already.
            }
        }
        try await bucket.createMissingIndexes()
        return bucket
    }

    /// Drops the bucket's two collections, the files first (as the specification has it), and so every file in it.
    public func drop() async throws {
        try await session.dropCollection(filesCollection)
        try await session.dropCollection(chunksCollection)
    }
}

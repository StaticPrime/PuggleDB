import Foundation

/// The parts of a bucket that move bytes, as MongoDB's GridFS specification has them: an upload stores its chunks,
/// then its `.files` document; a read takes the chunks in order of `n`, checking each one's number and size against
/// the file's length and chunk size.
extension GridFSBucket {
    /// The most bytes a chunk may hold: its document, with its other fields, must stay under MongoDB's 16 MiB limit.
    static let maxChunkSize = 16 * 1024 * 1024 - 1024
    /// An upload sends its chunks in inserts of at most this many bytes, and at most `chunksPerInsert` chunks.
    static let bytesPerInsert = 16 * 1024 * 1024
    static let chunksPerInsert = 64
    /// The most chunks a read asks for in one batch; the server stops a batch at 16 MiB anyway.
    static let chunksPerBatch = 1_000
    /// How long a failed or stopped upload waits for what it wrote to be deleted, before it reports. A server that
    /// can't be reached would otherwise hold up the error for its whole selection timeout.
    static let cleanupLimit = Duration.seconds(10)

    /// The specification's indexes: `{ filename: 1, uploadDate: 1 }` on the files, a unique `{ files_id: 1, n: 1 }` on
    /// the chunks, with the names drivers give them.
    static let filesIndex: BSONDocument = [
        "key": .document(["filename": .int32(1), "uploadDate": .int32(1)]), "name": .string("filename_1_uploadDate_1"),
    ]
    static let chunksIndex: BSONDocument = [
        "key": .document(["files_id": .int32(1), "n": .int32(1)]), "name": .string("files_id_1_n_1"), "unique": .bool(true),
    ]

    /// `{ _id: { $eq: id } }`. The specification matches a file's ID with `$eq`, since a document or regular
    /// expression as the ID would otherwise read as a query.
    static func fileFilter(_ id: BSONValue) -> BSONDocument {
        ["_id": .document(["$eq": id])]
    }

    /// `{ files_id: { $eq: id } }`: a file's chunks.
    static func chunksFilter(_ id: BSONValue) -> BSONDocument {
        ["files_id": .document(["$eq": id])]
    }

    /// How many chunks hold `length` bytes.
    static func chunkCount(length: Int64, chunkSize: Int64) -> Int64 {
        length / chunkSize + (length % chunkSize == 0 ? 0 : 1)
    }

    // MARK: Uploading

    /// Stores a file: its chunks, a batch at a time, from `source` (which gives the next bytes asked for, fewer only at
    /// the end, none after it), then its `.files` document. The indexes are checked first, as the specification asks
    /// before a bucket's first write. Stopping, failing or being cancelled deletes what was written, then throws:
    /// `GridFSError.stopped` for a stop.
    func store(
        from source: (_ count: Int) throws -> Data,
        expectedBytes: Int64?,
        filename: String,
        metadata: BSONDocument?,
        chunkSize: Int,
        stop: TransferStopSignal,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> GridFSFile {
        guard (1...Self.maxChunkSize).contains(chunkSize) else {
            throw DatabaseError.invalidWrite(message: "The chunk size must be at least 1 byte and less than 16 MiB.")
        }
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
        try Self.checkGoing(stop)
        try await ensureIndexes()
        let id = BSONValue.objectId(ObjectIdGenerator.next())
        let batchBytes = chunkSize * max(1, min(Self.chunksPerInsert, Self.bytesPerInsert / chunkSize))
        let expectedChunks = expectedBytes.map { Int(Self.chunkCount(length: $0, chunkSize: Int64(chunkSize))) }
        var reporter = ProgressThrottle(progress)
        var chunks = 0
        var length: Int64 = 0
        var wroteChunks = false
        var wroteFile = false
        do {
            while true {
                try Self.checkGoing(stop)
                let bytes = try source(batchBytes)
                guard !bytes.isEmpty else { break }
                var batch = RawDocumentBatch()
                var start = bytes.startIndex
                while start < bytes.endIndex {
                    guard chunks < Int(Int32.max) else {
                        throw DatabaseError.invalidWrite(message: "The file needs more chunks than GridFS can number. Choose a larger chunk size.")
                    }
                    let end = bytes.index(start, offsetBy: chunkSize, limitedBy: bytes.endIndex) ?? bytes.endIndex
                    try batch.append(Self.chunkDocument(file: id, n: chunks, data: Data(bytes[start..<end])))
                    chunks += 1
                    start = end
                }
                // Part of an insert may reach the server even when it fails.
                wroteChunks = true
                try Self.check(try await session.insert(batch, into: chunksCollection, options: WriteOptions()))
                length += Int64(bytes.count)
                reporter.report(TransferProgress(documents: chunks, expectedDocuments: expectedChunks, bytes: length, expectedBytes: expectedBytes))
                if bytes.count < batchBytes { break }
            }
            try Self.checkGoing(stop)
            let document = Self.filesDocument(id: id, length: length, chunkSize: chunkSize, filename: filename, metadata: metadata)
            wroteFile = true
            let result = try await session.insert(try RawDocumentBatch([document]), into: filesCollection, options: WriteOptions())
            // A refused document isn't there to delete; whatever has its `_id` isn't this upload's.
            if !result.writeErrors.isEmpty { wroteFile = false }
            try Self.check(result)
            reporter.finish()
            guard let file = GridFSFile(document: document) else { throw GridFSError.invalidFile("its document has no _id") }
            return file
        } catch {
            if wroteChunks || wroteFile { await removeUpload(id, includingFile: wroteFile) }
            throw error
        }
    }

    /// A chunk: `{ _id, files_id, n, data }`, its bytes as binary subtype 0.
    static func chunkDocument(file id: BSONValue, n: Int, data: Data) -> BSONDocument {
        [
            "_id": .objectId(ObjectIdGenerator.next()),
            "files_id": id,
            "n": .int32(Int32(truncatingIfNeeded: n)),
            "data": .binary(BSONBinary(subtype: 0, data: data)),
        ]
    }

    /// A file's `.files` document: `{ _id, length, chunkSize, uploadDate, filename, metadata }`, with the length an
    /// Int64, the chunk size an Int32 and the date when the upload finished. The deprecated `md5`, `contentType` and
    /// `aliases` are never written; a content type goes in `metadata.contentType`.
    static func filesDocument(id: BSONValue, length: Int64, chunkSize: Int, filename: String, metadata: BSONDocument?) -> BSONDocument {
        var document: BSONDocument = [
            "_id": id,
            "length": .int64(length),
            "chunkSize": .int32(Int32(truncatingIfNeeded: chunkSize)),
            "uploadDate": .date(BSONDate(Date())),
            "filename": .string(filename),
        ]
        if let metadata { document.append("metadata", .document(metadata)) }
        return document
    }

    /// The next `count` bytes of a file, fewer only at its end.
    static func read(_ count: Int, from handle: FileHandle) throws -> Data {
        guard var data = try handle.read(upToCount: count) else { return Data() }
        while !data.isEmpty, data.count < count, let more = try handle.read(upToCount: count - data.count), !more.isEmpty {
            data.append(more)
        }
        return data
    }

    /// Deletes what a failed or stopped upload wrote: its `.files` document when it may have been written, then its
    /// chunks. Best effort: cancelling the upload's task doesn't stop it, failures are ignored, and the upload waits
    /// for it at most `cleanupLimit`.
    func removeUpload(_ id: BSONValue, includingFile: Bool) async {
        let session = session
        let files = filesCollection
        let chunks = chunksCollection
        // A task of its own, which the upload's cancellation doesn't reach.
        let deletion = Task {
            if includingFile {
                _ = try? await session.delete([DeleteStatement(filter: Self.fileFilter(id), limit: .one)], in: files, options: WriteOptions())
            }
            _ = try? await session.delete([DeleteStatement(filter: Self.chunksFilter(id), limit: .all)], in: chunks, options: WriteOptions())
        }
        await Self.wait(for: deletion, atMost: Self.cleanupLimit)
    }

    /// Waits until `task` finishes or `limit` passes, whichever is first, even when the waiting task is cancelled.
    /// The task carries on either way.
    static func wait(for task: Task<Void, Never>, atMost limit: Duration) async {
        let resumed = LockedValue(false)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeOnce: @Sendable () -> Void = {
                let isFirst = resumed.withLock { resumed in
                    defer { resumed = true }
                    return !resumed
                }
                if isFirst { continuation.resume() }
            }
            let timer = Task {
                try? await Task.sleep(for: limit)
                resumeOnce()
            }
            Task {
                await task.value
                timer.cancel()
                resumeOnce()
            }
        }
    }

    // MARK: Reading

    /// Reads a file's chunks in order of `n`, a batch at a time, and hands each one's bytes to `write`: every chunk,
    /// or with `byteLimit`, only those the first `byteLimit` bytes are in (the last of them cut short). Each chunk
    /// must be the next number, and hold `chunkSize` bytes, except the last, which holds the rest; reading every
    /// chunk, one past the end is caught too. An empty file asks the server nothing.
    func readChunks(
        of file: GridFSFile,
        byteLimit: Int64?,
        stop: TransferStopSignal?,
        progress: (@Sendable (TransferProgress) -> Void)?,
        write: (Data) throws -> Void
    ) async throws {
        let length = file.length
        guard length >= 0 else { throw GridFSError.invalidFile("its length is negative") }
        let wanted = min(max(byteLimit ?? length, 0), length)
        guard wanted > 0 else { return }
        guard file.chunkSize > 0 else { throw GridFSError.invalidFile("its document has no chunk size") }
        let chunkSize = Int64(file.chunkSize)
        let chunkCount = Self.chunkCount(length: length, chunkSize: chunkSize)
        let neededCount = Self.chunkCount(length: wanted, chunkSize: chunkSize)
        let readsEveryChunk = byteLimit == nil
        var filter = Self.chunksFilter(file.id)
        if !readsEveryChunk { filter.append("n", .document(["$lt": .int64(neededCount)])) }
        let batchSize = max(1, min(Self.chunksPerBatch, Self.bytesPerInsert / file.chunkSize))
        // No maxTimeMS: on a cursor it bounds the time of every batch together, which a large file could pass.
        let find: BSONDocument = [
            "find": .string(chunksCollection.collection),
            "filter": .document(filter),
            "sort": .document(["n": .int32(1)]),
            "batchSize": .integer(batchSize),
            "comment": .string(CommandBuilder.defaultComment),
        ]
        var reporter = progress.map { ProgressThrottle($0) }
        var next: Int64 = 0
        var done: Int64 = 0
        let cursor = try await session.openCursor(find, on: database)
        do {
            var batch = cursor.firstBatch
            while true {
                for chunk in batch {
                    guard let number = chunk["n"]?.exactInteger else { throw GridFSError.invalidFile("a chunk has no number") }
                    let n = Int64(number)
                    // A number before the next is one that came twice; a later one leaves a gap, unless the file
                    // has ended and it's one too many.
                    if n < next { throw GridFSError.extraChunk(number) }
                    if n > next { throw next < chunkCount ? GridFSError.missingChunk(Int(next)) : GridFSError.extraChunk(number) }
                    if n >= chunkCount { throw GridFSError.extraChunk(number) }
                    guard case .binary(let binary) = chunk["data"] else { throw GridFSError.invalidFile("its chunk \(n) holds no binary data") }
                    let expected = n == chunkCount - 1 ? length - n * chunkSize : chunkSize
                    guard Int64(binary.data.count) == expected else {
                        throw GridFSError.wrongChunkSize(n: number, expected: Int(expected), actual: binary.data.count)
                    }
                    if n < neededCount {
                        let take = min(expected, wanted - done)
                        try write(take == expected ? binary.data : binary.data.prefix(Int(take)))
                        done += take
                    }
                    next += 1
                }
                reporter?.report(TransferProgress(documents: Int(next), expectedDocuments: Int(neededCount), bytes: done, expectedBytes: wanted))
                if cursor.isExhausted { break }
                if let stop { try Self.checkGoing(stop) }
                batch = try await cursor.nextBatch(size: batchSize)
            }
        } catch {
            await cursor.close()
            throw error
        }
        if next < neededCount {
            if next == 0, try await count(matching: Self.fileFilter(file.id)) == 0 { throw GridFSError.fileNotFound(file.id) }
            throw GridFSError.missingChunk(Int(next))
        }
        reporter?.finish()
    }

    /// Where a download writes before its file is complete: the system's folder for replacing items on the
    /// destination's volume, which a sandboxed app may write to and from which the move into place is a rename; else
    /// the destination's own folder. The folder is returned too when it's one of the system's, to remove after.
    static func temporaryLocation(for destination: URL) -> (file: URL, folder: URL?) {
        let name = ".\(destination.lastPathComponent).\(UUID().uuidString).download"
        if let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true) {
            return (folder.appendingPathComponent(name), folder)
        }
        return (destination.deletingLastPathComponent().appendingPathComponent(name), nil)
    }

    /// Moves a finished download into place, replacing a file already there.
    static func moveIntoPlace(_ temporary: URL, at destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    // MARK: Indexes

    /// Whether the files collection has no documents, as the specification checks it: one `_id` on the primary.
    func filesCollectionIsEmpty() async throws -> Bool {
        let find: BSONDocument = [
            "find": .string(filesCollection.collection),
            "filter": .document([:]),
            "projection": .document(["_id": .int32(1)]),
            "limit": .int32(1),
            "singleBatch": .bool(true),
            "maxTimeMS": .integer(CommandBuilder.metadataMaxTimeMS),
            "comment": .string(CommandBuilder.defaultComment),
        ]
        let reply = try await session.runCommand(find, on: database)
        do {
            return try CommandReplies.cursorBatch(reply).documents.isEmpty
        } catch {
            throw DatabaseError.invalidReply(error)
        }
    }

    /// Creates the specification's indexes that aren't there. An index with the same keys counts, whatever its name,
    /// and keys compare by value (`1`, `1.0` and `NumberLong(1)` are the same).
    func createMissingIndexes() async throws {
        for (namespace, index) in [(filesCollection, Self.filesIndex), (chunksCollection, Self.chunksIndex)] {
            let keys = index["key"]?.documentValue ?? [:]
            let existing = try await session.indexes(of: namespace)
            guard !existing.contains(where: { Self.sameKeys($0.keys, keys) }) else { continue }
            try await session.createIndexes([index], on: namespace)
        }
    }

    static func sameKeys(_ lhs: BSONDocument, _ rhs: BSONDocument) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { left, right in
            guard left.key == right.key else { return false }
            if left.value.isNumber, right.value.isNumber { return left.value.isEquivalent(to: right.value) }
            return left.value == right.value
        }
    }

    // MARK: Helpers

    /// Throws for a stop (`GridFSError.stopped`) or a cancel, between batches.
    static func checkGoing(_ stop: TransferStopSignal) throws {
        if stop.isStopped { throw GridFSError.stopped }
        try Task.checkCancellation()
    }

    /// A write's failures, which come inside a successful reply, thrown as the session throws its own.
    static func check(_ result: WriteResult) throws {
        if let failure = result.writeErrors.first { throw DatabaseError.server(failure.error) }
        if let concern = result.writeConcernError {
            throw DatabaseError.server(ServerError(
                code: concern.code,
                codeName: concern.codeName,
                message: "The change was made, but the server couldn’t confirm it as the write concern asks: \(concern.message)",
                errorLabels: concern.errorLabels
            ))
        }
    }
}

extension GridFSBucket {
    /// Hands a job's progress to its callback after a batch, at most five times a second: the first report always goes,
    /// and `finish()` sends the last one if it was held back.
    struct ProgressThrottle {
        static let interval = Duration.milliseconds(200)

        private let callback: @Sendable (TransferProgress) -> Void
        private let clock = ContinuousClock()
        private var lastSent: ContinuousClock.Instant?
        private var held: TransferProgress?

        init(_ callback: @escaping @Sendable (TransferProgress) -> Void) {
            self.callback = callback
        }

        mutating func report(_ progress: TransferProgress) {
            let now = clock.now
            if let lastSent, lastSent.duration(to: now) < Self.interval {
                held = progress
                return
            }
            lastSent = now
            held = nil
            callback(progress)
        }

        mutating func finish() {
            guard let held else { return }
            self.held = nil
            lastSent = clock.now
            callback(held)
        }
    }
}

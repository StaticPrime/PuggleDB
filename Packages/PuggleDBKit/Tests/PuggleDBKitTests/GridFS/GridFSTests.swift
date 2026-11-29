import Foundation
import Testing
@testable import PuggleDBKit

/// GridFS buckets on the sample server, through the whole client: storing and reading files as the specification has
/// them, stopping, damaged files, managing files, listing them, and the bucket's indexes and collections.
@Suite("GridFS")
struct GridFSTests {
    /// A session on an empty sample server, with its bucket `files.fs`.
    private struct Fixture {
        let server: InMemoryMongoServer
        let tap: CommandTap
        let session: any MongoSession
        let bucket: GridFSBucket

        init(readOnly: Bool = false) async throws {
            server = InMemoryMongoServer(configuration: SampleTest.configuration())
            tap = CommandTap(inner: server)
            session = try await MonitoringTest.session(tap, readOnly: readOnly)
            bucket = GridFSBucket(session: session, database: "files")
        }

        func documents(_ collection: String, filter: BSONDocument = [:]) async throws -> [BSONDocument] {
            let namespace = CollectionNamespace(database: "files", collection: collection)
            let spec = QuerySpec(filter: filter, sort: ["_id": .int32(1)])
            return try await session.page(of: namespace, spec: spec, window: PageWindow(skip: 0, limit: 100_000)).documents
        }

        func chunks(of file: GridFSFile) async throws -> [BSONDocument] {
            try await documents("fs.chunks", filter: ["files_id": file.id]).sorted { ($0["n"]?.exactInteger ?? 0) < ($1["n"]?.exactInteger ?? 0) }
        }

        /// Runs a command on the server directly, as damage done elsewhere would.
        func run(_ command: BSONDocument) async {
            let reply = await SampleTest.run(server, command, on: "files")
            #expect(SampleTest.isOK(reply), "\(reply)")
        }

        func indexNames(_ collection: String) async throws -> [String] {
            try await session.indexes(of: CollectionNamespace(database: "files", collection: collection)).map(\.name)
        }
    }

    /// Bytes that differ from position to position, so a chunk out of place shows.
    private static func bytes(_ count: Int, seed: Int = 7) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed &+ $0 / 251) })
    }

    private static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func binary(_ data: Data) -> BSONValue {
        .binary(BSONBinary(subtype: 0, data: data))
    }

    // MARK: Round trips

    @Test("Files of every awkward length come back byte for byte: empty, 1 byte, one chunk, a chunk and a byte, many chunks")
    func roundTrips() async throws {
        let fixture = try await Fixture()
        let chunkSize = 1_024
        for length in [0, 1, chunkSize, chunkSize + 1, 10 * chunkSize + 7] {
            let data = Self.bytes(length)
            let file = try await fixture.bucket.upload(data, filename: "file-\(length).bin", chunkSize: chunkSize)
            #expect(file.length == Int64(length))
            #expect(file.chunkSize == chunkSize)
            #expect(try await fixture.bucket.data(of: file) == data, "\(length)")
            let chunks = try await fixture.chunks(of: file)
            #expect(chunks.count == (length + chunkSize - 1) / chunkSize, "\(length)")
            // Every chunk is full but the last, which holds the rest.
            let sizes = chunks.compactMap { chunk -> Int? in if case .binary(let binary)? = chunk["data"] { binary.data.count } else { nil } }
            #expect(sizes.dropLast().allSatisfy { $0 == chunkSize }, "\(length)")
            if let last = sizes.last { #expect(last == length - (sizes.count - 1) * chunkSize, "\(length)") }
        }
    }

    @Test("The documents are the specification's: Int64 length, Int32 chunk size and n, binary subtype 0, no md5: catches files other tools can't read")
    func documentShapes() async throws {
        let fixture = try await Fixture()
        let file = try await fixture.bucket.upload(Self.bytes(2_500), filename: "report.pdf", metadata: ["contentType": .string("application/pdf")], chunkSize: 1_000)
        let stored = try #require(try await fixture.documents("fs.files").first)
        #expect(stored.keys == ["_id", "length", "chunkSize", "uploadDate", "filename", "metadata"])
        #expect(stored["length"] == .int64(2_500))
        #expect(stored["chunkSize"] == .int32(1_000))
        #expect(stored["filename"] == .string("report.pdf"))
        #expect(stored["metadata"] == .document(["contentType": .string("application/pdf")]))
        guard case .objectId? = stored["_id"], case .date? = stored["uploadDate"] else {
            Issue.record("The _id isn't an ObjectId, or the upload date isn't a date: \(stored)")
            return
        }
        #expect(file.document == stored)
        #expect(file.contentType == "application/pdf")
        let chunks = try await fixture.chunks(of: file)
        #expect(chunks.map(\.keys) == Array(repeating: ["_id", "files_id", "n", "data"], count: 3))
        #expect(chunks.map { $0["n"] } == [.int32(0), .int32(1), .int32(2)])
        #expect(chunks.allSatisfy { $0["files_id"] == file.id })
        #expect(chunks.allSatisfy { if case .binary(let binary)? = $0["data"] { binary.subtype == 0 } else { false } })
        // An empty file has its document and no chunks, and reading it asks for none.
        let empty = try await fixture.bucket.upload(Data(), filename: "empty.txt")
        #expect(try await fixture.chunks(of: empty).isEmpty)
        #expect(empty.chunkSize == GridFSBucket.defaultChunkSize)
        fixture.tap.reset()
        #expect(try await fixture.bucket.data(of: empty).isEmpty)
        #expect(fixture.tap.received("find").isEmpty)
    }

    @Test("A file on disk uploads a batch at a time with progress in bytes, and downloads to a file, replacing one there")
    func filesOnDisk() async throws {
        let fixture = try await Fixture()
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("photo.raw")
        let data = Self.bytes(600_000)
        try data.write(to: source)
        let reports = LockedValue<[TransferProgress]>([])
        let file = try await fixture.bucket.upload(contentsOf: source, filename: "photo.raw") { progress in reports.withLock { $0.append(progress) } }
        #expect(file.length == 600_000)
        #expect(file.chunkSize == 255 * 1_024)
        let last = try #require(reports.value.last)
        #expect(last.bytes == 600_000 && last.expectedBytes == 600_000)
        #expect(last.documents == 3 && last.expectedDocuments == 3)
        #expect(last.fraction == 1)

        let destination = folder.appendingPathComponent("copy.raw")
        try Data("old contents".utf8).write(to: destination)
        let downloads = LockedValue<[TransferProgress]>([])
        try await fixture.bucket.download(file, to: destination) { progress in downloads.withLock { $0.append(progress) } }
        #expect(try Data(contentsOf: destination) == data)
        #expect(downloads.value.last?.bytes == 600_000)
        #expect(downloads.value.last?.documents == 3)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["copy.raw", "photo.raw"])
        // An empty file downloads as an empty file.
        let empty = try await fixture.bucket.upload(Data(), filename: "empty")
        let emptyCopy = folder.appendingPathComponent("empty")
        try await fixture.bucket.download(empty, to: emptyCopy)
        #expect(try Data(contentsOf: emptyCopy).isEmpty)
    }

    @Test("Inserts carry at most 64 chunks or 16 MiB, so a big chunk size sends fewer chunks at a time")
    func batching() async throws {
        let fixture = try await Fixture()
        _ = try await fixture.bucket.upload(Self.bytes(130 * 100), filename: "small-chunks", chunkSize: 100)
        let small = fixture.tap.received("insert").filter { $0["insert"] == .string("fs.chunks") }.map { $0["documents"]?.arrayValue?.count ?? 0 }
        #expect(small == [64, 64, 2])
        fixture.tap.reset()
        var big = Data(repeating: 0xAB, count: 2 * 8_388_608 + 1)
        big[big.count - 1] = 0xCD
        let file = try await fixture.bucket.upload(big, filename: "big-chunks", chunkSize: 8_388_608)
        let counts = fixture.tap.received("insert").filter { $0["insert"] == .string("fs.chunks") }.map { $0["documents"]?.arrayValue?.count ?? 0 }
        #expect(counts == [2, 1])
        #expect(try await fixture.bucket.data(of: file) == big)
    }

    @Test("A chunk size of 0, or of 16 MiB or more, is refused before anything is sent")
    func chunkSizes() async throws {
        let fixture = try await Fixture()
        for size in [0, -5, 16 * 1_024 * 1_024] {
            let error = await #expect(throws: DatabaseError.self) { _ = try await fixture.bucket.upload(Data([1]), filename: "x", chunkSize: size) }
            #expect(error?.errorDescription == "The chunk size must be at least 1 byte and less than 16 MiB.")
        }
        #expect(fixture.tap.received("insert").isEmpty)
    }

    // MARK: Stopping

    @Test("Stopping mid-upload deletes the chunks written and stores no file: catches orphaned chunks after Stop")
    func stopMidUpload() async throws {
        let fixture = try await Fixture()
        let stop = TransferStopSignal()
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("big.bin")
        try Self.bytes(100 * 64 * 3).write(to: source)
        await #expect(throws: GridFSError.stopped) {
            _ = try await fixture.bucket.upload(contentsOf: source, filename: "big.bin", chunkSize: 100, stop: stop) { _ in stop.stop() }
        }
        #expect(fixture.tap.received("insert").count == 1)
        #expect(try await fixture.documents("fs.chunks").isEmpty)
        #expect(try await fixture.documents("fs.files").isEmpty)
        // Stopped before it starts, it sends nothing at all.
        fixture.tap.reset()
        await #expect(throws: GridFSError.stopped) { _ = try await fixture.bucket.upload(contentsOf: source, filename: "big.bin", stop: stop) }
        #expect(fixture.tap.log.value.isEmpty)
    }

    @Test("Cancelling an upload's task deletes what it wrote too: catches chunks left when a window closes mid-upload")
    func cancelMidUpload() async throws {
        let fixture = try await Fixture()
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("big.bin")
        try Self.bytes(100 * 64 * 3).write(to: source)
        let bucket = fixture.bucket
        let upload = Task {
            // Progress is reported on the upload's own task, which cancels itself after its first batch.
            try await bucket.upload(contentsOf: source, filename: "cancelled.bin", chunkSize: 100) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        await #expect(throws: CancellationError.self) { _ = try await upload.value }
        #expect(fixture.tap.received("insert").count == 1)
        #expect(try await fixture.documents("fs.chunks").isEmpty)
        #expect(try await fixture.documents("fs.files").isEmpty)
    }

    @Test("Stopping mid-download leaves no file and no temporary file: catches half a file left in the destination")
    func stopMidDownload() async throws {
        let fixture = try await Fixture()
        // 2,500 one-byte chunks come in three batches, so there's a batch to stop before.
        let file = try await fixture.bucket.upload(Self.bytes(2_500), filename: "doc.bin", chunkSize: 1)
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("doc.bin")
        let stop = TransferStopSignal()
        await #expect(throws: GridFSError.stopped) {
            try await fixture.bucket.download(file, to: destination, stop: stop) { _ in stop.stop() }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        // Not stopped, the same file downloads whole.
        try await fixture.bucket.download(file, to: destination)
        #expect(try Data(contentsOf: destination) == Self.bytes(2_500))
    }

    @Test("Cancelling a download's task leaves no file either")
    func cancelMidDownload() async throws {
        let fixture = try await Fixture()
        let file = try await fixture.bucket.upload(Self.bytes(2_500), filename: "doc.bin", chunkSize: 1)
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let bucket = fixture.bucket
        let destination = folder.appendingPathComponent("doc.bin")
        let download = Task {
            try await bucket.download(file, to: destination) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        await #expect(throws: CancellationError.self) { try await download.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test("A failed upload waits for its cleanup at most a limit, even when cancelled: catches an error held up by an unreachable server")
    func boundedCleanup() async {
        let clock = ContinuousClock()
        let slow = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(30)) }
        let start = clock.now
        let waiter = Task { await GridFSBucket.wait(for: slow, atMost: .milliseconds(100)) }
        waiter.cancel()
        await waiter.value
        let waited = start.duration(to: clock.now)
        // The bounds only have to tell "stopped at the limit" from "waited out the 30-second task", so they leave room
        // for a Mac busy running every suite at once, which can be slow to wake a sleeping task.
        #expect(waited >= .milliseconds(90))
        #expect(waited < .seconds(25))
        slow.cancel()
        let quick = Task {}
        let quickStart = clock.now
        await GridFSBucket.wait(for: quick, atMost: .seconds(30))
        #expect(quickStart.duration(to: clock.now) < .seconds(25))
    }

    // MARK: Damaged files

    @Test("A missing chunk, an extra chunk, a chunk of the wrong size or without binary data fail with their own errors")
    func damagedFiles() async throws {
        let fixture = try await Fixture()
        func freshFile() async throws -> GridFSFile {
            try await fixture.bucket.upload(Self.bytes(3_500), filename: "damaged.bin", chunkSize: 1_000)
        }
        let missing = try await freshFile()
        await fixture.run(["delete": .string("fs.chunks"), "deletes": .array([.document(["q": .document(["files_id": missing.id, "n": .int32(1)]), "limit": .int32(1)])])])
        await #expect(throws: GridFSError.missingChunk(1)) { _ = try await fixture.bucket.data(of: missing) }

        let lastMissing = try await freshFile()
        await fixture.run(["delete": .string("fs.chunks"), "deletes": .array([.document(["q": .document(["files_id": lastMissing.id, "n": .int32(3)]), "limit": .int32(1)])])])
        await #expect(throws: GridFSError.missingChunk(3)) { _ = try await fixture.bucket.data(of: lastMissing) }

        let extra = try await freshFile()
        await fixture.run(["insert": .string("fs.chunks"), "documents": .array([.document([
            "_id": .objectId(ObjectIdGenerator.next()), "files_id": extra.id, "n": .int32(4), "data": Self.binary(Data([1])),
        ])])])
        await #expect(throws: GridFSError.extraChunk(4)) { _ = try await fixture.bucket.data(of: extra) }
        // Reading only the start doesn't reach the extra chunk.
        #expect(try await fixture.bucket.data(of: extra, limit: 10) == Self.bytes(10))

        let short = try await freshFile()
        await fixture.run(["update": .string("fs.chunks"), "updates": .array([.document([
            "q": .document(["files_id": short.id, "n": .int32(2)]), "u": .document(["$set": .document(["data": Self.binary(Data([1, 2, 3]))])]),
        ])])])
        await #expect(throws: GridFSError.wrongChunkSize(n: 2, expected: 1_000, actual: 3)) { _ = try await fixture.bucket.data(of: short) }

        let longLast = try await freshFile()
        await fixture.run(["update": .string("fs.chunks"), "updates": .array([.document([
            "q": .document(["files_id": longLast.id, "n": .int32(3)]), "u": .document(["$set": .document(["data": Self.binary(Self.bytes(1_000))])]),
        ])])])
        await #expect(throws: GridFSError.wrongChunkSize(n: 3, expected: 500, actual: 1_000)) { _ = try await fixture.bucket.data(of: longLast) }

        let text = try await freshFile()
        await fixture.run(["update": .string("fs.chunks"), "updates": .array([.document([
            "q": .document(["files_id": text.id, "n": .int32(0)]), "u": .document(["$set": .document(["data": .string("not bytes")])]),
        ])])])
        let unreadable = await #expect(throws: GridFSError.self) { _ = try await fixture.bucket.data(of: text) }
        #expect(unreadable?.errorDescription == "The file can’t be read: its chunk 0 holds no binary data.")
    }

    @Test("A chunk number that comes twice is caught where the unique index is missing")
    func repeatedChunk() async throws {
        let fixture = try await Fixture()
        let file = try await fixture.bucket.upload(Self.bytes(2_000), filename: "twice.bin", chunkSize: 1_000)
        await fixture.run(["dropIndexes": .string("fs.chunks"), "index": .string("files_id_1_n_1")])
        await fixture.run(["insert": .string("fs.chunks"), "documents": .array([.document([
            "_id": .objectId(ObjectIdGenerator.next()), "files_id": file.id, "n": .int32(0), "data": Self.binary(Self.bytes(1_000)),
        ])])])
        await #expect(throws: GridFSError.extraChunk(0)) { _ = try await fixture.bucket.data(of: file) }
    }

    @Test("A file whose document is gone reads as not found; one without a chunk size can't be read: catches a crash on division by zero")
    func goneOrInvalid() async throws {
        let fixture = try await Fixture()
        let file = try await fixture.bucket.upload(Self.bytes(10), filename: "gone.bin")
        try await fixture.bucket.delete(file.id)
        await #expect(throws: GridFSError.fileNotFound(file.id)) { _ = try await fixture.bucket.data(of: file) }
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("gone.bin")
        try Data("keep me".utf8).write(to: destination)
        await #expect(throws: GridFSError.fileNotFound(file.id)) { try await fixture.bucket.download(file, to: destination) }
        // A failed download leaves what was there, and nothing else.
        #expect(try Data(contentsOf: destination) == Data("keep me".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["gone.bin"])

        let odd = try #require(GridFSFile(document: ["_id": .int32(1), "length": .int64(5)]))
        await #expect(throws: GridFSError.invalidFile("its document has no chunk size")) { _ = try await fixture.bucket.data(of: odd) }
        let negative = try #require(GridFSFile(document: ["_id": .int32(2), "length": .int64(-5), "chunkSize": .int32(4)]))
        await #expect(throws: GridFSError.invalidFile("its length is negative")) { _ = try await fixture.bucket.data(of: negative) }
    }

    @Test("A download never replaces a folder with a file: catches a folder of the user's deleted")
    func folderDestination() async throws {
        let fixture = try await Fixture()
        let file = try await fixture.bucket.upload(Self.bytes(10), filename: "photos")
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photos = folder.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try Data([1]).write(to: photos.appendingPathComponent("keep.jpg"))
        await #expect(throws: CocoaError.self) { try await fixture.bucket.download(file, to: photos) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: photos.path) == ["keep.jpg"])
    }

    @Test("A preview reads only the chunks its bytes are in: catches a whole video read for a thumbnail")
    func partialReads() async throws {
        let fixture = try await Fixture()
        let data = Self.bytes(10_000)
        let file = try await fixture.bucket.upload(data, filename: "movie.mov", chunkSize: 1_000)
        fixture.tap.reset()
        #expect(try await fixture.bucket.data(of: file, limit: 1_500) == data.prefix(1_500))
        let find = try #require(fixture.tap.received("find").first)
        #expect(find["filter"]?.documentValue?["n"] == .document(["$lt": .int64(2)]))
        #expect(try await fixture.bucket.data(of: file, limit: 1_000) == data.prefix(1_000))
        #expect(try await fixture.bucket.data(of: file, limit: 0).isEmpty)
        #expect(try await fixture.bucket.data(of: file, limit: -3).isEmpty)
        #expect(try await fixture.bucket.data(of: file, limit: 50_000) == data)
        // A damaged chunk past the preview doesn't stop it.
        await fixture.run(["delete": .string("fs.chunks"), "deletes": .array([.document(["q": .document(["files_id": file.id, "n": .int32(7)]), "limit": .int32(1)])])])
        #expect(try await fixture.bucket.data(of: file, limit: 2_000) == data.prefix(2_000))
        await #expect(throws: GridFSError.missingChunk(7)) { _ = try await fixture.bucket.data(of: file) }
    }

    // MARK: Managing files

    @Test("Deleting removes the file's document and chunks; a missing file throws after its orphaned chunks go")
    func deleting() async throws {
        let fixture = try await Fixture()
        let kept = try await fixture.bucket.upload(Self.bytes(3_000), filename: "kept.bin", chunkSize: 1_000)
        let file = try await fixture.bucket.upload(Self.bytes(3_000), filename: "doomed.bin", chunkSize: 1_000)
        try await fixture.bucket.delete(file.id)
        #expect(try await fixture.documents("fs.files").map { $0["_id"] } == [kept.id])
        #expect(try await fixture.chunks(of: file).isEmpty)
        #expect(try await fixture.chunks(of: kept).count == 3)
        // Chunks whose file is gone are deleted too, and the file reported missing.
        let orphan = BSONValue.objectId(ObjectIdGenerator.next())
        await fixture.run(["insert": .string("fs.chunks"), "documents": .array([.document([
            "_id": .objectId(ObjectIdGenerator.next()), "files_id": orphan, "n": .int32(0), "data": Self.binary(Data([9])),
        ])])])
        let error = await #expect(throws: GridFSError.fileNotFound(orphan)) { try await fixture.bucket.delete(orphan) }
        #expect(error?.errorDescription?.hasPrefix("There’s no file with the ID ObjectId(\"") == true)
        #expect(try await fixture.documents("fs.chunks", filter: ["files_id": orphan]).isEmpty)
        // An ID that's a document or a regular expression matches only itself.
        let pattern = BSONValue.regex(BSONRegex(pattern: ".*", options: ""))
        await #expect(throws: GridFSError.fileNotFound(pattern)) { try await fixture.bucket.delete(pattern) }
        #expect(try await fixture.documents("fs.files").count == 1)
    }

    @Test("Renaming and setting metadata change the file's document; a missing file throws")
    func renameAndMetadata() async throws {
        let fixture = try await Fixture()
        let file = try await fixture.bucket.upload(Self.bytes(10), filename: "draft.txt", metadata: ["contentType": .string("text/plain")])
        try await fixture.bucket.rename(file.id, to: "final.txt")
        try await fixture.bucket.setMetadata(["contentType": .string("text/markdown"), "author": .string("ann")], of: file.id)
        var stored = try #require(try await fixture.bucket.files(window: PageWindow(skip: 0, limit: 10)).first)
        #expect(stored.filename == "final.txt")
        #expect(stored.metadata == ["contentType": .string("text/markdown"), "author": .string("ann")])
        #expect(stored.contentType == "text/markdown")
        try await fixture.bucket.setMetadata(nil, of: file.id)
        stored = try #require(try await fixture.bucket.files(window: PageWindow(skip: 0, limit: 10)).first)
        #expect(stored.metadata == nil)
        #expect(stored.document["metadata"] == nil)
        #expect(stored.length == 10)
        let missing = BSONValue.string("nope")
        await #expect(throws: GridFSError.fileNotFound(missing)) { try await fixture.bucket.rename(missing, to: "x") }
        await #expect(throws: GridFSError.fileNotFound(missing)) { try await fixture.bucket.setMetadata(nil, of: missing) }
    }

    @Test("A read-only connection reads files but refuses every change before sending it")
    func readOnly() async throws {
        let writable = try await Fixture()
        let file = try await writable.bucket.upload(Self.bytes(100), filename: "shared.bin")
        let session = try await MonitoringTest.session(writable.server, readOnly: true)
        let bucket = GridFSBucket(session: session, database: "files")
        #expect(try await bucket.data(of: file) == Self.bytes(100))
        await #expect(throws: DatabaseError.readOnly) { _ = try await bucket.upload(Data([1]), filename: "x") }
        await #expect(throws: DatabaseError.readOnly) { try await bucket.delete(file.id) }
        await #expect(throws: DatabaseError.readOnly) { try await bucket.rename(file.id, to: "y") }
        await #expect(throws: DatabaseError.readOnly) { try await bucket.drop() }
        #expect(try await bucket.count() == 1)
        await session.disconnect()
    }

    // MARK: Listing

    @Test("Files list a page at a time in the sort asked for, ties broken by _id, and count what matches: catches a file on two pages")
    func listing() async throws {
        let fixture = try await Fixture()
        for (index, name) in ["b.txt", "a.txt", "c.txt", "a.txt", "d.txt"].enumerated() {
            _ = try await fixture.bucket.upload(Self.bytes(index * 100), filename: name)
        }
        #expect(try await fixture.bucket.count() == 5)
        #expect(try await fixture.bucket.count(matching: ["filename": .string("a.txt")]) == 2)
        let byName: BSONDocument = ["filename": .int32(1)]
        let first = try await fixture.bucket.files(sort: byName, window: PageWindow(skip: 0, limit: 2))
        let second = try await fixture.bucket.files(sort: byName, window: PageWindow(skip: 2, limit: 2))
        let third = try await fixture.bucket.files(sort: byName, window: PageWindow(skip: 4, limit: 2))
        #expect((first + second + third).map(\.filename) == ["a.txt", "a.txt", "b.txt", "c.txt", "d.txt"])
        #expect((first + second + third).map(\.length) == [100, 300, 0, 200, 400])
        let bySize = try await fixture.bucket.files(sort: ["length": .int32(-1)], window: PageWindow(skip: 0, limit: 10))
        #expect(bySize.map(\.length) == [400, 300, 200, 100, 0])
        let unsorted = try await fixture.bucket.files(window: PageWindow(skip: 0, limit: 10))
        #expect(unsorted.map(\.filename) == ["b.txt", "a.txt", "c.txt", "a.txt", "d.txt"])
        let find = try #require(fixture.tap.received("find").last)
        #expect(find["sort"] == .document(["_id": .int32(1)]))
        let matching = try await fixture.bucket.files(matching: try GridFSSearch(field: .largerThan, text: "250").filter(), window: PageWindow(skip: 0, limit: 10))
        #expect(matching.map(\.length) == [300, 400])
    }

    @Test("A document that isn't quite GridFS still lists with what it has; only a missing _id leaves it out")
    func lenientFiles() throws {
        let bare = try #require(GridFSFile(document: ["_id": .string("legacy")]))
        #expect(bare.filename == "")
        #expect(bare.length == 0 && bare.chunkSize == 0)
        #expect(bare.uploadDate == nil && bare.metadata == nil && bare.contentType == nil && bare.md5 == nil)
        #expect(bare.aliases.isEmpty)
        let old = try #require(GridFSFile(document: [
            "_id": .objectId(ObjectId(head: 1, tail: 2)), "length": .double(1_024), "chunkSize": .int64(256), "uploadDate": .date(BSONDate(millisecondsSinceEpoch: 0)),
            "md5": .string("d41d8cd98f00b204e9800998ecf8427e"), "filename": .string("old.gif"), "contentType": .string("image/gif"),
            "aliases": .array([.string("logo"), .int32(3), .string("brand")]),
        ]))
        #expect(old.length == 1_024)
        #expect(old.chunkSize == 256)
        #expect(old.uploadDate == Date(timeIntervalSince1970: 0))
        #expect(old.md5 == "d41d8cd98f00b204e9800998ecf8427e")
        #expect(old.contentType == "image/gif")
        #expect(old.aliases == ["logo", "brand"])
        let both = try #require(GridFSFile(document: ["_id": .int32(1), "contentType": .string("image/gif"), "metadata": .document(["contentType": .string("image/png")])]))
        #expect(both.contentType == "image/png")
        #expect(GridFSFile(document: ["filename": .string("no id")]) == nil)
    }

    // MARK: Indexes and collections

    @Test("The first upload makes the specification's indexes; later uploads and calls don't ask again: catches createIndexes on every upload")
    func indexes() async throws {
        let fixture = try await Fixture()
        try await fixture.bucket.ensureIndexes()
        #expect(try await fixture.indexNames("fs.files") == ["_id_", "filename_1_uploadDate_1"])
        #expect(try await fixture.indexNames("fs.chunks") == ["_id_", "files_id_1_n_1"])
        let chunkIndex = try #require(try await fixture.session.indexes(of: fixture.bucket.chunksCollection).last)
        #expect(chunkIndex.document["unique"] == .bool(true))
        #expect(chunkIndex.keys == ["files_id": .int32(1), "n": .int32(1)])
        #expect(fixture.tap.received("createIndexes").count == 2)
        // The indexes are there, so the next check makes none.
        try await fixture.bucket.ensureIndexes()
        #expect(fixture.tap.received("createIndexes").count == 2)
        _ = try await fixture.bucket.upload(Data([1, 2, 3]), filename: "one")
        _ = try await fixture.bucket.upload(Data([4]), filename: "two")
        #expect(fixture.tap.received("createIndexes").count == 2)
        // Once the bucket has files, it isn't checked at all, as the specification has it.
        fixture.tap.reset()
        try await fixture.bucket.ensureIndexes()
        #expect(fixture.tap.received("listIndexes").isEmpty)
    }

    @Test("Indexes with the same keys in other number types or names count: catches a duplicate index refused by the server")
    func equivalentIndexes() async throws {
        let fixture = try await Fixture()
        await fixture.run(["createIndexes": .string("fs.files"), "indexes": .array([.document([
            "key": .document(["filename": .double(1), "uploadDate": .int64(1)]), "name": .string("by_name"),
        ])])])
        await fixture.run(["createIndexes": .string("fs.chunks"), "indexes": .array([.document([
            "key": .document(["files_id": .double(1), "n": .double(1)]), "name": .string("chunk_order"), "unique": .bool(true),
        ])])])
        _ = try await fixture.bucket.upload(Data([1]), filename: "x")
        #expect(fixture.tap.received("createIndexes").isEmpty)
        #expect(try await fixture.indexNames("fs.files") == ["_id_", "by_name"])
    }

    @Test("The sample server keeps chunks' binary data and Int64 lengths, and the unique index refuses a chunk number twice")
    func sampleServerBehaviour() async throws {
        let fixture = try await Fixture()
        let file = try await fixture.bucket.upload(Self.bytes(1_500), filename: "x.bin", chunkSize: 1_000)
        let duplicate = await SampleTest.run(fixture.server, ["insert": .string("fs.chunks"), "documents": .array([.document([
            "_id": .objectId(ObjectIdGenerator.next()), "files_id": file.id, "n": .int32(1), "data": Self.binary(Data([1])),
        ])])], on: "files")
        let writeError = try #require(duplicate["writeErrors"]?.arrayValue?.first?.documentValue)
        #expect(writeError["code"] == .int32(11_000))
        #expect(try await fixture.bucket.count(matching: ["length": .document(["$gt": .int32(1_499)])]) == 1)
        #expect(try await fixture.bucket.count(matching: ["length": .document(["$lt": .double(1_500)])]) == 0)
        #expect(try await fixture.bucket.data(of: file) == Self.bytes(1_500))
    }

    @Test("Creating a bucket makes both collections with their indexes, even when they exist; dropping removes both")
    func createAndDrop() async throws {
        let fixture = try await Fixture()
        let bucket = try await GridFSBucket.create(named: "photos", in: "files", session: fixture.session)
        #expect(bucket.name == "photos")
        #expect(bucket.filesCollection == CollectionNamespace(database: "files", collection: "photos.files"))
        #expect(try await fixture.session.collections(in: "files").map(\.name) == ["photos.chunks", "photos.files"])
        #expect(try await fixture.indexNames("photos.files") == ["_id_", "filename_1_uploadDate_1"])
        #expect(try await fixture.indexNames("photos.chunks") == ["_id_", "files_id_1_n_1"])
        _ = try await bucket.upload(Data([1, 2]), filename: "a.jpg")
        let again = try await GridFSBucket.create(named: "photos", in: "files", session: fixture.session)
        #expect(try await again.count() == 1)
        try await bucket.drop()
        #expect(try await fixture.session.collections(in: "files").isEmpty)
        try await bucket.drop()
        let drops = fixture.tap.received("drop").prefix(2).map { $0["drop"] }
        #expect(drops == [.string("photos.files"), .string("photos.chunks")])
    }
}

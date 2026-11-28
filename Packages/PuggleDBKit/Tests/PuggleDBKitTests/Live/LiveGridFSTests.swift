import Foundation
import Testing
@testable import PuggleDBKit

/// GridFS against a real standalone (`PUGGLEDB_LIVE_URI`): files stored as the specification has them, read back byte
/// for byte, with the server's own indexes and errors.
@Suite("Live: GridFS", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(2)))
struct LiveGridFSTests {
    private var uri: String { Live.plainURI ?? "" }

    private static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    private static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("A 5 MB file round-trips with the default chunk size and a custom one, in the specification's documents")
    func roundTrip() async throws {
        let session = try await Live.connect(uri)
        let database = Live.uniqueDatabase()
        let bucket = GridFSBucket(session: session, database: database)
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = Self.randomBytes(5_000_000)
        let source = folder.appendingPathComponent("five.bin")
        try data.write(to: source)

        let reports = LockedValue<[TransferProgress]>([])
        let file = try await bucket.upload(contentsOf: source, filename: "five.bin", metadata: ["contentType": .string("application/octet-stream")]) { progress in
            reports.withLock { $0.append(progress) }
        }
        #expect(file.length == 5_000_000)
        #expect(reports.value.last?.bytes == 5_000_000)
        #expect(reports.value.last?.documents == 20)
        let stored = try #require(try await bucket.files(window: PageWindow(skip: 0, limit: 10)).first)
        #expect(stored.document.keys == ["_id", "length", "chunkSize", "uploadDate", "filename", "metadata"])
        #expect(stored.document["length"] == .int64(5_000_000))
        #expect(stored.document["chunkSize"] == .int32(261_120))
        #expect(stored.contentType == "application/octet-stream")
        #expect(try await session.count(of: bucket.chunksCollection, spec: QuerySpec()) == 20)

        let destination = folder.appendingPathComponent("copy.bin")
        try await bucket.download(stored, to: destination)
        #expect(try Data(contentsOf: destination) == data)
        #expect(try await bucket.data(of: stored, limit: 300_000) == data.prefix(300_000))

        let custom = try await bucket.upload(data, filename: "five-custom.bin", chunkSize: 1_048_576)
        #expect(try await session.count(of: bucket.chunksCollection, spec: QuerySpec(filter: ["files_id": custom.id])) == 5)
        #expect(try await bucket.data(of: custom) == data)
        try await session.dropDatabase(database)
        await session.disconnect()
    }

    @Test("The specification's indexes are made on a real server, the chunks' unique")
    func indexes() async throws {
        let session = try await Live.connect(uri)
        let database = Live.uniqueDatabase()
        let bucket = try await GridFSBucket.create(named: "media", in: database, session: session)
        let files = try await session.indexes(of: bucket.filesCollection)
        #expect(files.map(\.name) == ["_id_", "filename_1_uploadDate_1"])
        let chunks = try await session.indexes(of: bucket.chunksCollection)
        #expect(chunks.map(\.name) == ["_id_", "files_id_1_n_1"])
        #expect(chunks.last?.document["unique"] == .bool(true))
        try await bucket.ensureIndexes()
        _ = try await bucket.upload(Data("hello".utf8), filename: "hello.txt")
        #expect(try await session.indexes(of: bucket.filesCollection).count == 2)
        try await bucket.drop()
        #expect(try await session.collections(in: database).isEmpty)
        try await session.dropDatabase(database)
        await session.disconnect()
    }

    @Test("Stopping an upload leaves no chunks on a real server, and damage is caught when a file is read")
    func stopAndDamage() async throws {
        let session = try await Live.connect(uri)
        let database = Live.uniqueDatabase()
        let bucket = GridFSBucket(session: session, database: database)
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("stopped.bin")
        try Self.randomBytes(3_000_000).write(to: source)
        let stop = TransferStopSignal()
        await #expect(throws: GridFSError.stopped) {
            _ = try await bucket.upload(contentsOf: source, filename: "stopped.bin", chunkSize: 16_384, stop: stop) { _ in stop.stop() }
        }
        #expect(try await session.count(of: bucket.chunksCollection, spec: QuerySpec()) == 0)
        #expect(try await bucket.count() == 0)

        let file = try await bucket.upload(Self.randomBytes(100_000), filename: "damaged.bin", chunkSize: 10_000)
        _ = try await session.delete([DeleteStatement(filter: ["files_id": file.id, "n": .int32(4)], limit: .one)], in: bucket.chunksCollection, options: WriteOptions())
        await #expect(throws: GridFSError.missingChunk(4)) { _ = try await bucket.data(of: file) }
        try await bucket.delete(file.id)
        await #expect(throws: GridFSError.fileNotFound(file.id)) { try await bucket.delete(file.id) }
        try await session.dropDatabase(database)
        await session.disconnect()
    }
}

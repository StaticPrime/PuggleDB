import Foundation
import Testing
@testable import PuggleDBKit

/// The GridFS view's search field: the filter each field makes of the text, and readable errors for text that doesn't
/// read.
@Suite("GridFS search")
struct GridFSSearchTests {
    private static func filter(_ field: GridFSSearch.Field, _ text: String) throws -> BSONDocument {
        try GridFSSearch(field: field, text: text).filter()
    }

    private static func message(_ field: GridFSSearch.Field, _ text: String) -> String? {
        do {
            _ = try filter(field, text)
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription
        }
    }

    private static func localDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> BSONValue {
        let components = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: .current, year: year, month: month, day: day,
                                         hour: hour, minute: minute, second: second)
        return .date(BSONDate(components.date ?? .distantPast))
    }

    @Test("Empty text searches nothing, whatever the field")
    func emptyText() throws {
        for field in GridFSSearch.Field.allCases {
            #expect(try Self.filter(field, "") == [:])
            #expect(try Self.filter(field, "  \n") == [:])
        }
    }

    @Test("A name matches anywhere, ignoring case, with special characters as written: catches “a.b (1)” read as a pattern")
    func filename() throws {
        #expect(try Self.filter(.filename, "report") == ["filename": .document(["$regex": .string("report"), "$options": .string("i")])])
        #expect(try Self.filter(.filename, " a.b (1)* ") == ["filename": .document(["$regex": .string("a\\.b \\(1\\)\\*"), "$options": .string("i")])])
    }

    @Test("An ID is an ObjectId from its hex, else a value in shell syntax, else the text: catches a number ID searched as text")
    func identifiers() throws {
        let hex = "65f1a2b3c4d5e6f708192a3b"
        #expect(try Self.filter(.id, hex) == ["_id": .objectId(try #require(ObjectId(hex: hex)))])
        #expect(try Self.filter(.id, hex.uppercased()) == ["_id": .objectId(try #require(ObjectId(hex: hex)))])
        #expect(try Self.filter(.id, "42") == ["_id": .int32(42)])
        #expect(try Self.filter(.id, "NumberLong(7)") == ["_id": .int64(7)])
        #expect(try Self.filter(.id, "\"quoted\"") == ["_id": .string("quoted")])
        #expect(try Self.filter(.id, "logo.png") == ["_id": .string("logo.png")])
        #expect(try Self.filter(.id, "UUID(\"5ae26b54-ceef-41da-9ce8-31874e4d1065\")")["_id"]?.type == .binary)
    }

    @Test("A type matches metadata.contentType or the older contentType, ignoring case")
    func contentType() throws {
        let pattern: BSONValue = .document(["$regex": .string("image\\/"), "$options": .string("i")])
        #expect(try Self.filter(.contentType, "image/") == ["$or": .array([.document(["metadata.contentType": pattern]), .document(["contentType": pattern])])])
    }

    @Test("A date alone is local midnight; with a time, that local time; with a zone, that moment: catches dates a few hours off")
    func dates() throws {
        #expect(try Self.filter(.uploadedBefore, "2024-03-01") == ["uploadDate": .document(["$lt": Self.localDate(2024, 3, 1)])])
        #expect(try Self.filter(.uploadedAfter, "2024-03-01T14:30") == ["uploadDate": .document(["$gt": Self.localDate(2024, 3, 1, 14, 30)])])
        #expect(try Self.filter(.uploadedAfter, "2024-03-01 14:30:15") == ["uploadDate": .document(["$gt": Self.localDate(2024, 3, 1, 14, 30, 15)])])
        #expect(try Self.filter(.uploadedBefore, "2024-03-01T14:30:00Z") == ["uploadDate": .document(["$lt": .date(BSONDate(millisecondsSinceEpoch: 1_709_303_400_000))])])
        #expect(try Self.filter(.uploadedBefore, "2024-03-01T14:30:00+02:00") == ["uploadDate": .document(["$lt": .date(BSONDate(millisecondsSinceEpoch: 1_709_296_200_000))])])
    }

    @Test("A size is bytes, or KB, MB, GB in thousands and KiB, MiB, GiB in 1,024s: catches 1 MB searched as 1,048,576 bytes")
    func sizes() throws {
        let cases: [(String, BSONValue)] = [
            ("200", .int64(200)), ("200 B", .int64(200)), ("200 bytes", .int64(200)), ("200 KB", .int64(200_000)), ("200kb", .int64(200_000)),
            ("1.5 MB", .int64(1_500_000)), ("2 GB", .int64(2_000_000_000)), ("1 TB", .int64(1_000_000_000_000)), ("1 KiB", .int64(1_024)),
            ("1.5 MiB", .int64(1_572_864)), ("2 GiB", .int64(2_147_483_648)), ("0.1 KB", .int64(100)), ("1,500", .int64(1_500)),
            ("1,500,000 B", .int64(1_500_000)), ("0.5", .double(0.5)), (".5 KB", .int64(500)), ("3 k", .int64(3_000)),
        ]
        for (text, bytes) in cases {
            #expect(try Self.filter(.smallerThan, text) == ["length": .document(["$lt": bytes])], "\(text)")
        }
        #expect(try Self.filter(.largerThan, "1 MB") == ["length": .document(["$gt": .int64(1_000_000)])])
    }

    @Test("A hex MD5 matches in lowercase, as GridFS writes it; anything else as typed")
    func md5() throws {
        #expect(try Self.filter(.md5, "D41D8CD98F00B204E9800998ECF8427E") == ["md5": .string("d41d8cd98f00b204e9800998ecf8427e")])
        #expect(try Self.filter(.md5, "abc") == ["md5": .string("abc")])
    }

    @Test("Text that isn't a date or a size says how to write one")
    func unreadable() {
        #expect(Self.message(.uploadedBefore, "next week") == "“next week” isn’t a date. Write it as 2024-03-01.")
        #expect(Self.message(.uploadedAfter, "2024-3-1") == "“2024-3-1” isn’t a date. Write it as 2024-03-01.")
        #expect(Self.message(.uploadedAfter, "2024-02-30") == "“2024-02-30” isn’t a date. Write it as 2024-03-01.")
        #expect(Self.message(.smallerThan, "lots") == "“lots” isn’t a size. Write it as 200 KB or 1.5 MB.")
        for text in ["-5", "1,5 MB", "1.2.3", "5 parsecs", "MB", "1,50"] {
            #expect(Self.message(.largerThan, text) == "“\(text)” isn’t a size. Write it as 200 KB or 1.5 MB.", "\(text)")
        }
        #expect(Self.message(.filename, "[") == nil)
    }

    @Test("Each field's filter finds the files it should in a bucket")
    func searching() async throws {
        let server = InMemoryMongoServer(configuration: SampleTest.configuration())
        let session = try await MonitoringTest.session(server)
        let bucket = GridFSBucket(session: session, database: "files")
        let logo = try await bucket.upload(Data(count: 2_000), filename: "Logo.PNG", metadata: ["contentType": .string("image/png")])
        _ = try await bucket.upload(Data(count: 50), filename: "notes.txt", metadata: ["contentType": .string("text/plain")])
        await #expect(SampleTest.isOK(SampleTest.run(server, [
            "insert": .string("fs.files"), "documents": .array([.document([
                "_id": .string("legacy"), "length": .int64(10), "chunkSize": .int32(255 * 1_024), "uploadDate": .date(BSONDate(millisecondsSinceEpoch: 0)),
                "filename": .string("old.gif"), "contentType": .string("IMAGE/GIF"), "md5": .string("d41d8cd98f00b204e9800998ecf8427e"),
            ])]),
        ], on: "files")))
        func names(_ field: GridFSSearch.Field, _ text: String) async throws -> [String] {
            try await bucket.files(matching: try GridFSSearch(field: field, text: text).filter(), sort: ["filename": .int32(1)], window: PageWindow(skip: 0, limit: 10)).map(\.filename)
        }
        #expect(try await names(.filename, "logo") == ["Logo.PNG"])
        #expect(try await names(.filename, ".") == ["Logo.PNG", "notes.txt", "old.gif"])
        #expect(try await names(.id, "legacy") == ["old.gif"])
        guard case .objectId(let logoID) = logo.id else {
            Issue.record("An upload's _id isn't an ObjectId: \(logo.id)")
            return
        }
        #expect(try await names(.id, logoID.hex) == ["Logo.PNG"])
        #expect(try await names(.contentType, "image") == ["Logo.PNG", "old.gif"])
        #expect(try await names(.uploadedBefore, "2000-01-01") == ["old.gif"])
        #expect(try await names(.uploadedAfter, "2000-01-01") == ["Logo.PNG", "notes.txt"])
        #expect(try await names(.smallerThan, "1 KB") == ["notes.txt", "old.gif"])
        #expect(try await names(.largerThan, "1 KiB") == ["Logo.PNG"])
        #expect(try await names(.md5, "D41D8CD98F00B204E9800998ECF8427E") == ["old.gif"])
        await session.disconnect()
    }
}

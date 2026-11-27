import Testing
@testable import PuggleDBKit

/// Documents travel to the write port as their encoded bytes, so nothing between the caller and
/// the server can change a type. A batch keeps every document's bytes exactly as given.
@Suite("Raw document batches")
struct RawDocumentBatchTests {
    private static let documents: [BSONDocument] = [
        ["_id": .int32(1), "n": .int64(42)],
        ["_id": .objectId(ObjectId(head: 1, tail: 2)), "price": .decimal128(Decimal128(high: 0x3040_0000_0000_0000, low: 125))],
        [:],
    ]

    @Test("Documents come back in order with exactly their encoded bytes: catches a batch that re-encodes or reorders")
    func keepsBytesInOrder() throws {
        let batch = try RawDocumentBatch(Self.documents)
        #expect(batch.count == 3)
        for (index, document) in Self.documents.enumerated() {
            #expect(Array(batch[index].bytes) == (try document.bsonBytes(maxLevels: BSONNesting.maxLevels)))
            #expect(try batch[index].decoded() == document)
        }
        #expect(batch.byteCount == batch.map(\.count).reduce(0, +))
    }

    @Test("Bytes from elsewhere (a file) are kept as they are: catches raw passthrough turning into a decode and re-encode")
    func appendsEncodedBytes() throws {
        var batch = RawDocumentBatch()
        let bytes = try Self.documents[1].bsonBytes()
        try batch.append(encoded: bytes)
        try batch.append(Self.documents[0])
        #expect(Array(batch[0].bytes) == bytes)
        #expect(try batch[1].decoded() == Self.documents[0])
    }

    struct BadFraming: Sendable, CustomTestStringConvertible {
        var name: String
        var bytes: [UInt8]
        var testDescription: String { name }
    }

    @Test("Bytes that aren't one framed document are refused before they can reach a server: catches a torn file sent as a document",
          arguments: [
              BadFraming(name: "shorter than a document", bytes: [5, 0, 0]),
              BadFraming(name: "length prefix says more", bytes: [9, 0, 0, 0, 0]),
              BadFraming(name: "length prefix says less", bytes: [5, 0, 0, 0, 0, 0]),
              BadFraming(name: "no trailing NUL", bytes: [5, 0, 0, 0, 1]),
          ])
    func refusesBadFraming(_ bad: BadFraming) {
        var batch = RawDocumentBatch()
        #expect(throws: BSONDecodingError.self) { try batch.append(encoded: bad.bytes) }
        #expect(batch.isEmpty)
    }

    @Test("A document nested past MongoDB's 100 levels can't be encoded into a batch, and one at exactly 100 can: catches a limit off by one")
    func nestingLimit() throws {
        var value = BSONValue.int32(1)
        for _ in 0..<99 { value = .document(["n": value]) }
        // The outer document is level 1, so 99 wrappers make 100 levels.
        #expect(try RawDocumentBatch([["deep": value]]).count == 1)
        value = .document(["n": value])
        #expect(throws: BSONEncodingError.nestedTooDeeply) { try RawDocumentBatch([["deep": value]]) }
    }

    @Test("Bytes Core couldn't read are still passed through exactly, never decoded: catches a write path that re-encodes")
    func passesThroughUnreadableBytes() throws {
        // { s: "\u{FF}" }: a string that isn't UTF-8, which a strict read refuses.
        let bytes: [UInt8] = [14, 0, 0, 0, 0x02, 0x73, 0, 2, 0, 0, 0, 0xFF, 0, 0]
        var batch = RawDocumentBatch()
        try batch.append(encoded: bytes)
        #expect(Array(batch[0].bytes) == bytes)
        #expect(throws: BSONDecodingError.self) { try batch[0].decoded() }
    }
}

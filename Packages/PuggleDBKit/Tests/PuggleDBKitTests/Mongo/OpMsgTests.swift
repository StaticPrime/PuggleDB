import Foundation
import Testing
@testable import PuggleDBKit

/// OP_MSG framing: what goes on the wire must match the spec byte for byte, and anything that
/// breaks it on the way in must be refused rather than misread.
@Suite("OP_MSG")
struct OpMsgTests {
    private static func bytes(_ document: BSONDocument) throws -> [UInt8] {
        try document.bsonBytes()
    }

    private static func int32(_ value: Int32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    @Test("A body-only message is header, flags, kind 0 and the document, with the length counting everything: catches a short message")
    func bodyOnlyLayout() throws {
        let body = try Self.bytes(["ping": .int32(1), "$db": .string("admin")])
        let message = OpMsg(requestID: 7, body: body).encoded()
        let expected = Self.int32(Int32(16 + 4 + 1 + body.count)) + Self.int32(7) + Self.int32(0) + Self.int32(2013) + Self.int32(0) + [0] + body
        #expect(message == expected)
    }

    @Test("A document sequence's size counts itself, its name and documents, not the kind byte; the message length counts the kind byte: catches error 15 Overflow")
    func sequenceLayout() throws {
        let body = try Self.bytes(["insert": .string("c"), "$db": .string("d")])
        let first = try Self.bytes(["_id": .int32(1)])
        let second = try Self.bytes(["_id": .int32(2)])
        let sequence = OpMsg.DocumentSequence(identifier: "documents", documents: [ArraySlice(first), ArraySlice(second)])
        let message = OpMsg(requestID: 1, body: body, sequences: [sequence]).encoded()
        let sectionSize = 4 + "documents".utf8.count + 1 + first.count + second.count
        let expected = Self.int32(Int32(16 + 4 + 1 + body.count + 1 + sectionSize)) + Self.int32(1) + Self.int32(0) + Self.int32(2013) + Self.int32(0)
            + [0] + body + [1] + Self.int32(Int32(sectionSize)) + Array("documents".utf8) + [0] + first + second
        #expect(message == expected)
        #expect(message.count == OpMsg(requestID: 1, body: body, sequences: [sequence]).encodedSize)
    }

    @Test("Messages read back as written, sequences and flags included: catches a field lost on the way in")
    func roundTrip() throws {
        let body = try Self.bytes(["update": .string("c"), "ordered": .bool(true)])
        let statements = try [["q": .document([:]), "u": .document(["$set": .document(["a": .int32(1)])])] as BSONDocument, ["q": .document(["b": .int32(2)])]]
            .map { ArraySlice(try Self.bytes($0)) }
        for flags in [OpMsg.Flags(), [.checksumPresent], [.moreToCome], [.exhaustAllowed], [.checksumPresent, .moreToCome]] {
            let original = OpMsg(requestID: 42, responseTo: 41, flags: flags, body: body, sequences: [
                OpMsg.DocumentSequence(identifier: "updates", documents: statements),
                OpMsg.DocumentSequence(identifier: "empty", documents: []),
            ])
            let decoded = try OpMsg(decoding: original.encoded())
            #expect(decoded.requestID == 42)
            #expect(decoded.responseTo == 41)
            #expect(decoded.flags == flags)
            #expect(Array(decoded.body) == body)
            #expect(decoded.sequences.map(\.identifier) == ["updates", "empty"])
            #expect(decoded.sequences[0].documents.map(Array.init) == statements.map(Array.init))
            #expect(decoded.sequences[1].documents.isEmpty)
        }
    }

    @Test("Document sequences fold into the body as arrays of the same name, as the server reads them: catches inserts arriving empty")
    func folding() throws {
        let body = try Self.bytes(["insert": .string("c"), "$db": .string("d")])
        let documents = try [["n": .int32(1)] as BSONDocument, ["n": .int32(2)]].map { ArraySlice(try Self.bytes($0)) }
        let message = OpMsg(requestID: 1, body: body, sequences: [OpMsg.DocumentSequence(identifier: "documents", documents: documents)])
        let folded = try OpMsg(decoding: message.encoded()).foldedBody()
        #expect(folded == ["insert": .string("c"), "$db": .string("d"), "documents": .array([.document(["n": .int32(1)]), .document(["n": .int32(2)])])])
    }

    @Test("A message with a checksum is checked: one changed byte is refused, and the checksum is CRC-32C of everything before it")
    func checksum() throws {
        let body = try Self.bytes(["ok": .double(1)])
        let message = OpMsg(requestID: 3, flags: [.checksumPresent], body: body).encoded()
        let stored = message.suffix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
        #expect(stored == CRC32C.checksum(message.dropLast(4)))
        var damaged = message
        damaged[25] ^= 0x01
        let error = try #require(throws: WireProtocolError.self) { try OpMsg(decoding: damaged) }
        #expect(error.reason.contains("checksum"))
    }

    struct MalformedCase: Sendable, CustomTestStringConvertible {
        var name: String
        var bytes: [UInt8]
        var reason: String
        var testDescription: String { name }
    }

    static let malformedCases: [MalformedCase] = {
        let okDocument: BSONDocument = ["ok": .double(1)]
        let body = (try? okDocument.bsonBytes()) ?? []
        let good = OpMsg(requestID: 1, responseTo: 0, body: body).encoded()
        func with(_ change: (inout [UInt8]) -> Void) -> [UInt8] {
            var bytes = good
            change(&bytes)
            return bytes
        }
        func header(length: Int, opCode: Int32 = 2013) -> [UInt8] {
            int32(Int32(length)) + int32(1) + int32(0) + int32(opCode)
        }
        let sequenceHeader = header(length: 16 + 4 + 1 + body.count + 1 + 4)
        return [
            MalformedCase(name: "shorter than a header", bytes: Array(good.prefix(10)), reason: "at least 16 bytes"),
            MalformedCase(name: "length doesn't match", bytes: with { $0.append(0) }, reason: "says it's"),
            MalformedCase(name: "legacy OP_REPLY", bytes: header(length: 36, opCode: 1) + [UInt8](repeating: 0, count: 20), reason: "OP_REPLY"),
            MalformedCase(name: "compressed", bytes: header(length: 26, opCode: 2012) + [UInt8](repeating: 0, count: 10), reason: "compressed"),
            MalformedCase(name: "unknown opcode", bytes: header(length: 26, opCode: 99) + [UInt8](repeating: 0, count: 10), reason: "opcode 99"),
            MalformedCase(name: "unknown required flag bit", bytes: with { $0[16] = 0x04 }, reason: "flag bits"),
            MalformedCase(name: "unknown section kind", bytes: with { $0[20] = 2 }, reason: "unknown kind 2"),
            MalformedCase(name: "body length lies", bytes: with { $0[21] = 0x7F }, reason: "doesn't fit"),
            MalformedCase(name: "body without its NUL", bytes: with { $0[$0.count - 1] = 1 }, reason: "NUL"),
            MalformedCase(name: "no body", bytes: header(length: 16 + 4 + 1 + 4 + 2) + int32(0) + [1] + int32(6) + [0x61, 0], reason: "no body"),
            MalformedCase(
                name: "two bodies",
                bytes: header(length: 16 + 4 + 2 * (1 + body.count)) + int32(0) + [0] + body + [0] + body,
                reason: "more than one body"
            ),
            MalformedCase(
                name: "sequence size past the end",
                bytes: sequenceHeader + int32(0) + [0] + body + [1] + int32(400),
                reason: "doesn't fit"
            ),
            MalformedCase(
                name: "sequence with a cut document",
                bytes: header(length: 16 + 4 + 1 + body.count + 1 + 4 + 2 + 5) + int32(0) + [0] + body + [1] + int32(4 + 2 + 5) + [0x64, 0] + int32(9) + [0],
                reason: "doesn't fit"
            ),
        ]
    }()

    @Test("Malformed messages are refused with a reason, never misread or crashed on", arguments: malformedCases)
    func malformed(_ testCase: MalformedCase) {
        #expect {
            try OpMsg(decoding: testCase.bytes)
        } throws: { error in
            guard let error = error as? WireProtocolError else { return false }
            return error.reason.contains(testCase.reason)
        }
    }

    @Test("Optional flag bits the client doesn't know are ignored, as the spec allows: catches refusing a newer server")
    func optionalFlagsIgnored() throws {
        let body = try Self.bytes(["ok": .double(1)])
        var message = OpMsg(requestID: 1, body: body).encoded()
        message[19] = 0x40 // bit 30
        #expect(try OpMsg(decoding: message).body.count == body.count)
    }

    @Test("Request IDs are positive and never repeat: catches a reply matched to the wrong request")
    func requestIDs() {
        let ids = (0..<1_000).map { _ in RequestIDs.next() }
        #expect(Set(ids).count == ids.count)
        #expect(ids.allSatisfy { $0 > 0 })
    }
}

/// CRC-32C, checked against RFC 3720's test vectors (iSCSI uses the same Castagnoli polynomial).
@Suite("CRC-32C")
struct CRC32CTests {
    @Test("Known answers: '123456789', zeros, ones, and ascending and descending bytes")
    func vectors() {
        #expect(CRC32C.checksum(Array("123456789".utf8)) == 0xE306_9283)
        #expect(CRC32C.checksum([UInt8](repeating: 0, count: 32)) == 0x8A91_36AA)
        #expect(CRC32C.checksum([UInt8](repeating: 0xFF, count: 32)) == 0x62A8_AB43)
        #expect(CRC32C.checksum((0..<32).map(UInt8.init)) == 0x46DD_794E)
        #expect(CRC32C.checksum((0..<32).reversed().map(UInt8.init)) == 0x113F_DB5C)
        #expect(CRC32C.checksum([UInt8]()) == 0)
    }
}

import Testing
@testable import PuggleDBKit

/// Update and delete statements as the server receives them: validated locally so an update that
/// would silently replace a whole document never leaves the app, and encoded with the
/// replacement's bytes spliced in untouched.
@Suite("Write statements")
struct WriteStatementTests {
    private static let filter: BSONDocument = ["_id": .int32(7)]

    // MARK: Validation

    struct Refused: Sendable, CustomTestStringConvertible {
        var name: String
        var statement: UpdateStatement
        var testDescription: String { name }
    }

    static let refused: [Refused] = [
        Refused(name: "operators without $", statement: UpdateStatement(filter: filter, update: .operators(["n": .int32(1)]))),
        Refused(
            name: "operators mixed with a plain field",
            statement: UpdateStatement(filter: filter, update: .operators(["$set": .document(["n": .int32(1)]), "n": .int32(2)]))
        ),
        Refused(name: "no operators at all", statement: UpdateStatement(filter: filter, update: .operators([:]))),
        Refused(name: "an empty pipeline", statement: UpdateStatement(filter: filter, update: .pipeline([]))),
    ]

    @Test("An update the server would read as something else is refused before sending: catches a $set typo replacing whole documents",
          arguments: refused)
    func refusesAmbiguousUpdates(_ refused: Refused) {
        #expect(Self.isInvalidWrite { try refused.statement.validate() })
    }

    @Test("A replacement can't be sent for many documents: catches one replacement overwriting every match")
    func refusesManyReplacements() throws {
        let statement = UpdateStatement(filter: [:], update: .replacement(try EncodedDocument(["n": .int32(1)])), multi: true)
        #expect(Self.isInvalidWrite { try statement.validate() })
    }

    private static func isInvalidWrite(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return false
        } catch {
            guard case .invalidWrite(let message)? = error as? DatabaseError else { return false }
            return !message.isEmpty
        }
    }

    @Test("Operator updates, pipelines and single replacements pass validation: catches valid updates refused")
    func acceptsValidUpdates() throws {
        try UpdateStatement(filter: [:], update: .operators(["$set": .document(["n": .int32(1)])]), multi: true).validate()
        try UpdateStatement(filter: [:], update: .pipeline([["$set": .document(["n": .int32(1)])]])).validate()
        try UpdateStatement(filter: Self.filter, update: .replacement(try EncodedDocument(["n": .int32(1)])), upsert: true).validate()
    }

    // MARK: Encoding

    @Test("A replacement statement holds q, u (its bytes exactly), multi and upsert: catches a replacement re-encoded on the way out")
    func replacementStatement() throws {
        let document: BSONDocument = ["_id": .int32(7), "big": .int64(1 << 40)]
        let replacement = try EncodedDocument(bytes: try document.bsonBytes())
        let statement = try CommandBuilder.updateStatement(UpdateStatement(filter: Self.filter, update: .replacement(replacement), upsert: true))
        let decoded = try statement.decoded()
        #expect(decoded.keys == ["q", "u", "multi", "upsert"])
        #expect(decoded["q"] == .document(Self.filter))
        #expect(decoded["multi"] == .bool(false))
        #expect(decoded["upsert"] == .bool(true))
        let start = Self.range(of: replacement.bytes, in: statement.bytes)
        #expect((start ?? 0) > 0, "The replacement's bytes weren't spliced in as they were")
    }

    @Test("Operator and pipeline statements carry their update as a document or an array: catches a pipeline sent as a document")
    func operatorAndPipelineStatements() throws {
        let increment = UpdateStatement(filter: [:], update: .operators(["$inc": .document(["n": .int32(1)])]), multi: true)
        let operators = try CommandBuilder.updateStatement(increment).decoded()
        #expect(operators["u"] == .document(["$inc": .document(["n": .int32(1)])]))
        #expect(operators["multi"] == .bool(true))
        let pipeline = try CommandBuilder.updateStatement(UpdateStatement(filter: [:], update: .pipeline([["$unset": .string("n")]]))).decoded()
        #expect(pipeline["u"] == .array([.document(["$unset": .string("n")])]))
    }

    @Test("Encoding validates first, so a refused update never becomes bytes: catches a builder that skips validation")
    func encodingValidates() {
        #expect(throws: DatabaseError.self) {
            try CommandBuilder.updateStatement(UpdateStatement(filter: [:], update: .operators(["n": .int32(1)])))
        }
    }

    @Test("Delete statements hold q and limit 1 for one, 0 for every match: catches Delete Document removing every match")
    func deleteStatements() throws {
        let one = try CommandBuilder.deleteStatement(DeleteStatement(filter: Self.filter, limit: .one)).decoded()
        #expect(one == ["q": .document(Self.filter), "limit": .int32(1)])
        let all = try CommandBuilder.deleteStatement(DeleteStatement(filter: [:], limit: .all)).decoded()
        #expect(all == ["q": .document([:]), "limit": .int32(0)])
    }

    private static func range(of needle: ArraySlice<UInt8>, in haystack: ArraySlice<UInt8>) -> Int? {
        let needle = Array(needle), haystack = Array(haystack)
        guard needle.count <= haystack.count else { return nil }
        return (0...(haystack.count - needle.count)).first { Array(haystack[$0..<($0 + needle.count)]) == needle }
    }
}

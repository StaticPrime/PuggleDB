import Testing
@testable import PuggleDBKit

/// Write replies as pure functions. A write's errors arrive inside an `ok: 1` reply, so
/// they're read here, not by the `ok` check; a reply missing a count is an `InvalidReplyError`.
@Suite("Write replies")
struct WriteRepliesTests {
    @Test("An insert reply gives its count and each write error with index, code, name, message and key pattern: catches errors dropped")
    func insertReply() throws {
        let reply: BSONDocument = [
            "n": .int32(2),
            "writeErrors": .array([
                .document([
                    "index": .int32(1),
                    "code": .int32(11000),
                    "codeName": .string("DuplicateKey"),
                    "errmsg": .string("E11000 duplicate key error collection: shop.orders index: _id_ dup key: { _id: 7 }"),
                    "keyPattern": .document(["_id": .int32(1)]),
                    "keyValue": .document(["_id": .int32(7)]),
                ]),
            ]),
            "ok": .double(1),
        ]
        let result = try CommandReplies.writeResult(reply, kind: .insert)
        #expect(result.inserted == 2)
        let error = try #require(result.writeErrors.first)
        #expect(error.index == 1)
        let message = "E11000 duplicate key error collection: shop.orders index: _id_ dup key: { _id: 7 }"
        #expect(error.error == ServerError(code: 11000, codeName: "DuplicateKey", message: message))
        #expect(error.keyPattern == ["_id": .int32(1)])
        #expect(error.isDuplicateID)
    }

    @Test("An update reply splits n into matched and upserted, with nModified: catches upserts counted as replaced")
    func updateReply() throws {
        let reply: BSONDocument = [
            "n": .int32(3),
            "nModified": .int32(1),
            "upserted": .array([.document(["index": .int32(2), "_id": .objectId(ObjectId(head: 7, tail: 8))])]),
            "ok": .double(1),
        ]
        let result = try CommandReplies.writeResult(reply, kind: .update)
        #expect(result.matched == 2)
        #expect(result.modified == 1)
        #expect(result.upserted == [WriteResult.Upsert(index: 2, id: .objectId(ObjectId(head: 7, tail: 8)))])
    }

    @Test("A delete reply's n is the deleted count: catches a delete reported as nothing deleted")
    func deleteReply() throws {
        #expect(try CommandReplies.writeResult(["n": .int64(40), "ok": .double(1)], kind: .delete).deleted == 40)
    }

    @Test("A write-concern error is kept beside the counts: catches writes reported as durable when they aren't")
    func writeConcernError() throws {
        let reply: BSONDocument = [
            "n": .int32(1),
            "writeConcernError": .document([
                "code": .int32(64), "codeName": .string("WriteConcernFailed"), "errmsg": .string("waiting for replication timed out"),
            ]),
            "ok": .double(1),
        ]
        let result = try CommandReplies.writeResult(reply, kind: .insert)
        #expect(result.writeConcernError == ServerError(code: 64, codeName: "WriteConcernFailed", message: "waiting for replication timed out"))
    }

    struct Invalid: Sendable, CustomTestStringConvertible {
        var name: String
        var reply: BSONDocument
        var kind: CommandReplies.WriteKind
        var field: String
        var testDescription: String { name }
    }

    static let invalid: [Invalid] = [
        Invalid(name: "no n", reply: ["ok": .double(1)], kind: .insert, field: "n"),
        Invalid(name: "negative n", reply: ["n": .int32(-1)], kind: .delete, field: "n"),
        Invalid(name: "update without nModified", reply: ["n": .int32(1)], kind: .update, field: "nModified"),
        Invalid(
            name: "write error without index",
            reply: ["n": .int32(0), "writeErrors": .array([.document(["code": .int32(2)])])],
            kind: .insert,
            field: "writeErrors.index"
        ),
        Invalid(
            name: "upserted without _id",
            reply: ["n": .int32(1), "nModified": .int32(0), "upserted": .array([.document(["index": .int32(0)])])],
            kind: .update,
            field: "upserted._id"
        ),
    ]

    @Test("A write reply missing what the counts need is an invalid reply naming the field: catches a silent zero", arguments: invalid)
    func invalidReplies(_ invalid: Invalid) {
        #expect(throws: InvalidReplyError(field: invalid.field)) { try CommandReplies.writeResult(invalid.reply, kind: invalid.kind) }
    }

    // MARK: Duplicate _id

    struct DuplicateCase: Sendable, CustomTestStringConvertible {
        var name: String
        var error: WriteError
        var isDuplicateID: Bool
        var testDescription: String { name }
    }

    static func error(_ code: Int, _ message: String = "E11000", keyPattern: BSONDocument?) -> WriteError {
        WriteError(index: 0, error: ServerError(code: code, codeName: nil, message: message), keyPattern: keyPattern)
    }

    static let duplicateCases: [DuplicateCase] = [
        DuplicateCase(name: "11000 on _id", error: error(11000, keyPattern: ["_id": .int32(1)]), isDuplicateID: true),
        DuplicateCase(name: "11000 on _id as a double", error: error(11000, keyPattern: ["_id": .double(1)]), isDuplicateID: true),
        DuplicateCase(name: "11000 on another unique index", error: error(11000, keyPattern: ["sku": .int32(1)]), isDuplicateID: false),
        DuplicateCase(
            name: "11000 on a compound index starting with _id",
            error: error(11000, keyPattern: ["_id": .int32(1), "n": .int32(1)]),
            isDuplicateID: false
        ),
        DuplicateCase(
            name: "11000 without a key pattern, naming the _id index",
            error: error(11000, "E11000 duplicate key error collection: a.b index: _id_ dup key: { _id: 1 }", keyPattern: nil),
            isDuplicateID: true
        ),
        DuplicateCase(name: "a validation failure", error: error(121, "failed", keyPattern: nil), isDuplicateID: false),
    ]

    @Test("Only a duplicate key on the _id index counts as a duplicate _id: catches a unique-index failure skipped silently",
          arguments: duplicateCases)
    func duplicateID(_ duplicate: DuplicateCase) {
        #expect(duplicate.error.isDuplicateID == duplicate.isDuplicateID)
    }
}

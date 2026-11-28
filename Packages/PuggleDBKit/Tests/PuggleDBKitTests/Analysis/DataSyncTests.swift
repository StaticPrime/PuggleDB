import Foundation
import Testing
@testable import PuggleDBKit

/// Syncing what a comparison found: copying documents and fields either way, deleting, and the difference as both
/// sides now stand, on two in-memory servers.
@Suite("Data sync")
struct DataSyncTests {
    /// Two sides as `DataCompareTests` has them, compared.
    private struct Fixture {
        let source: any MongoSession
        let target: any MongoSession
        let sourceServer: RecordingHandler
        let targetServer: RecordingHandler
        let result: CompareResult

        init(source: [String] = DataCompareTests.source, target: [String] = DataCompareTests.target, options: CompareOptions = CompareOptions(),
             readOnlyTarget: Bool = false) async throws {
            sourceServer = RecordingHandler(server: AnalysisTest.server(try AnalysisTest.documents(source)))
            targetServer = RecordingHandler(server: AnalysisTest.server(try AnalysisTest.documents(target)))
            self.source = try await TransferTest.session(sourceServer, host: "source.test")
            self.target = try await TransferTest.session(targetServer, host: "target.test", readOnly: readOnlyTarget)
            result = try await DataCompare.run(source: AnalysisTest.namespace, in: self.source, target: AnalysisTest.namespace, in: self.target, options: options)
        }

        func difference(_ id: Int32) throws -> DocumentDifference {
            try #require(result.differences.first { $0.key == ["_id": .int32(id)] })
        }

        func copy(_ difference: DocumentDifference, _ direction: DataCompare.Direction) async throws -> DocumentDifference? {
            try await DataCompare.copyDocument(difference, direction, result: result, sourceSession: source, targetSession: target)
        }

        func copy(_ path: String, of difference: DocumentDifference, _ direction: DataCompare.Direction) async throws -> DocumentDifference? {
            let field = try #require(difference.fields.first { $0.path == path })
            return try await DataCompare.copyField(field, of: difference, direction, result: result, sourceSession: source, targetSession: target)
        }

        func delete(_ difference: DocumentDifference, from side: DataCompare.Direction) async throws -> DocumentDifference? {
            try await DataCompare.deleteDocument(difference, from: side, result: result, sourceSession: source, targetSession: target)
        }

        func stored(_ session: any MongoSession) async throws -> [BSONDocument] {
            try await TransferTest.documents(session, AnalysisTest.namespace)
        }

        func stored(_ id: BSONValue, on session: any MongoSession) async throws -> BSONDocument? {
            try await stored(session).first { $0["_id"] == id }
        }
    }

    @Test("Copying a document matched on _id replaces it exactly, or inserts it when it's missing, either way, and then nothing differs")
    func copyDocuments() async throws {
        let fixture = try await Fixture()
        #expect(try await fixture.copy(try fixture.difference(2), .toTarget) == nil)
        #expect(try await fixture.stored(.int32(2), on: fixture.target) == (try SampleTest.document(DataCompareTests.source[1])))
        #expect(try await fixture.copy(try fixture.difference(3), .toTarget) == nil)
        #expect(try await fixture.stored(.int32(3), on: fixture.target) == (try SampleTest.document(DataCompareTests.source[2])))
        #expect(try await fixture.copy(try fixture.difference(7), .toSource) == nil)
        #expect(try await fixture.stored(.int32(7), on: fixture.source) == (try SampleTest.document(DataCompareTests.target[4])))
        #expect(try await fixture.copy(try fixture.difference(4), .toSource) == nil)
        #expect(try await fixture.stored(.int32(4), on: fixture.source) == (try SampleTest.document(DataCompareTests.target[2])))
        let again = try await DataCompare.run(source: AnalysisTest.namespace, in: fixture.source, target: AnalysisTest.namespace, in: fixture.target)
        #expect(again.differences.map(\.key) == [["_id": .int32(5)]])
    }

    @Test("A copy takes the document as it is now, not as the comparison read it, and refuses when it's gone: catches stale documents written back")
    func copiesWhatsThereNow() async throws {
        let fixture = try await Fixture()
        _ = try await fixture.source.update([UpdateStatement(filter: ["_id": .int32(2)], update: .operators(["$set": .document(["name": .string("bb")])]))],
                                            in: AnalysisTest.namespace, options: WriteOptions())
        #expect(try await fixture.copy(try fixture.difference(2), .toTarget) == nil)
        #expect(try await fixture.stored(.int32(2), on: fixture.target)?["name"] == .string("bb"))

        await #expect(throws: DataCompareError("There’s no document in shop.orders with _id 7 to copy. Compare again to see what’s there now.")) {
            _ = try await fixture.copy(try fixture.difference(7), .toTarget)
        }
        #expect(fixture.targetServer.sent("update").count == 1 && fixture.targetServer.sent("insert").isEmpty)
    }

    @Test("Deleting removes the side's document by its _id, and the difference left is what the other side has")
    func deleteDocuments() async throws {
        let fixture = try await Fixture()
        #expect(try await fixture.delete(try fixture.difference(3), from: .toSource) == nil)
        #expect(try await fixture.stored(.int32(3), on: fixture.source) == nil)
        let left = try await fixture.delete(try fixture.difference(2), from: .toTarget)
        let original = try SampleTest.document(DataCompareTests.source[1])
        #expect(left?.kind == .onlyInSource && left?.key == ["_id": .int32(2)] && left?.source == original)
        #expect(fixture.targetServer.sent("delete").first?["deletes"] == .array([.document(["q": .document(["_id": .int32(2)]), "limit": .int32(1)])]))
        await #expect(throws: DataCompareError("There’s no document in shop.orders to delete.")) {
            _ = try await fixture.delete(try fixture.difference(3), from: .toTarget)
        }
    }

    @Test("Copying a field sets it, or unsets it when the copying side doesn't have it, and the difference shrinks to what's left")
    func copyFields() async throws {
        let fixture = try await Fixture()
        let second = try fixture.difference(2)
        let left = try await fixture.copy("name", of: second, .toTarget)
        #expect(left?.fields.map(\.path) == ["tags.1"])
        #expect(try await fixture.stored(.int32(2), on: fixture.target)?["name"] == .string("b"))

        let fourth = try fixture.difference(4)
        let afterZip = try await fixture.copy("address.zip", of: fourth, .toSource)
        #expect(afterZip?.fields.map(\.path) == ["address.city", "extra"])
        #expect(try await fixture.stored(.int32(4), on: fixture.source)?["address"] == .document(["city": .string("Paris")]))
        let afterExtra = try await fixture.copy("extra", of: fourth, .toTarget)
        #expect(afterExtra?.fields.map(\.path) == ["address.city"])
        #expect(try await fixture.stored(.int32(4), on: fixture.target)?["extra"] == nil)
        #expect(fixture.targetServer.sent("update").last?["updates"]?.arrayValue?.first?.documentValue?["u"] == .document(["$unset": .document(["extra": .string("")])]))
    }

    @Test("An array's item is copied as the whole array: catches $unset leaving a null in the array")
    func arrayItems() async throws {
        let fixture = try await Fixture(source: [#"{ _id: 8, tags: ["x"], deep: [[1, 2], [3]] }"#], target: [#"{ _id: 8, tags: ["x", "y", "z"], deep: [[1], [3]] }"#])
        let difference = try fixture.difference(8)
        #expect(difference.fields.map(\.path) == ["tags.1", "tags.2", "deep.0.1"])
        let left = try await fixture.copy("tags.2", of: difference, .toTarget)
        #expect(left?.fields.map(\.path) == ["deep.0.1"])
        #expect(try await fixture.stored(.int32(8), on: fixture.target)?["tags"] == .array([.string("x")]))
        #expect(try await fixture.copy("deep.0.1", of: difference, .toTarget) == nil)
        #expect(try await fixture.stored(.int32(8), on: fixture.target)?["deep"] == (try SampleTest.value("[[1, 2], [3]]")))
    }

    @Test("Matched on other fields, the changed side keeps its own _id, and a missing document is inserted with the copying side's")
    func otherMatchFields() async throws {
        let options = CompareOptions(matchFields: ["sku"], ignoredFields: ["_id"])
        let fixture = try await Fixture(source: [#"{ _id: 4, sku: "C", v: 4 }"#, #"{ _id: 5, sku: "E", v: 5 }"#], target: [#"{ _id: 14, sku: "C", v: 40 }"#],
                                        options: options)
        let changed = try #require(fixture.result.differences.first { $0.key == ["sku": .string("C")] })
        #expect(try await fixture.copy(changed, .toTarget) == nil)
        #expect(try await fixture.stored(fixture.target) == [["_id": .int32(14), "sku": .string("C"), "v": .int32(4)]])
        let missing = try #require(fixture.result.differences.first { $0.key == ["sku": .string("E")] })
        #expect(try await fixture.copy(missing, .toTarget) == nil)
        #expect(try await fixture.stored(.int32(5), on: fixture.target) == ["_id": .int32(5), "sku": .string("E"), "v": .int32(5)])
        // Copying back keeps the source's _id too.
        let field = FieldDifference(path: "v", kind: .changed, source: .int32(4), target: .int32(4))
        #expect(try await DataCompare.copyField(field, of: changed, .toSource, result: fixture.result, sourceSession: fixture.source,
                                                targetSession: fixture.target) == nil)
    }

    @Test("A missing document whose _id the other side already uses is refused in words: catches a copy over an unrelated document")
    func duplicateID() async throws {
        let options = CompareOptions(matchFields: ["sku"], ignoredFields: ["_id"])
        let fixture = try await Fixture(source: [#"{ _id: 5, sku: "E", v: 5 }"#], target: [#"{ _id: 5, sku: "Z", v: 9 }"#], options: options)
        let missing = try #require(fixture.result.differences.first { $0.key == ["sku": .string("E")] })
        await #expect(throws: DataCompareError("Another document in shop.orders already has this document’s _id, so it can’t be copied there.")) {
            _ = try await fixture.copy(missing, .toTarget)
        }
        #expect(try await fixture.stored(fixture.target) == [["_id": .int32(5), "sku": .string("Z"), "v": .int32(9)]])
    }

    @Test("Several documents with the match values are refused before anything is written: catches a guess at which one to change")
    func severalDocuments() async throws {
        let options = CompareOptions(matchFields: ["sku"], ignoredFields: ["_id"])
        let fixture = try await Fixture(source: [#"{ _id: 1, sku: "B", v: 1 }"#], target: [#"{ _id: 2, sku: "B", v: 2 }"#, #"{ _id: 3, sku: "B", v: 3 }"#], options: options)
        #expect(fixture.result.multipleMatches.map(\.target) == [2])
        let stale = DocumentDifference(key: ["sku": .string("B")], kind: .different, source: nil, target: nil,
                                       fields: [FieldDifference(path: "v", kind: .changed, source: .int32(1), target: .int32(2))])
        let message = #"Several documents in shop.orders have sku "B", so PuggleDB can’t tell which one to change. Compare again to see them."#
        await #expect(throws: DataCompareError(message)) { _ = try await fixture.copy(stale, .toTarget) }
        await #expect(throws: DataCompareError(message)) { _ = try await fixture.copy("v", of: stale, .toTarget) }
        #expect(fixture.targetServer.sent("update").isEmpty && fixture.targetServer.sent("insert").isEmpty)
    }

    @Test("Syncing into a read-only connection is refused before anything is sent; the other way still works")
    func readOnly() async throws {
        let fixture = try await Fixture(readOnlyTarget: true)
        let second = try fixture.difference(2)
        await #expect(throws: DatabaseError.readOnly) { _ = try await fixture.copy(second, .toTarget) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await fixture.copy("name", of: second, .toTarget) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await fixture.delete(second, from: .toTarget) }
        #expect(fixture.targetServer.sent("find").count == 1)
        #expect(try await fixture.copy(second, .toSource) == nil)
    }

    @Test("A field's _id, or a path update operators can't name, is refused in words")
    func unnamedFields() async throws {
        let fixture = try await Fixture(source: [#"{ _id: 1, "$weird": 1, sku: "A" }"#], target: [#"{ _id: 2, "$weird": 2, sku: "A" }"#],
                                        options: CompareOptions(matchFields: ["sku"]))
        let difference = try #require(fixture.result.differences.first)
        #expect(difference.fields.map(\.path) == ["_id", "$weird"])
        await #expect(throws: DataCompareError("A document’s _id can’t be changed, so it can’t be copied.")) {
            _ = try await fixture.copy("_id", of: difference, .toTarget)
        }
        await #expect(throws: DataCompareError("“$weird” can’t be named in an update, so it can only be copied with its document. Copy the whole document instead.")) {
            _ = try await fixture.copy("$weird", of: difference, .toTarget)
        }
    }
}

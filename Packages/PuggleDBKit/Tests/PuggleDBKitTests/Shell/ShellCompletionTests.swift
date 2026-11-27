import Foundation
import Testing
@testable import PuggleDBKit

/// Completions in the shell editor: what's offered where, and the range it replaces.
@Suite("Shell completions")
struct ShellCompletionTests {
    private static let context = ShellCompletionContext(
        databaseNames: ["admin", "reports", "shop"],
        collectionNames: ["customers", "my-orders", "orders", "system.views"],
        fieldNames: { collection in
            switch collection {
            case "orders": ["_id", "status", "total", "address.city", "items"]
            case "customers": ["_id", "name"]
            default: []
            }
        }
    )

    /// Completions with the cursor at `|` in `text`.
    private static func complete(_ text: String) -> ShellCompletions {
        let cursor = (text as NSString).range(of: "|").location
        let script = text.replacingOccurrences(of: "|", with: "")
        return MongoShell.completions(in: script, cursor: cursor == NSNotFound ? script.utf16.count : cursor, context: context)
    }

    private static func texts(_ text: String) -> [String] {
        complete(text).items.map(\.text)
    }

    @Test("After db., the current database's collections, then its methods; names that aren't identifiers go through getCollection")
    func afterDatabase() {
        let completions = Self.complete("db.|")
        #expect(completions.range == NSRange(location: 3, length: 0))
        #expect(Array(completions.items.prefix(4)) == [
            ShellCompletion(text: "customers", kind: .collection), ShellCompletion(text: "getCollection(\"my-orders\")", kind: .collection),
            ShellCompletion(text: "orders", kind: .collection), ShellCompletion(text: "system.views", kind: .collection),
        ])
        #expect(completions.items.contains(ShellCompletion(text: "getCollectionNames", kind: .method, detail: "getCollectionNames()")))
        let partial = Self.complete("db.or|")
        #expect(partial.range == NSRange(location: 3, length: 2))
        #expect(partial.items.map(\.text) == ["orders"])
        #expect(Self.texts("db.ORD|") == ["orders"])
        #expect(Self.texts("db.getSiblingDB(\"reports\").|").first == "getCollection")
        #expect(!Self.texts("db.getSiblingDB(\"reports\").|").contains("orders"))
    }

    @Test("After a collection, its methods; after find(…) or a cursor chain, cursor methods; after aggregate(…), aggregation cursor methods")
    func afterCollectionsAndCursors() {
        #expect(Self.texts("db.orders.fi|") == ["find", "findOne", "findOneAndUpdate", "findOneAndReplace", "findOneAndDelete"])
        #expect(Self.texts("db[\"my-orders\"].insert|") == ["insertOne", "insertMany"])
        #expect(Self.texts("db.getCollection(\"orders\").dele|") == ["deleteOne", "deleteMany"])
        #expect(Self.texts("db.orders.find({ a: 1 }).|").contains("sort"))
        #expect(Self.texts("db.orders.find({ a: 1 }).sort({ total: -1 }).li|") == ["limit"])
        #expect(Self.texts("db.orders.find()\n  .sort({ a: 1 })\n  .to|") == ["toArray"])
        #expect(Self.texts("db.orders.aggregate([]).|").contains("toArray"))
        #expect(!Self.texts("db.orders.aggregate([]).|").contains("sort"))
        #expect(Self.texts("db.orders.countDocuments().|").isEmpty)
        #expect(Self.texts("rs.st|") == ["status"])
        #expect(Self.texts("EJSON.|") == ["stringify", "parse"])
        #expect(Self.texts("console.l|") == ["log"])
    }

    @Test("In a filter's keys, the collection's field names, quoted when they need it; operators when the word starts with $")
    func filterKeys() {
        let fields = Self.complete("db.orders.find({ st|")
        #expect(fields.range == NSRange(location: 17, length: 2))
        #expect(fields.items == [ShellCompletion(text: "status", kind: .field)])
        #expect(Self.texts("db.orders.find({ |").contains("\"address.city\""))
        #expect(Self.texts("db.orders.find({ status: \"a\", to|") == ["total"])
        #expect(Self.texts("db.orders.find({ $o|") == ["$or", "$options"])
        #expect(Self.texts("db.orders.find({ status: { $i|") == ["$in"])
        #expect(Self.texts("db.orders.find({ $and: [{ to|") == ["total"])
        #expect(Self.texts("db.customers.deleteMany({ na|") == ["name"])
        #expect(Self.texts("db.orders.find({ \"addr|") == ["address.city"])
        // In a value position, nothing from the collection.
        #expect(!Self.texts("db.orders.find({ status: |").contains("status"))
    }

    @Test("Updates offer update operators, then field names inside them; pipelines offer stages, then fields and expressions")
    func updatesAndPipelines() {
        #expect(Self.texts("db.orders.updateOne({ _id: 1 }, { $se|") == ["$set", "$setOnInsert"])
        #expect(Self.texts("db.orders.updateMany({}, { $set: { to|") == ["total"])
        #expect(Self.texts("db.orders.aggregate([{ $gr|") == ["$group", "$graphLookup"])
        #expect(Self.texts("db.orders.aggregate([{ $match: { sta|") == ["status"])
        #expect(Self.texts("db.orders.aggregate([{ $match: {} }, { $group: { _id: \"$sta|") == ["$status"])
        #expect(Self.texts("db.orders.aggregate([{ $group: { _id: null, n: { $su|") == ["$sum", "$subtract", "$substr"])
        #expect(Self.texts("db.orders.find({}, { ite|") == ["items"])
        #expect(Self.texts("db.orders.find().sort({ tot|") == ["total"])
    }

    @Test("use completes database names, show its arguments, getCollection(\"…\") collection names")
    func namesInCommands() {
        let use = Self.complete("print(1)\nuse sh|")
        #expect(use.range == NSRange(location: 13, length: 2))
        #expect(use.items == [ShellCompletion(text: "shop", kind: .database)])
        #expect(Self.texts("use |") == ["admin", "reports", "shop"])
        #expect(Self.texts("show c|") == ["collections"])
        #expect(Self.texts("db.getCollection(\"cu|") == ["customers"])
        #expect(Self.texts("db.getSiblingDB(\"re|") == ["reports"])
    }

    @Test("At the start of a statement, shell commands, db, globals, constructors and keywords; in an expression, values")
    func statementStart() {
        let start = Self.complete("|")
        #expect(start.items.first == ShellCompletion(text: "use", kind: .helper, detail: "use <database>"))
        #expect(start.items.contains(ShellCompletion(text: "db", kind: .helper, detail: "the current database")))
        #expect(start.items.contains { $0.text == "ObjectId" && $0.kind == .constructor })
        #expect(start.items.contains(ShellCompletion(text: "const", kind: .keyword)))
        #expect(Self.texts("db.orders.find()\npri|") == ["print", "printjson"])
        let value = Self.texts("var id = Obj|")
        #expect(value == ["ObjectId"])
        #expect(!Self.texts("var x = |").contains("use"))
        #expect(Self.texts("var x = |").contains("db"))
        #expect(Self.texts("db.orders.find({ at: ISO|") == ["ISODate"])
    }

    @Test("Only the text before the cursor counts, in UTF-16 offsets")
    func cursorPosition() {
        let script = "db.\"😀\"\ndb.orders.find()"
        let cursor = ("db.\"😀\"\ndb.or" as NSString).length
        let completions = MongoShell.completions(in: script, cursor: cursor, context: Self.context)
        #expect(completions.range == NSRange(location: cursor - 2, length: 2))
        #expect(completions.items.map(\.text) == ["orders"])
        #expect(MongoShell.completions(in: "db.", cursor: 99, context: Self.context).range == NSRange(location: 3, length: 0))
    }
}

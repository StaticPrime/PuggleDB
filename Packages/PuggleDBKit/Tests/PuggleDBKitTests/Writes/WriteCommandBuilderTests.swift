import Testing
@testable import PuggleDBKit

/// Write command bodies: the command name first, then the options, and a `comment` and
/// `maxTimeMS` on every one. `statementCommand` then splices the statements in as an
/// array, each one's bytes as they are.
@Suite("Write command builder")
struct WriteCommandBuilderTests {
    private static let namespace = CollectionNamespace(database: "shop", collection: "orders")

    @Test("Insert, update and delete bodies hold ordered, maxTimeMS and comment, before their statements: catches documents sent twice")
    func statementCommands() {
        let options = WriteOptions(ordered: false)
        for (name, body) in [
            ("insert", CommandBuilder.insert(Self.namespace.collection, options: options)),
            ("update", CommandBuilder.update(Self.namespace.collection, options: options)),
            ("delete", CommandBuilder.delete(Self.namespace.collection, options: options)),
        ] {
            #expect(body.keys == [name, "ordered", "maxTimeMS", "comment"], "\(name)")
            #expect(body[name] == .string("orders"))
            #expect(body["ordered"] == .bool(false))
            #expect(body["maxTimeMS"] == .int32(60_000), "the default write limit")
            #expect(body["comment"] == .string(CommandBuilder.defaultComment))
        }
    }

    @Test("A namespace command that can't be encoded is refused as an invalid write before anything is sent: catches it reading as sent")
    func checkEncodable() throws {
        try CommandBuilder.checkEncodable(CommandBuilder.dropCollection("orders", options: WriteOptions()))
        let options: BSONDocument = ["validator": .document(["bad\u{0}name": .int32(1)])]
        #expect {
            try CommandBuilder.checkEncodable(CommandBuilder.createCollection("orders", options: options, write: WriteOptions()))
        } throws: { error in
            if case .invalidWrite? = error as? DatabaseError { true } else { false }
        }
    }

    @Test("Each statement command names the array its statements go in: catches inserts sent under the wrong field")
    func statementsFields() {
        #expect(CommandBuilder.statementsField(forCommand: "insert") == "documents")
        #expect(CommandBuilder.statementsField(forCommand: "update") == "updates")
        #expect(CommandBuilder.statementsField(forCommand: "delete") == "deletes")
        #expect(CommandBuilder.statementsField(forCommand: "find") == nil)
    }

    @Test("A statement command is the body, then its statements as an array, each statement's bytes exactly: catches documents re-encoded")
    func statementCommand() throws {
        let body = CommandBuilder.insert("orders", options: WriteOptions())
        let documents: [BSONDocument] = [["_id": .int32(1), "n": .int64(5)], ["_id": .int32(2)]]
        let batch = try RawDocumentBatch(documents)
        let command = try CommandBuilder.statementCommand(body, field: "documents", statements: batch)
        let decoded = try command.decoded()
        #expect(decoded.keys == body.keys + ["documents"])
        #expect(decoded["documents"] == .array(documents.map(BSONValue.document)))
        for statement in batch {
            #expect(Self.contains(command.bytes, statement.bytes), "A statement's bytes weren't copied in as they were")
        }
    }

    @Test("A statement command's fixed size plus each statement and its overhead is never under its real size: catches a command over the limit")
    func statementCommandSize() throws {
        let body = CommandBuilder.update("orders", options: WriteOptions())
        let statements = try (0..<12).map { index in
            let set: UpdateSpec = .operators(["$set": .document(["n": .int32(1)])])
            return try CommandBuilder.updateStatement(UpdateStatement(filter: ["_id": .int32(Int32(index))], update: set))
        }
        let fixed = try CommandBuilder.statementCommandFixedSize(body, field: "updates", database: "shop")
        let estimate = fixed + statements.reduce(0) { $0 + $1.count + CommandBuilder.statementElementOverhead }
        var withDB = try CommandBuilder.statementCommand(body, field: "updates", statements: statements).decoded()
        withDB.append("$db", .string("shop"))
        #expect(estimate >= (try withDB.bsonBytes()).count)
    }

    private static func contains(_ haystack: ArraySlice<UInt8>, _ needle: ArraySlice<UInt8>) -> Bool {
        let haystack = Array(haystack), needle = Array(needle)
        guard needle.count <= haystack.count else { return false }
        return (0...(haystack.count - needle.count)).contains { Array(haystack[$0..<($0 + needle.count)]) == needle }
    }

    @Test("Bypass Document Validation is sent only when asked, with the caller's time limit and comment: catches validation skipped by default")
    func bypassAndOverrides() {
        let body = CommandBuilder.insert("orders", options: WriteOptions(bypassDocumentValidation: true, maxTimeMS: 5_000, comment: "Import"))
        #expect(body.keys == ["insert", "ordered", "bypassDocumentValidation", "maxTimeMS", "comment"])
        #expect(body["bypassDocumentValidation"] == .bool(true))
        #expect(body["maxTimeMS"] == .int32(5_000))
        #expect(body["comment"] == .string("Import"))
        #expect(CommandBuilder.insert("orders", options: WriteOptions())["bypassDocumentValidation"] == nil)
    }

    @Test("Create takes the collection's options after its name, without letting them rename it: catches a validator dropped or a renamed target")
    func createCollection() {
        let options: BSONDocument = [
            "create": .string("other"),
            "validator": .document(["n": .document(["$gte": .int32(0)])]),
            "capped": .bool(true),
            "size": .int32(4096),
        ]
        let body = CommandBuilder.createCollection("orders", options: options, write: WriteOptions())
        #expect(body.keys == ["create", "validator", "capped", "size", "maxTimeMS", "comment"])
        #expect(body["create"] == .string("orders"))
        #expect(body["validator"] == options["validator"])
    }

    @Test("Drop, drop database, create and drop indexes carry the names they act on: catches dropping the wrong thing")
    func namespaceCommands() {
        let options = WriteOptions()
        let drop = CommandBuilder.dropCollection("orders", options: options)
        #expect(drop.keys == ["drop", "maxTimeMS", "comment"])
        #expect(drop["drop"] == .string("orders"))

        let dropDatabase = CommandBuilder.dropDatabase(options: options)
        #expect(dropDatabase.keys == ["dropDatabase", "maxTimeMS", "comment"])
        #expect(dropDatabase["dropDatabase"] == .int32(1))

        let index: BSONDocument = ["key": .document(["sku": .int32(1)]), "name": .string("sku_1"), "unique": .bool(true)]
        let create = CommandBuilder.createIndexes("orders", indexes: [index], options: options)
        #expect(create.keys == ["createIndexes", "indexes", "maxTimeMS", "comment"])
        #expect(create["indexes"] == .array([.document(index)]))

        let dropIndexes = CommandBuilder.dropIndexes("orders", names: ["sku_1", "n_1"], options: options)
        #expect(dropIndexes.keys == ["dropIndexes", "index", "maxTimeMS", "comment"])
        #expect(dropIndexes["index"] == .array([.string("sku_1"), .string("n_1")]))
    }
}

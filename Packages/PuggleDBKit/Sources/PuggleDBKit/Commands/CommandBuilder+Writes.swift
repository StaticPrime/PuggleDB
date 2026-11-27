/// Write commands. A statement command (insert, update, delete) is built in two steps: its body
/// here, then its statements, which travel either inside the body as an array
/// (`statementCommand`, for a small write) or beside it as an OP_MSG document sequence (for a
/// large one). Either way each statement's bytes are copied as they are.
extension CommandBuilder {
    /// A write's limit when the caller doesn't set one.
    public static let defaultWriteMaxTimeMS = 60_000

    // MARK: Statement commands

    /// `insert`; its documents go in `documents`.
    public static func insert(_ collection: String, options: WriteOptions) -> BSONDocument {
        statementCommand("insert", collection, options: options, sendsBypass: true)
    }

    /// `update`; its statements go in `updates`.
    public static func update(_ collection: String, options: WriteOptions) -> BSONDocument {
        statementCommand("update", collection, options: options, sendsBypass: true)
    }

    /// `delete`; its statements go in `deletes`. Deletes have no validator to bypass.
    public static func delete(_ collection: String, options: WriteOptions) -> BSONDocument {
        statementCommand("delete", collection, options: options, sendsBypass: false)
    }

    /// The array a statement command's statements go in, or nil for a command that has none.
    public static func statementsField(forCommand name: String) -> String? {
        switch name {
        case "insert": "documents"
        case "update": "updates"
        case "delete": "deletes"
        default: nil
        }
    }

    /// What each statement adds to a command besides its own bytes when it travels inside the
    /// body: its element's type byte, and an array index key of up to six digits with its NUL
    /// (`maxWriteBatchSize` is 100,000).
    public static let statementElementOverhead = 8

    /// A statement command's size apart from its statements when they travel inside the body:
    /// the body, the array's element and framing, and the `$db` the client adds.
    public static func statementCommandFixedSize(_ body: BSONDocument, field: String, database: String) throws(DatabaseError) -> Int {
        let body = try encode(body, part: "command")
        let array = 1 + field.utf8.count + 1 + 4 + 1
        let db = 1 + "$db".utf8.count + 1 + 4 + database.utf8.count + 1
        return body.count + array + db
    }

    /// The size of an OP_MSG that carries a statement command's statements as a document
    /// sequence, apart from the statements: the message header and flags, the body with the
    /// `$db` the client adds, and the sequence's kind byte, size and name.
    public static func statementMessageFixedSize(_ body: BSONDocument, field: String, database: String) throws(DatabaseError) -> Int {
        let body = try encode(body, part: "command")
        let db = 1 + "$db".utf8.count + 1 + 4 + database.utf8.count + 1
        let header = 16 + 4
        let bodySection = 1 + body.count + db
        let sequenceSection = 1 + 4 + field.utf8.count + 1
        return header + bodySection + sequenceSection
    }

    /// The body with `field` added as an array of the statements, each statement's bytes copied in
    /// as they are, so no document is re-encoded on its way to the server.
    public static func statementCommand(
        _ body: BSONDocument,
        field: String,
        statements: some Collection<EncodedDocument>
    ) throws(DatabaseError) -> EncodedDocument {
        var array: [UInt8] = [0, 0, 0, 0]
        for (index, statement) in statements.enumerated() {
            array.append(0x03)
            array.append(contentsOf: String(index).utf8)
            array.append(0)
            array.append(contentsOf: statement.bytes)
        }
        array.append(0)
        withUnsafeBytes(of: Int32(array.count).littleEndian) { array.replaceSubrange(0..<4, with: $0) }

        var command = try encode(body, part: "command")
        command.removeLast() // The body's closing NUL: the array goes before it.
        command.append(0x04)
        command.append(contentsOf: field.utf8)
        command.append(0)
        command.append(contentsOf: array)
        command.append(0)
        withUnsafeBytes(of: Int32(command.count).littleEndian) { command.replaceSubrange(0..<4, with: $0) }
        return EncodedDocument(framed: ArraySlice(command))
    }

    private static func statementCommand(_ name: String, _ collection: String, options: WriteOptions, sendsBypass: Bool) -> BSONDocument {
        var command: BSONDocument = [name: .string(collection), "ordered": .bool(options.ordered)]
        if sendsBypass, options.bypassDocumentValidation { command["bypassDocumentValidation"] = .bool(true) }
        command["maxTimeMS"] = .integer(options.maxTimeMS)
        command["comment"] = .string(options.comment)
        return command
    }

    // MARK: Statements

    /// An `updates` statement: `{ q, u, multi, upsert }`, validated first. A replacement's bytes are
    /// copied in as they are, so the document is never re-encoded.
    public static func updateStatement(_ statement: UpdateStatement) throws(DatabaseError) -> EncodedDocument {
        try statement.validate()
        var writer = StatementWriter()
        writer.appendDocument("q", encoded: try encode(statement.filter, part: "filter"))
        switch statement.update {
        case .replacement(let document):
            writer.appendDocument("u", encoded: document.bytes)
        case .operators(let operators):
            writer.appendDocument("u", encoded: try encode(operators, part: "update"))
        case .pipeline(let stages):
            let array = BSONDocument(elements: stages.enumerated().map { BSONElement(key: String($0.offset), value: .document($0.element)) })
            writer.appendArray("u", encoded: try encode(array, part: "pipeline"))
        }
        writer.appendBool("multi", statement.multi)
        writer.appendBool("upsert", statement.upsert)
        return writer.finish()
    }

    /// A `deletes` statement: `{ q, limit }`, where limit 1 deletes the first match and 0 every match.
    public static func deleteStatement(_ statement: DeleteStatement) throws(DatabaseError) -> EncodedDocument {
        var writer = StatementWriter()
        writer.appendDocument("q", encoded: try encode(statement.filter, part: "filter"))
        writer.appendInt32("limit", statement.limit == .one ? 1 : 0)
        return writer.finish()
    }

    /// One part of a statement, which may nest MongoDB's 100 levels on its own.
    private static func encode(_ document: BSONDocument, part: String) throws(DatabaseError) -> [UInt8] {
        do {
            return try document.bsonBytes(maxLevels: BSONNesting.maxLevels)
        } catch {
            throw .invalidWrite(message: "The \(part) can’t be sent: \(reason(error)).")
        }
    }

    /// Refuses a namespace command that can't be encoded (a NUL in a field name, nesting past the
    /// limit), before anything is sent. A command may nest three levels deeper than a document.
    public static func checkEncodable(_ command: BSONDocument) throws(DatabaseError) {
        do {
            _ = try command.bsonBytes(maxLevels: BSONNesting.maxCommandLevels)
        } catch {
            throw .invalidWrite(message: "The command can’t be sent: \(reason(error)).")
        }
    }

    private static func reason(_ error: BSONEncodingError) -> String {
        switch error {
        case .nullInFieldName(let name): "the field name “\(name)” holds a NUL character"
        case .nullInRegex: "a regular expression holds a NUL character"
        case .nestedTooDeeply: "it nests deeper than MongoDB’s \(BSONNesting.maxLevels) levels"
        }
    }

    // MARK: Namespace commands

    /// `create`, with the collection's options (validator, collation, capped, time series, a view's
    /// `viewOn` and `pipeline`, …) after its name. Option keys that would rename the collection or
    /// override the time limit and comment are left out.
    public static func createCollection(_ collection: String, options: BSONDocument, write: WriteOptions) -> BSONDocument {
        var command: BSONDocument = ["create": .string(collection)]
        for element in options where !["create", "maxTimeMS", "comment"].contains(element.key) {
            command.append(element.key, element.value)
        }
        return timed(command, write)
    }

    /// `drop`. Servers before 7.0 answer NamespaceNotFound for a missing collection; the client
    /// treats that as dropped.
    public static func dropCollection(_ collection: String, options: WriteOptions) -> BSONDocument {
        timed(["drop": .string(collection)], options)
    }

    /// `dropDatabase`, run in the database it drops.
    public static func dropDatabase(options: WriteOptions) -> BSONDocument {
        timed(["dropDatabase": .int32(1)], options)
    }

    /// `createIndexes`, each index a `{ key, name, … }` document as `listIndexes` gives it.
    public static func createIndexes(_ collection: String, indexes: [BSONDocument], options: WriteOptions) -> BSONDocument {
        timed(["createIndexes": .string(collection), "indexes": .array(indexes.map(BSONValue.document))], options)
    }

    /// `dropIndexes` by name. One name goes as a string, which every server takes; several go
    /// as an array, which needs MongoDB 4.2.
    public static func dropIndexes(_ collection: String, names: [String], options: WriteOptions) -> BSONDocument {
        let index: BSONValue = names.count == 1 ? .string(names[0]) : .array(names.map(BSONValue.string))
        return timed(["dropIndexes": .string(collection), "index": index], options)
    }

    /// `renameCollection`, which runs in `admin` and names both collections in full. With
    /// `dropTarget`, an existing collection named `to` is dropped first.
    public static func renameCollection(
        _ namespace: CollectionNamespace,
        to newName: String,
        dropTarget: Bool,
        options: WriteOptions
    ) -> BSONDocument {
        let target = CollectionNamespace(database: namespace.database, collection: newName)
        return timed([
            "renameCollection": .string(namespace.description),
            "to": .string(target.description),
            "dropTarget": .bool(dropTarget),
        ], options)
    }

    private static func timed(_ command: BSONDocument, _ options: WriteOptions) -> BSONDocument {
        var command = command
        command["maxTimeMS"] = .integer(options.maxTimeMS)
        command["comment"] = .string(options.comment)
        return command
    }
}

/// Builds one statement from parts that are already encoded, copying each in untouched.
private struct StatementWriter {
    private var bytes: [UInt8] = [0, 0, 0, 0]

    mutating func appendDocument(_ key: StaticString, encoded: some Collection<UInt8>) {
        append(type: 0x03, key: key)
        bytes.append(contentsOf: encoded)
    }

    mutating func appendArray(_ key: StaticString, encoded: some Collection<UInt8>) {
        append(type: 0x04, key: key)
        bytes.append(contentsOf: encoded)
    }

    mutating func appendBool(_ key: StaticString, _ value: Bool) {
        append(type: 0x08, key: key)
        bytes.append(value ? 1 : 0)
    }

    mutating func appendInt32(_ key: StaticString, _ value: Int32) {
        append(type: 0x10, key: key)
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    /// Closes the document and writes its length; the result is framed by construction.
    mutating func finish() -> EncodedDocument {
        bytes.append(0)
        withUnsafeBytes(of: Int32(bytes.count).littleEndian) { length in
            bytes.replaceSubrange(0..<4, with: length)
        }
        return EncodedDocument(framed: ArraySlice(bytes))
    }

    private mutating func append(type: UInt8, key: StaticString) {
        bytes.append(type)
        key.withUTF8Buffer { bytes.append(contentsOf: $0) }
        bytes.append(0)
    }
}

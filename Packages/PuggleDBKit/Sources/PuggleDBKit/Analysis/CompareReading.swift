import Foundation

/// One side of a comparison, read sorted by the match fields through a cursor, a batch at a time, and handed out a run
/// at a time: the documents whose match values sort the same.
///
/// The find sorts with the simple collation, so strings sort by their bytes whatever the collection's own collation,
/// and the merge compares sort keys as the server sorts them (`DocumentPath.sortKey`, `BSONValue.compare`): numbers of
/// every type by value, then strings, documents, arrays and the rest in MongoDB's order of types, and a field holding
/// an array by its smallest item. A run keeps its documents grouped by their match values (`key(of:)`), which tell
/// apart documents that sort the same but don't match, such as two arrays with the same smallest item. A run's
/// documents with a repeated key aren't kept, only counted, since they can't be paired: a match field that every
/// document lacks costs no memory.
struct CompareSide {
    let namespace: CollectionNamespace
    private let cursor: MongoCursor
    private let fields: [String]
    private let paths: [[String]]
    private let batchSize: Int
    private var buffer: [BSONDocument] = []
    private var position = 0
    private var tookFirstBatch = false
    private var peeked: (document: BSONDocument, sortKey: [BSONValue])?

    /// The find's own error when the collection is a view with a collation of its own, which a find can't override.
    static let viewCollationCode = 167

    /// Opens the side's cursor.
    static func open(_ namespace: CollectionNamespace, session: any MongoSession, options: CompareOptions) async throws -> CompareSide {
        let fields = DataCompare.keyFields(options)
        let wireVersion = session.server.maxWireVersion
        let spec = QuerySpec(
            filter: options.filter,
            sort: BSONDocument(elements: fields.map { BSONElement(key: $0, value: .int32(1)) }),
            // Collations came with MongoDB 3.4, and allowDiskUse on finds with 4.4.
            collation: wireVersion >= 5 ? ["locale": .string("simple")] : nil,
            allowDiskUse: wireVersion >= 9 ? true : nil
        )
        let batchSize = max(options.batchSize, 1)
        let cursor: MongoCursor
        do {
            cursor = try await session.openCursor(TransferCommands.find(namespace.collection, spec: spec, batchSize: batchSize), on: namespace.database)
        } catch let error as DatabaseError where error.serverCode == viewCollationCode {
            throw DataCompareError("\(namespace) is a view with a collation of its own, so it can’t be read in the order a comparison needs. "
                + "Compare the collection it’s a view on instead.")
        }
        return CompareSide(namespace: namespace, cursor: cursor, fields: fields, batchSize: batchSize)
    }

    private init(namespace: CollectionNamespace, cursor: MongoCursor, fields: [String], batchSize: Int) {
        self.namespace = namespace
        self.cursor = cursor
        self.fields = fields
        paths = fields.map(DocumentPath.components)
        self.batchSize = batchSize
    }

    /// The next run, or nil at the end.
    mutating func nextRun() async throws -> CompareRun? {
        guard let first = try await peek() else { return nil }
        var run = CompareRun(sortKey: first.sortKey)
        while let next = try await peek(), Self.compare(next.sortKey, run.sortKey) == .orderedSame {
            run.add(next.document, key: DataCompare.key(of: next.document, fields: fields))
            peeked = nil
        }
        return run
    }

    /// Kills the cursor on the server, when it wasn't read to the end.
    func close() async {
        await cursor.close()
    }

    private mutating func peek() async throws -> (document: BSONDocument, sortKey: [BSONValue])? {
        if let peeked { return peeked }
        while position >= buffer.count {
            if !tookFirstBatch {
                tookFirstBatch = true
                buffer = cursor.firstBatch
            } else {
                guard !cursor.isExhausted else { return nil }
                buffer = try await cursor.nextBatch(size: batchSize)
            }
            position = 0
        }
        let document = buffer[position]
        position += 1
        let next = (document: document, sortKey: paths.map { DocumentPath.sortKey($0, in: document, ascending: true) })
        peeked = next
        return next
    }

    /// Sort keys in MongoDB's order, field by field.
    static func compare(_ lhs: [BSONValue], _ rhs: [BSONValue]) -> ComparisonResult {
        for (left, right) in zip(lhs, rhs) {
            let order = BSONValue.compare(left, right)
            if order != .orderedSame { return order }
        }
        return .orderedSame
    }
}

/// Documents of one side whose match values sort the same, grouped by their match values (equal as MongoDB compares
/// values: 1 and 1.0 are one key), in the order each key was first read.
struct CompareRun {
    struct Group {
        var key: BSONDocument
        var count: Int
        /// The document, while the key has only one.
        var document: BSONDocument?
    }

    let sortKey: [BSONValue]
    private(set) var groups: [Group] = []
    private var indexes: [BSONEquivalenceKey: Int] = [:]
    private(set) var documentCount = 0

    init(sortKey: [BSONValue]) {
        self.sortKey = sortKey
    }

    mutating func add(_ document: BSONDocument, key: BSONDocument) {
        documentCount += 1
        let equivalence = BSONEquivalenceKey(.document(key))
        if let index = indexes[equivalence] {
            groups[index].count += 1
            groups[index].document = nil
        } else {
            indexes[equivalence] = groups.count
            groups.append(Group(key: key, count: 1, document: document))
        }
    }

    func group(for key: BSONDocument) -> Group? {
        indexes[BSONEquivalenceKey(.document(key))].map { groups[$0] }
    }
}

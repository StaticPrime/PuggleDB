import Foundation

/// The commands exports and copies read with. Unlike a page's, they carry no `maxTimeMS` of their own: reading a
/// whole collection may take as long as it takes. A query's or an aggregation's own limit is sent when it sets one
/// above 0.
enum TransferCommands {
    static func find(_ collection: String, spec: QuerySpec = QuerySpec(), batchSize: Int, limit: Int? = nil) -> BSONDocument {
        var command: BSONDocument = ["find": .string(collection), "filter": .document(spec.filter)]
        if let sort = spec.sort { command["sort"] = .document(sort) }
        if let projection = spec.projection { command["projection"] = .document(projection) }
        if let hint = spec.hint { command["hint"] = hint.bsonValue }
        if spec.skip > 0 { command["skip"] = .integer(spec.skip) }
        // A limit of 0 or less means none, as it does for the pages.
        if let effective = [spec.limit.flatMap { $0 > 0 ? $0 : nil }, limit].compactMap({ $0 }).min() {
            command["limit"] = .integer(effective)
        }
        command["batchSize"] = .integer(batchSize)
        if let collation = spec.collation { command["collation"] = .document(collation) }
        if let allowDiskUse = spec.allowDiskUse { command["allowDiskUse"] = .bool(allowDiskUse) }
        if let maxTimeMS = spec.maxTimeMS, maxTimeMS > 0 { command["maxTimeMS"] = .integer(maxTimeMS) }
        command["comment"] = .string(spec.comment ?? CommandBuilder.defaultComment)
        return command
    }

    static func aggregate(_ collection: String, pipeline: [BSONDocument], options: AggregateOptions, batchSize: Int) -> BSONDocument {
        var command: BSONDocument = [
            "aggregate": .string(collection),
            "pipeline": .array(pipeline.map(BSONValue.document)),
            "cursor": .document(["batchSize": .integer(batchSize)]),
        ]
        if let allowDiskUse = options.allowDiskUse { command["allowDiskUse"] = .bool(allowDiskUse) }
        if let collation = options.collation { command["collation"] = .document(collation) }
        if let hint = options.hint { command["hint"] = hint.bsonValue }
        if let maxTimeMS = options.maxTimeMS, maxTimeMS > 0 { command["maxTimeMS"] = .integer(maxTimeMS) }
        command["comment"] = .string(options.comment ?? CommandBuilder.defaultComment)
        return command
    }

    /// One collection's `listCollections` entry, for its UUID.
    static func listCollection(_ name: String) -> BSONDocument {
        [
            "listCollections": .int32(1),
            "filter": .document(["name": .string(name)]),
            "nameOnly": .bool(false),
            "cursor": .document([:]),
            "maxTimeMS": .integer(CommandBuilder.metadataMaxTimeMS),
            "comment": .string(CommandBuilder.defaultComment),
        ]
    }

    static let writingPipelineMessage = "A pipeline that writes ($out or $merge) can’t be read from. Remove its last stage to use its results."
}

/// What a job reads: one collection, a query, an aggregation, or documents at hand.
enum ReadSource: Sendable {
    case collection(CollectionNamespace)
    case query(CollectionNamespace, QuerySpec)
    case aggregation(CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions)
    case documents([BSONDocument], name: String)

    var namespace: CollectionNamespace? {
        switch self {
        case .collection(let namespace), .query(let namespace, _), .aggregation(let namespace, _, _): namespace
        case .documents: nil
        }
    }

    /// Whether it reads a whole collection, which brings its options and indexes along.
    var isWholeCollection: Bool {
        if case .collection = self { true } else { false }
    }

    var writesPipeline: Bool {
        if case .aggregation(_, let pipeline, _) = self { CommandBuilder.pipelineWrites(pipeline) } else { false }
    }

    /// The documents expected: a collection's count (answered from its metadata), a query's count, or the documents
    /// given. Nil for an aggregation, and when the count fails or runs out of time.
    func expectedCount(session: any MongoSession) async throws -> Int? {
        let spec: QuerySpec
        switch self {
        case .collection: spec = QuerySpec()
        case .query(_, let query): spec = query
        case .aggregation: return nil
        case .documents(let documents, _): return documents.count
        }
        guard let namespace else { return nil }
        do {
            return try await session.count(of: namespace, spec: spec)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }
}

/// A source's documents a batch at a time, through a cursor that's closed when it isn't read to the end.
struct DocumentFeed {
    private enum Source {
        case cursor(MongoCursor, tookFirstBatch: Bool)
        case documents(ArraySlice<BSONDocument>)
    }

    private var source: Source
    private let batchSize: Int

    /// Opens a cursor on the source (nothing is read for documents at hand). `limit` caps what a scan reads.
    static func open(_ source: ReadSource, session: any MongoSession, batchSize: Int, limit: Int? = nil) async throws -> DocumentFeed {
        let size = max(1, min(batchSize, limit ?? .max))
        let command: BSONDocument
        let namespace: CollectionNamespace
        switch source {
        case .documents(let documents, _):
            return DocumentFeed(source: .documents(documents.prefix(limit ?? .max)), batchSize: size)
        case .collection(let collection):
            namespace = collection
            command = TransferCommands.find(collection.collection, batchSize: size, limit: limit)
        case .query(let collection, let spec):
            namespace = collection
            command = TransferCommands.find(collection.collection, spec: spec, batchSize: size, limit: limit)
        case .aggregation(let collection, let pipeline, let options):
            guard !CommandBuilder.pipelineWrites(pipeline) else { throw TransferError(TransferCommands.writingPipelineMessage) }
            namespace = collection
            let stages = limit.map { pipeline + [["$limit": .integer($0)]] } ?? pipeline
            command = TransferCommands.aggregate(collection.collection, pipeline: stages, options: options, batchSize: size)
        }
        let cursor = try await session.openCursor(command, on: namespace.database)
        return DocumentFeed(source: .cursor(cursor, tookFirstBatch: false), batchSize: size)
    }

    private init(source: Source, batchSize: Int) {
        self.source = source
        self.batchSize = batchSize
    }

    /// Whether everything has been handed out.
    var isFinished: Bool {
        switch source {
        case .cursor(let cursor, let tookFirstBatch): (tookFirstBatch || cursor.firstBatch.isEmpty) && cursor.isExhausted
        case .documents(let rest): rest.isEmpty
        }
    }

    /// The next batch, or nil at the end.
    mutating func next() async throws -> [BSONDocument]? {
        switch source {
        case .documents(let rest):
            guard !rest.isEmpty else { return nil }
            let batch = rest.prefix(batchSize)
            source = .documents(rest.dropFirst(batch.count))
            return Array(batch)
        case .cursor(let cursor, let tookFirstBatch):
            if !tookFirstBatch {
                source = .cursor(cursor, tookFirstBatch: true)
                if !cursor.firstBatch.isEmpty { return cursor.firstBatch }
            }
            while !cursor.isExhausted {
                let batch = try await cursor.nextBatch(size: batchSize)
                if !batch.isEmpty { return batch }
            }
            return nil
        }
    }

    /// Closes the cursor on the server, when it wasn't read to the end.
    func close() async {
        if case .cursor(let cursor, _) = source { await cursor.close() }
    }
}

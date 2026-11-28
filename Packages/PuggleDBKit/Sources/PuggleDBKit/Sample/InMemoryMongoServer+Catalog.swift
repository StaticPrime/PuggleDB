import Foundation

/// Databases, collections, views and indexes: listing, creating, dropping, renaming, and their size statistics.
extension InMemoryMongoServer {
    /// Fields of a `create` command that aren't collection options.
    private static let commandOnlyFields: Set<String> = [
        "create", "$db", "lsid", "$clusterTime", "$readPreference", "comment", "maxTimeMS", "writeConcern", "apiVersion",
        "apiStrict", "apiDeprecationErrors", "txnNumber", "$audit",
    ]

    static let idIndex: BSONDocument = ["v": .int32(2), "key": .document(["_id": .int32(1)]), "name": .string("_id_")]

    /// The `_id_` index (collections only; time-series collections and views have none), then the created ones.
    func allIndexes(_ collection: StoredCollection) -> [BSONDocument] {
        (collection.kind == .collection ? [Self.idIndex] : []) + collection.indexes
    }

    // MARK: Listing

    func listDatabases(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        guard database == "admin" else { throw .unauthorized("listDatabases may only be run against the admin database.") }
        let fields = CommandFields(command)
        let nameOnly = try fields.bool("nameOnly") ?? false
        let filter = try fields.document("filter").map { filter throws(ServerError) in try QueryMatcher(filter) }
        var entries: [BSONValue] = []
        var total: Int64 = 0
        for name in storage.keys.sorted(by: { BSONValue.compareUTF8($0, $1) == .orderedAscending }) {
            let size = Int64(storage[name].map(sizeOnDisk) ?? 0)
            let entry: BSONDocument = ["name": .string(name), "sizeOnDisk": .int64(size), "empty": .bool(false)]
            if let filter, !filter.matches(entry) { continue }
            total += size
            entries.append(.document(nameOnly ? ["name": .string(name)] : entry))
        }
        if nameOnly { return ["databases": .array(entries), "ok": .double(1)] }
        return ["databases": .array(entries), "totalSize": .int64(total), "totalSizeMb": .int64(total / 1_048_576), "ok": .double(1)]
    }

    func listCollections(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let nameOnly = try fields.bool("nameOnly") ?? false
        let filter = try fields.document("filter").map { filter throws(ServerError) in try QueryMatcher(filter) }
        let batchSize = try fields.document("cursor").flatMap { cursor throws(ServerError) in try CommandFields(cursor).nonNegative("batchSize") }
        let collections = storage[database]?.collections ?? [:]
        let names = collections.keys.sorted { BSONValue.compareUTF8($0, $1) == .orderedAscending }
        // Collections first, then views, as MongoDB lists them.
        let ordered = names.filter { collections[$0]?.kind != .view } + names.filter { collections[$0]?.kind == .view }
        var entries: [BSONDocument] = []
        for name in ordered {
            guard let collection = collections[name] else { continue }
            let entry = listCollectionsEntry(name, collection)
            if let filter, !filter.matches(entry) { continue }
            entries.append(nameOnly ? ["name": .string(name), "type": entry["type"] ?? .string("collection")] : entry)
        }
        let namespace = "\(database).$cmd.listCollections"
        let (batch, rest) = Self.batch(entries[...], size: batchSize)
        var id: Int64 = 0
        if !rest.isEmpty {
            id = makeCursorID()
            cursors[id] = ServerCursor(namespace: namespace, remaining: rest)
        }
        let cursor: BSONDocument = ["id": .int64(id), "ns": .string(namespace), "firstBatch": .array(batch.map(BSONValue.document))]
        return ["cursor": .document(cursor), "ok": .double(1)]
    }

    private func listCollectionsEntry(_ name: String, _ collection: StoredCollection) -> BSONDocument {
        switch collection.kind {
        case .view:
            return ["name": .string(name), "type": .string("view"), "options": .document(collection.options), "info": .document(["readOnly": .bool(true)])]
        case .timeseries:
            return ["name": .string(name), "type": .string("timeseries"), "options": .document(collection.options), "info": .document(["readOnly": .bool(false)])]
        case .collection:
            return [
                "name": .string(name),
                "type": .string("collection"),
                "options": .document(collection.options),
                "info": .document(["readOnly": .bool(false), "uuid": .binary(BSONBinary(uuid: collection.uuid))]),
                "idIndex": .document(Self.idIndex),
            ]
        }
    }

    func listIndexes(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        guard let collection = collection(database, name) else { throw .namespaceNotFound("ns does not exist: \(namespace)") }
        guard collection.kind != .view else { throw .viewNotCollection(namespace) }
        let batchSize = try fields.document("cursor").flatMap { cursor throws(ServerError) in try CommandFields(cursor).nonNegative("batchSize") }
        let reply = cursorReply(allIndexes(collection), namespace: namespace, batchSize: batchSize ?? Int.max)
        // listIndexes puts the cursor ID first.
        guard case .document(let cursor)? = reply["cursor"] else { return reply }
        let reordered: BSONDocument = ["id": cursor["id"] ?? .int64(0), "ns": .string(namespace), "firstBatch": cursor["firstBatch"] ?? .array([])]
        return ["cursor": .document(reordered), "ok": .double(1)]
    }

    // MARK: Indexes

    func createIndexes(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        guard let specifications = try fields.array("indexes") else {
            throw .failedToParse("BSON field 'createIndexes.indexes' is missing but a required field")
        }
        guard !specifications.isEmpty else { throw .badValue("Must specify at least one index.") }
        var target: StoredCollection
        var created = false
        if let existing = collection(database, name) {
            guard existing.kind != .view else { throw .viewNotCollection(namespace) }
            target = existing
        } else {
            try Self.validateNamespace(database: database, collection: name)
            target = StoredCollection(kind: .collection, options: [:], documents: [], indexes: [], uuid: Self.uuid(for: namespace))
            created = true
        }
        let before = allIndexes(target).count
        for value in specifications {
            guard case .document(let specification) = value else {
                throw .typeMismatch("The elements of the 'indexes' array must be objects, but found: \(value.type.queryAlias)")
            }
            guard case .document(let key)? = specification["key"], !key.isEmpty else {
                throw ServerError(code: 67, codeName: "CannotCreateIndex", message: "Error in specification \(ServerText.spacedDocument(specification)) :: caused by :: The 'key' field must be a non-empty object")
            }
            for element in key {
                switch element.value {
                case .string(let kind) where ["text", "2dsphere", "2d", "hashed", "wildcard"].contains(kind): continue
                case .string(let kind):
                    throw ServerError(code: 67, codeName: "CannotCreateIndex", message: "Error in specification \(ServerText.spacedDocument(specification)) :: caused by :: Unknown index plugin '\(kind)'")
                default:
                    guard element.value.isNumber, !BSONArithmetic.isZero(element.value) else {
                        throw ServerError(code: 67, codeName: "CannotCreateIndex", message: "Error in specification \(ServerText.spacedDocument(specification)) :: caused by :: Values in index key pattern can't be zero or non-numeric: \(ServerText.compactDocument(key))")
                    }
                }
            }
            let index = StoredCollection.normalizedIndex(specification)
            let indexName = index["name"]?.stringValue ?? ""
            let existingIndexes = allIndexes(target)
            if let existing = existingIndexes.first(where: { $0["name"]?.stringValue == indexName }) {
                if existing["key"].map({ $0.isEquivalent(to: .document(key)) }) == true, Self.sameOptions(existing, index) { continue }
                throw ServerError(code: 86, codeName: "IndexKeySpecsConflict", message: "An existing index has the same name as the requested index. When index names are not specified, they are auto generated and can cause conflicts. Please refer to our documentation. Requested index: \(ServerText.spacedDocument(index)), existing index: \(ServerText.spacedDocument(existing))")
            }
            if let existing = existingIndexes.first(where: { $0["key"].map { $0.isEquivalent(to: .document(key)) } == true }) {
                throw ServerError(code: 85, codeName: "IndexOptionsConflict", message: "Index already exists with a different name: \(existing["name"]?.stringValue ?? "")")
            }
            if index["unique"]?.isTruthyQueryFlag == true {
                var checker = UniqueIndexes(indexes: [index], namespace: namespace)
                for document in target.documents {
                    if let duplicate = checker.duplicate(of: document) {
                        throw ServerError(code: 11000, codeName: "DuplicateKey", message: "Index build failed: \(target.uuid.uuidString.lowercased()): Collection \(namespace) ( \(target.uuid.uuidString.lowercased()) ) :: caused by :: \(duplicate.error.message)")
                    }
                    checker.add(document)
                }
            }
            target.indexes.append(index)
            // `$indexStats` counts a new index's uses from now.
            target.indexUsage[indexName] = IndexUsage(since: now)
        }
        storage[database, default: StoredDatabase()].collections[name] = target
        let after = allIndexes(target).count
        var reply: BSONDocument = [
            "numIndexesBefore": .integer(before),
            "numIndexesAfter": .integer(after),
            "createdCollectionAutomatically": .bool(created),
        ]
        if after == before { reply.append("note", .string("all indexes already exist")) }
        reply.append("ok", .double(1))
        return reply
    }

    /// Whether two index specifications differ only in their names and versions.
    private static func sameOptions(_ lhs: BSONDocument, _ rhs: BSONDocument) -> Bool {
        let ignored: Set<String> = ["v", "name", "key"]
        let left = lhs.filter { !ignored.contains($0.key) }
        let right = rhs.filter { !ignored.contains($0.key) }
        return BSONValue.document(BSONDocument(elements: left)).isEquivalent(to: .document(BSONDocument(elements: right)))
    }

    func dropIndexes(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        guard var target = collection(database, name) else { throw .namespaceNotFound("ns not found \(namespace)") }
        guard target.kind != .view else { throw .viewNotCollection(namespace) }
        let was = allIndexes(target).count
        guard let index = command["index"] else { throw .failedToParse("BSON field 'dropIndexes.index' is missing but a required field") }
        switch index {
        case .string("*"):
            target.indexes.removeAll()
            storage[database]?.collections[name] = target
            return ["nIndexesWas": .integer(was), "msg": .string("non-_id indexes dropped for collection"), "ok": .double(1)]
        case .string(let indexName):
            try Self.removeIndexes([indexName], from: &target)
        case .array(let values):
            var names: [String] = []
            for value in values {
                guard case .string(let indexName) = value else {
                    throw .typeMismatch("dropIndexes \(namespace) (\(target.uuid.uuidString.lowercased())) failed to drop multiple indexes: index names must be strings")
                }
                names.append(indexName)
            }
            try Self.removeIndexes(names, from: &target)
        case .document(let key):
            if BSONValue.document(key).isEquivalent(to: .document(["_id": .int32(1)])) { throw .invalidOptions("cannot drop _id index") }
            guard let position = target.indexes.firstIndex(where: { $0["key"].map { $0.isEquivalent(to: .document(key)) } == true }) else {
                throw ServerError(code: 27, codeName: "IndexNotFound", message: "can't find index with key: \(ServerText.spacedDocument(key))")
            }
            target.indexes.remove(at: position)
        default:
            throw .typeMismatch("BSON field 'dropIndexes.index' is the wrong type '\(index.type.queryAlias)', expected types '[string, object, array]'")
        }
        storage[database]?.collections[name] = target
        return ["nIndexesWas": .integer(was), "ok": .double(1)]
    }

    private static func removeIndexes(_ names: [String], from collection: inout StoredCollection) throws(ServerError) {
        for name in names {
            if name == "_id_" { throw .invalidOptions("cannot drop _id index") }
            guard collection.indexes.contains(where: { $0["name"]?.stringValue == name }) else {
                throw ServerError(code: 27, codeName: "IndexNotFound", message: "index not found with name [\(name)]")
            }
        }
        collection.indexes.removeAll { index in names.contains(index["name"]?.stringValue ?? "") }
    }

    // MARK: Creating, dropping, renaming

    func create(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        try Self.validateNamespace(database: database, collection: name)
        var options = BSONDocument()
        for element in command.dropFirst() where !Self.commandOnlyFields.contains(element.key) {
            options.append(element.key, element.value)
        }
        var new: StoredCollection
        if let viewOn = command["viewOn"] {
            guard case .string(let source) = viewOn else {
                throw .typeMismatch("BSON field 'create.viewOn' is the wrong type '\(viewOn.type.queryAlias)', expected type 'string'")
            }
            let pipelineValue = command["pipeline"] ?? .array([])
            guard case .array(let stageValues) = pipelineValue else {
                throw .typeMismatch("BSON field 'create.pipeline' is the wrong type '\(pipelineValue.type.queryAlias)', expected type 'array'")
            }
            var stages: [BSONDocument] = []
            for value in stageValues {
                guard case .document(let stage) = value else { throw .typeMismatch("Each element of the 'pipeline' array must be an object") }
                stages.append(stage)
            }
            _ = try AggregationPipeline(stages)
            new = StoredCollection(kind: .view, options: ["viewOn": .string(source), "pipeline": .array(stageValues)], documents: [],
                                   indexes: [], uuid: Self.uuid(for: namespace))
        } else if command["pipeline"] != nil {
            throw .badValue("'pipeline' requires 'viewOn' to also be specified")
        } else if let timeseriesValue = command["timeseries"] {
            guard case .document(let timeseries) = timeseriesValue else {
                throw .typeMismatch("BSON field 'create.timeseries' is the wrong type '\(timeseriesValue.type.queryAlias)', expected type 'object'")
            }
            guard case .string? = timeseries["timeField"] else {
                throw .location(40414, "BSON field 'timeseries.timeField' is missing but a required field")
            }
            if let granularity = timeseries["granularity"], !["seconds", "minutes", "hours"].contains(granularity.stringValue ?? "") {
                throw .badValue("BSON field 'timeseries.granularity' is not a valid granularity: \(ServerText.value(granularity))")
            }
            options["timeseries"] = .document(StoredCollection.normalizedTimeseries(timeseries))
            new = StoredCollection(kind: .timeseries, options: options, documents: [], indexes: [], uuid: Self.uuid(for: namespace))
        } else {
            try DocumentValidation.checkOptions(options, command: "create")
            if options["capped"]?.isTruthyQueryFlag == true {
                guard let size = options["size"], size.isNumber else { throw .invalidOptions("the 'size' field is required when 'capped' is true") }
                options["size"] = size
            }
            new = StoredCollection(kind: .collection, options: options, documents: [], indexes: [], uuid: Self.uuid(for: namespace))
        }
        if let existing = collection(database, name) {
            if existing.kind == new.kind, BSONValue.document(existing.options).isEquivalent(to: .document(new.options)) {
                return ["ok": .double(1)]
            }
            var described = existing.options
            if existing.kind == .collection { described.append("uuid", .binary(BSONBinary(uuid: existing.uuid))) }
            throw .namespaceExists("namespace \(namespace) already exists, but with different options: \(ServerText.spacedDocument(described))")
        }
        storage[database, default: StoredDatabase()].collections[name] = new
        if new.kind == .view { updateSystemViews(database: database) }
        return ["ok": .double(1)]
    }

    /// Rewrites `system.views` from the database's views.
    func updateSystemViews(database: String) {
        guard var stored = storage[database] else { return }
        let views = stored.collections.filter { $0.value.kind == .view }.sorted { BSONValue.compareUTF8($0.key, $1.key) == .orderedAscending }
        guard !views.isEmpty || stored.collections["system.views"] != nil else { return }
        var system = stored.collections["system.views"]
            ?? StoredCollection(kind: .collection, options: [:], documents: [], indexes: [], uuid: Self.uuid(for: "\(database).system.views"))
        system.documents = views.map { Self.viewDocument(database: database, name: $0.key, options: $0.value.options) }
        stored.collections["system.views"] = system
        storage[database] = stored
    }

    func drop(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let name = try CommandFields(command).collectionName()
        let namespace = "\(database).\(name)"
        // Dropping a collection that isn't there succeeds, as it has since MongoDB 7.0.
        guard let existing = collection(database, name) else { return ["ok": .double(1)] }
        let indexCount = allIndexes(existing).count
        storage[database]?.collections[name] = nil
        if existing.kind == .view { updateSystemViews(database: database) }
        if storage[database]?.collections.isEmpty == true { storage[database] = nil }
        closeCursors { $0 == namespace }
        if existing.kind == .view { return ["ns": .string(namespace), "ok": .double(1)] }
        return ["nIndexesWas": .integer(indexCount), "ns": .string(namespace), "ok": .double(1)]
    }

    func dropDatabase(_ database: String) -> BSONDocument {
        guard storage[database] != nil else { return ["ok": .double(1)] }
        storage[database] = nil
        closeCursors { $0.hasPrefix(database + ".") }
        return ["ok": .double(1)]
    }

    func renameCollection(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        guard database == "admin" else { throw .unauthorized("renameCollection may only be run against the admin database.") }
        let fields = CommandFields(command)
        let source = try fields.collectionName()
        guard let target = try fields.string("to") else {
            throw .failedToParse("BSON field 'renameCollection.to' is missing but a required field")
        }
        let dropTarget = try fields.bool("dropTarget") ?? false
        guard let (sourceDatabase, sourceName) = Self.splitNamespace(source) else { throw .invalidNamespace("Invalid source namespace: \(source)") }
        guard let (targetDatabase, targetName) = Self.splitNamespace(target) else { throw .invalidNamespace("Invalid target namespace: \(target)") }
        guard var moving = collection(sourceDatabase, sourceName) else {
            throw .namespaceNotFound("Source collection \(source) does not exist")
        }
        guard moving.kind != .view else { throw .viewNotCollection(source) }
        guard source != target else { throw ServerError(code: 20, codeName: "IllegalOperation", message: "Can't rename a collection to itself") }
        try Self.validateNamespace(database: targetDatabase, collection: targetName)
        if let existing = collection(targetDatabase, targetName) {
            guard dropTarget else { throw .namespaceExists("target namespace exists") }
            storage[targetDatabase]?.collections[targetName] = nil
            if existing.kind == .view { updateSystemViews(database: targetDatabase) }
        }
        storage[sourceDatabase]?.collections[sourceName] = nil
        if storage[sourceDatabase]?.collections.isEmpty == true { storage[sourceDatabase] = nil }
        if sourceDatabase != targetDatabase { moving.uuid = Self.uuid(for: target) }
        storage[targetDatabase, default: StoredDatabase()].collections[targetName] = moving
        closeCursors { $0 == source || $0 == target }
        return ["ok": .double(1)]
    }

    static func splitNamespace(_ namespace: String) -> (String, String)? {
        guard let dot = namespace.firstIndex(of: "."), dot != namespace.startIndex, namespace.index(after: dot) != namespace.endIndex else {
            return nil
        }
        return (String(namespace[..<dot]), String(namespace[namespace.index(after: dot)...]))
    }

    /// Rejects names a server wouldn't create: empty, with `$` or NUL, system namespaces, or bad database names.
    static func validateNamespace(database: String, collection: String) throws(ServerError) {
        let badDatabaseCharacters: Set<Character> = ["/", "\\", ".", " ", "\"", "$", "\0"]
        guard !database.isEmpty, database.utf8.count < 64, !database.contains(where: badDatabaseCharacters.contains) else {
            throw .invalidNamespace("Invalid database name: '\(database)'")
        }
        guard !collection.isEmpty, !collection.contains("$"), !collection.contains("\0"), !collection.hasPrefix(".") else {
            throw .invalidNamespace("Invalid collection name: \(collection)")
        }
        if collection.hasPrefix("system."), !["system.js", "system.profile", "system.views"].contains(collection) {
            throw .invalidNamespace("Invalid system namespace: \(database).\(collection)")
        }
    }

    // MARK: Statistics

    struct CollectionSizes {
        var count: Int
        var dataSize: Int
        var storageSize: Int
        var indexSizes: [(name: String, size: Int)]
        var totalIndexSize: Int { indexSizes.reduce(0) { $0 + $1.size } }
    }

    /// Estimates in the spirit of a real server's storage: data from the documents' BSON sizes, compressed about in half and
    /// stored in 4 KiB blocks; each index from its keys' sizes.
    func sizes(of collection: StoredCollection) -> CollectionSizes {
        let dataSize = collection.documents.reduce(0) { $0 + BSONSize.of($1) }
        let storageSize = collection.kind == .view ? 0 : 4096 + Self.roundUp(dataSize / 2, to: 4096)
        let indexSizes = allIndexes(collection).map { index -> (name: String, size: Int) in
            let paths = (index["key"]?.documentValue ?? [:]).keys.map(DocumentPath.components)
            let keyBytes = collection.documents.reduce(0) { total, document in
                total + 8 + paths.reduce(0) { $0 + BSONSize.of(DocumentPath.plainValue($1, in: document) ?? .null) }
            }
            return (index["name"]?.stringValue ?? "", 4096 + Self.roundUp(keyBytes / 2, to: 4096))
        }
        return CollectionSizes(count: collection.documents.count, dataSize: dataSize, storageSize: storageSize, indexSizes: indexSizes)
    }

    private static func roundUp(_ value: Int, to multiple: Int) -> Int {
        (value + multiple - 1) / multiple * multiple
    }

    func sizeOnDisk(_ database: StoredDatabase) -> Int {
        database.collections.values.reduce(0) { total, collection in
            let sizes = sizes(of: collection)
            return total + sizes.storageSize + sizes.totalIndexSize
        }
    }

    func collStats(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        let scale = max(try fields.integer("scale") ?? 1, 1)
        guard let collection = collection(database, name) else {
            return [
                "ns": .string(namespace), "size": .int32(0), "count": .int32(0), "numOrphanDocs": .int32(0), "storageSize": .int32(0),
                "totalSize": .int32(0), "nindexes": .int32(0), "totalIndexSize": .int32(0), "indexDetails": .document([:]),
                "indexSizes": .document([:]), "scaleFactor": .integer(scale), "ok": .double(1),
            ]
        }
        guard collection.kind != .view else { throw .viewNotCollection(namespace) }
        var reply = storageStats(collection, namespace: namespace, scale: scale)
        reply.append("ok", .double(1))
        return reply
    }

    /// `collStats`' reply without `ok`, which `$collStats` also reports as `storageStats`.
    func storageStats(_ collection: StoredCollection, namespace: String, scale: Int) -> BSONDocument {
        let sizes = sizes(of: collection)
        var stats: BSONDocument = ["ns": .string(namespace), "size": .integer(sizes.dataSize / scale), "count": .integer(sizes.count)]
        if sizes.count > 0 { stats.append("avgObjSize", .integer(sizes.dataSize / sizes.count)) }
        stats.append("numOrphanDocs", .int32(0))
        stats.append("storageSize", .integer(sizes.storageSize / scale))
        stats.append("freeStorageSize", .int32(0))
        let capped = collection.options["capped"]?.isTruthyQueryFlag == true
        stats.append("capped", .bool(capped))
        if capped {
            if let max = collection.options["max"] { stats.append("max", max) }
            stats.append("maxSize", .integer((collection.options["size"]?.exactInteger ?? 0) / scale))
        }
        if collection.kind == .timeseries, case .document(let timeseries)? = collection.options["timeseries"] {
            let buckets = (sizes.count + 99) / 100
            let (database, name) = Self.splitNamespace(namespace) ?? (namespace, "")
            stats.append("timeseries", .document([
                "bucketsNs": .string("\(database).system.buckets.\(name)"),
                "bucketCount": .integer(buckets),
                "avgBucketSize": .integer(buckets > 0 ? sizes.dataSize / buckets : 0),
                "timeField": timeseries["timeField"] ?? .null,
            ]))
        }
        stats.append("nindexes", .integer(sizes.indexSizes.count))
        stats.append("indexDetails", .document([:]))
        stats.append("indexBuilds", .array([]))
        stats.append("totalIndexSize", .integer(sizes.totalIndexSize / scale))
        stats.append("totalSize", .integer((sizes.storageSize + sizes.totalIndexSize) / scale))
        stats.append("indexSizes", .document(BSONDocument(elements: sizes.indexSizes.map { BSONElement(key: $0.name, value: .integer($0.size / scale)) })))
        stats.append("scaleFactor", .integer(scale))
        return stats
    }

    func dbStats(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let scale = max(try CommandFields(command).integer("scale") ?? 1, 1)
        var collections = 0
        var views = 0
        var objects = 0
        var dataSize = 0
        var storageSize = 0
        var indexes = 0
        var indexSize = 0
        for collection in (storage[database]?.collections ?? [:]).values {
            if collection.kind == .view {
                views += 1
                continue
            }
            collections += 1
            let sizes = sizes(of: collection)
            objects += sizes.count
            dataSize += sizes.dataSize
            storageSize += sizes.storageSize
            indexes += sizes.indexSizes.count
            indexSize += sizes.totalIndexSize
        }
        return [
            "db": .string(database),
            "collections": .int64(Int64(collections)),
            "views": .int64(Int64(views)),
            "objects": .int64(Int64(objects)),
            "avgObjSize": .double(objects > 0 ? Double(dataSize) / Double(objects) : 0),
            "dataSize": .integer(dataSize / scale),
            "storageSize": .integer(storageSize / scale),
            "indexes": .int64(Int64(indexes)),
            "indexSize": .integer(indexSize / scale),
            "totalSize": .integer((storageSize + indexSize) / scale),
            "scaleFactor": .int64(Int64(scale)),
            "fsUsedSize": .int64(245_912_317_952 / Int64(scale)),
            "fsTotalSize": .int64(994_662_584_320 / Int64(scale)),
            "ok": .double(1),
        ]
    }
}

import Foundation

/// insert, update, delete and findAndModify, with unique indexes and validation rules enforced (`DocumentValidation`)
/// and capped collections trimmed. The filters of updates, deletes and findAndModify count as uses of the index they'd
/// use (`IndexUsage`).
extension InMemoryMongoServer {
    func insert(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        guard let values = try fields.array("documents") else {
            throw .failedToParse("BSON field 'insert.documents' is missing but a required field")
        }
        try Self.checkBatchSize(values.count)
        let ordered = try fields.bool("ordered") ?? true
        let bypass = try fields.bool("bypassDocumentValidation") ?? false
        if let existing = collection(database, name), existing.kind == .view {
            return Self.writeReply(count: 0, errors: [Self.writeErrorEntry(0, ServerError.viewNotCollection(namespace))])
        }
        var target: StoredCollection
        if let existing = collection(database, name) {
            target = existing
        } else {
            try Self.validateNamespace(database: database, collection: name)
            target = StoredCollection(kind: .collection, options: [:], documents: [], indexes: [], uuid: Self.uuid(for: namespace))
        }
        let validation = DocumentValidation(collection: target, bypass: bypass)
        var unique = UniqueIndexes(collection: target, namespace: namespace)
        var inserted = 0
        var errors: [BSONDocument] = []
        for (index, value) in values.enumerated() {
            do {
                guard case .document(let document) = value else {
                    throw ServerError.typeMismatch("BSON field 'insert.documents.\(index)' is the wrong type '\(value.type.queryAlias)', expected type 'object'")
                }
                let prepared = try prepareForInsert(document, into: target)
                try validation?.check(prepared, replacing: nil)
                try unique.check(prepared)
                unique.add(prepared)
                target.documents.append(prepared)
                inserted += 1
                counters.insert += 1
            } catch {
                errors.append(Self.writeErrorEntry(index, error))
                if ordered { break }
            }
        }
        Self.enforceCappedLimits(&target)
        storage[database, default: StoredDatabase()].collections[name] = target
        return Self.writeReply(count: inserted, errors: errors)
    }

    func update(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        guard let statements = try fields.array("updates") else {
            throw .failedToParse("BSON field 'update.updates' is missing but a required field")
        }
        try Self.checkBatchSize(statements.count)
        let ordered = try fields.bool("ordered") ?? true
        let bypass = try fields.bool("bypassDocumentValidation") ?? false
        if let existing = collection(database, name), existing.kind == .view {
            var reply = Self.writeReply(count: 0, errors: [Self.writeErrorEntry(0, ServerError.viewNotCollection(namespace))])
            reply = Self.inserting("nModified", .int32(0), before: "ok", in: reply)
            return reply
        }
        var batch = WriteBatch(target: collection(database, name), namespace: namespace)
        let validation = DocumentValidation(collection: batch.target, bypass: bypass)
        var matchedTotal = 0
        var modifiedTotal = 0
        var upserted: [BSONValue] = []
        var errors: [BSONDocument] = []
        var queries: [(filter: BSONDocument, hint: BSONValue?)] = []
        for (index, statement) in statements.enumerated() {
            let started = ContinuousClock.now
            counters.update += 1
            if case .document(let parts) = statement, case .document(let filter)? = parts["q"] { queries.append((filter, parts["hint"])) }
            do {
                let outcome = try performUpdate(statement, batch: &batch, database: database, name: name, validation: validation)
                matchedTotal += outcome.matched
                modifiedTotal += outcome.modified
                if let id = outcome.upsertedID {
                    upserted.append(.document(["index": .integer(index), "_id": id]))
                }
                let counts: BSONDocument = ["nMatched": .integer(outcome.matched), "nModified": .integer(outcome.modified), "nUpserted": .integer(outcome.upsertedID == nil ? 0 : 1)]
                noteProfiledStatement(statement, deleting: false, counts: counts, failure: nil, in: batch.target, database: database, name: name, started: started)
            } catch {
                errors.append(Self.writeErrorEntry(index, error))
                noteProfiledStatement(statement, deleting: false, counts: [:], failure: error, in: batch.target, database: database, name: name, started: started)
                if ordered { break }
            }
        }
        if let target = batch.target { storage[database, default: StoredDatabase()].collections[name] = target }
        for query in queries { recordIndexUse(database: database, collection: name, filter: query.filter, hint: query.hint) }
        var reply: BSONDocument = ["n": .integer(matchedTotal + upserted.count)]
        if !upserted.isEmpty { reply.append("upserted", .array(upserted)) }
        if !errors.isEmpty { reply.append("writeErrors", .array(errors.map(BSONValue.document))) }
        reply.append("nModified", .integer(modifiedTotal))
        reply.append("ok", .double(1))
        return reply
    }

    /// The collection an update or findAndModify works on, with its unique indexes, created by an upsert if needed.
    struct WriteBatch {
        var target: StoredCollection?
        var unique: UniqueIndexes
        let namespace: String

        init(target: StoredCollection?, namespace: String) {
            self.target = target
            self.namespace = namespace
            unique = target.map { UniqueIndexes(collection: $0, namespace: namespace) } ?? UniqueIndexes(indexes: [InMemoryMongoServer.idIndex], namespace: namespace)
        }
    }

    private struct UpdateOutcome {
        var matched = 0
        var modified = 0
        var upsertedID: BSONValue?
    }

    /// One update statement. Documents it changes stay changed even when a later document fails, as on a real
    /// server; the statement's counts are only reported when it succeeds.
    private func performUpdate(
        _ statementValue: BSONValue, batch: inout WriteBatch, database: String, name: String, validation: DocumentValidation?
    ) throws -> UpdateOutcome {
        guard case .document(let statement) = statementValue else {
            throw ServerError.typeMismatch("BSON field 'update.updates' is the wrong type '\(statementValue.type.queryAlias)', expected type 'object'")
        }
        guard case .document(let filter)? = statement["q"] else {
            throw ServerError.location(40414, "BSON field 'update.updates.q' is missing but a required field")
        }
        guard let updateValue = statement["u"] else {
            throw ServerError.location(40414, "BSON field 'update.updates.u' is missing but a required field")
        }
        let multi = statement["multi"]?.isTruthyQueryFlag ?? false
        let upsert = statement["upsert"]?.isTruthyQueryFlag ?? false
        let matcher = try QueryMatcher(filter)
        let applier = try UpdateApplier(update: updateValue, arrayFilters: statement["arrayFilters"]?.arrayValue)
        if multi, applier.isReplacement { throw ServerError.failedToParse("multi update is not supported for replacement-style update") }
        var outcome = UpdateOutcome()
        if let count = batch.target?.documents.count {
            for index in 0..<count {
                guard let document = batch.target?.documents[index] else { break }
                var position: Int?
                guard matcher.matches(document, position: &position) else { continue }
                outcome.matched += 1
                let updated = try applier.apply(to: document, position: position, isInsert: false, now: now, timestamp: makeTimestamp())
                if updated != document {
                    try validation?.check(updated, replacing: document)
                    batch.unique.remove(document)
                    do {
                        try batch.unique.check(updated)
                    } catch {
                        batch.unique.add(document)
                        throw error
                    }
                    batch.unique.add(updated)
                    batch.target?.documents[index] = updated
                    outcome.modified += 1
                }
                if !multi { break }
            }
        }
        if outcome.matched == 0, upsert {
            if batch.target == nil {
                try Self.validateNamespace(database: database, collection: name)
                batch.target = StoredCollection(kind: .collection, options: [:], documents: [], indexes: [], uuid: Self.uuid(for: batch.namespace))
            }
            let seed = try applier.upsertDocument(filter: matcher, now: now, timestamp: makeTimestamp())
            let document = try prepareForInsert(seed, into: batch.target)
            try validation?.check(document, replacing: nil)
            try batch.unique.check(document)
            batch.unique.add(document)
            batch.target?.documents.append(document)
            if var target = batch.target {
                Self.enforceCappedLimits(&target)
                batch.target = target
            }
            outcome.upsertedID = document["_id"]
        }
        return outcome
    }

    func delete(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        guard let statements = try fields.array("deletes") else {
            throw .failedToParse("BSON field 'delete.deletes' is missing but a required field")
        }
        try Self.checkBatchSize(statements.count)
        let ordered = try fields.bool("ordered") ?? true
        var parsed: [(filter: BSONDocument, limit: Int)] = []
        for statement in statements {
            guard case .document(let document) = statement else {
                throw .typeMismatch("BSON field 'delete.deletes' is the wrong type '\(statement.type.queryAlias)', expected type 'object'")
            }
            guard case .document(let filter)? = document["q"] else {
                throw .location(40414, "BSON field 'delete.deletes.q' is missing but a required field")
            }
            guard let limitValue = document["limit"] else {
                throw .location(40414, "BSON field 'delete.deletes.limit' is missing but a required field")
            }
            guard let limit = limitValue.exactInteger, limit == 0 || limit == 1 else {
                throw .failedToParse("The limit field in delete objects must be 0 or 1. Got \(ServerText.value(limitValue))")
            }
            parsed.append((filter, limit))
        }
        if let existing = collection(database, name), existing.kind == .view {
            return Self.writeReply(count: 0, errors: [Self.writeErrorEntry(0, ServerError.viewNotCollection(namespace))])
        }
        var target = collection(database, name)
        var deleted = 0
        var errors: [BSONDocument] = []
        var queries: [BSONDocument] = []
        for (index, statement) in parsed.enumerated() {
            let started = ContinuousClock.now
            let deletedBefore = deleted
            counters.delete += 1
            do {
                let matcher = try QueryMatcher(statement.filter)
                queries.append(statement.filter)
                defer {
                    noteProfiledStatement(statements[index], deleting: true, counts: ["ndeleted": .integer(deleted - deletedBefore)], failure: nil, in: target,
                                          database: database, name: name, started: started)
                }
                guard var documents = target?.documents else { continue }
                if statement.limit == 1 {
                    if let position = documents.firstIndex(where: { matcher.matches($0) }) {
                        documents.remove(at: position)
                        deleted += 1
                    }
                } else {
                    let before = documents.count
                    documents.removeAll { matcher.matches($0) }
                    deleted += before - documents.count
                }
                target?.documents = documents
            } catch {
                errors.append(Self.writeErrorEntry(index, error))
                noteProfiledStatement(statements[index], deleting: true, counts: [:], failure: error, in: target, database: database, name: name, started: started)
                if ordered { break }
            }
        }
        if let target { storage[database]?.collections[name] = target }
        for filter in queries { recordIndexUse(database: database, collection: name, filter: filter) }
        return Self.writeReply(count: deleted, errors: errors)
    }

    func findAndModify(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        let filter = try fields.document("query") ?? [:]
        let sort = try fields.document("sort")
        let remove = try fields.bool("remove") ?? false
        let returnsNew = try fields.bool("new") ?? false
        let projection = try fields.document("fields")
        let upsert = try fields.bool("upsert") ?? false
        let bypass = try fields.bool("bypassDocumentValidation") ?? false
        let update = command["update"]
        if remove, update != nil { throw .failedToParse("Cannot specify both an update and remove=true") }
        if !remove, update == nil { throw .failedToParse("Either an update or remove=true must be specified") }
        if remove, upsert { throw .failedToParse("Cannot specify both upsert=true and remove=true ") }
        if remove, returnsNew {
            throw .failedToParse("Cannot specify both new=true and remove=true; 'remove' always returns the deleted document")
        }
        if let existing = collection(database, name), existing.kind == .view { throw .viewNotCollection(namespace) }
        let matcher = try QueryMatcher(filter)
        let projector = try projection.map { projection throws(ServerError) in try QueryProjection(projection, flavor: .find) }
        // Counted before the collection is read below, so writing it back keeps the count.
        recordIndexUse(database: database, collection: name, filter: filter, sort: sort, hint: command["hint"])
        let validation = DocumentValidation(collection: collection(database, name), bypass: bypass)
        let sortSpecification = try sort.flatMap { sort throws(ServerError) in sort.isEmpty ? nil : try SortSpecification(sort) }
        var matches: [(index: Int, position: Int?)] = []
        for (index, document) in (collection(database, name)?.documents ?? []).enumerated() {
            var position: Int?
            if matcher.matches(document, position: &position) { matches.append((index, position)) }
        }
        let documents = collection(database, name)?.documents ?? []
        if let sortSpecification { matches = sortSpecification.sorted(matches) { documents[$0.index] } }
        func projected(_ document: BSONDocument, position: Int?) throws(ServerError) -> BSONValue {
            guard let projector else { return .document(document) }
            return .document(try projector.apply(to: document, position: position, now: now))
        }

        if remove {
            guard let match = matches.first, var target = collection(database, name) else {
                return ["lastErrorObject": .document(["n": .int32(0)]), "value": .null, "ok": .double(1)]
            }
            let removed = target.documents.remove(at: match.index)
            storage[database]?.collections[name] = target
            counters.delete += 1
            return ["lastErrorObject": .document(["n": .int32(1)]), "value": try projected(removed, position: match.position), "ok": .double(1)]
        }

        let applier = try UpdateApplier(update: update ?? .document([:]), arrayFilters: command["arrayFilters"]?.arrayValue)
        var batch = WriteBatch(target: collection(database, name), namespace: namespace)
        counters.update += 1
        if let match = matches.first, let original = batch.target?.documents[match.index] {
            let updated = try applier.apply(to: original, position: match.position, isInsert: false, now: now, timestamp: makeTimestamp())
            if updated != original {
                do throws(DocumentValidationFailure) {
                    try validation?.check(updated, replacing: original)
                } catch {
                    return Self.validationFailureReply(error)
                }
                batch.unique.remove(original)
                do {
                    try batch.unique.check(updated)
                } catch {
                    return Self.duplicateKeyReply(error)
                }
                batch.target?.documents[match.index] = updated
                if let target = batch.target { storage[database]?.collections[name] = target }
            }
            return [
                "lastErrorObject": .document(["n": .int32(1), "updatedExisting": .bool(true)]),
                "value": try projected(returnsNew ? updated : original, position: match.position),
                "ok": .double(1),
            ]
        }
        guard upsert else {
            return ["lastErrorObject": .document(["n": .int32(0), "updatedExisting": .bool(false)]), "value": .null, "ok": .double(1)]
        }
        if batch.target == nil {
            try Self.validateNamespace(database: database, collection: name)
            batch.target = StoredCollection(kind: .collection, options: [:], documents: [], indexes: [], uuid: Self.uuid(for: namespace))
        }
        let seed = try applier.upsertDocument(filter: matcher, now: now, timestamp: makeTimestamp())
        let document = try prepareForInsert(seed, into: batch.target)
        do throws(DocumentValidationFailure) {
            try validation?.check(document, replacing: nil)
        } catch {
            return Self.validationFailureReply(error)
        }
        do {
            try batch.unique.check(document)
        } catch {
            return Self.duplicateKeyReply(error)
        }
        batch.target?.documents.append(document)
        if let target = batch.target { storage[database, default: StoredDatabase()].collections[name] = target }
        return [
            "lastErrorObject": .document(["n": .int32(1), "updatedExisting": .bool(false), "upserted": document["_id"] ?? .null]),
            "value": returnsNew ? try projected(document, position: nil) : .null,
            "ok": .double(1),
        ]
    }

    // MARK: Helpers

    /// A document ready to store: `_id` first (a new ObjectId when it has none), and checked as a server checks.
    func prepareForInsert(_ document: BSONDocument, into collection: StoredCollection?) throws(ServerError) -> BSONDocument {
        let size = BSONSize.of(document)
        guard size <= Self.maxBSONObjectSize else {
            throw ServerError(code: 10334, codeName: "BSONObjectTooLarge", message: "object to insert too large. size in bytes: \(size), max size: \(Self.maxBSONObjectSize)")
        }
        if collection?.kind == .timeseries, case .document(let timeseries)? = collection?.options["timeseries"],
           case .string(let timeField)? = timeseries["timeField"] {
            guard case .date? = document[timeField] else {
                throw .badValue("'\(timeField)' must be present and contain a valid BSON UTC datetime value")
            }
        }
        guard let id = document["_id"] else {
            return BSONDocument(elements: [BSONElement(key: "_id", value: .objectId(makeObjectId()))] + document.elements)
        }
        switch id {
        case .array, .regex, .undefined:
            throw ServerError(code: 53, codeName: "InvalidIdField", message: "The '_id' value cannot be of type \(id.type.queryAlias)")
        default:
            return UpdateApplier.movingIDToFront(document)
        }
    }

    private static func checkBatchSize(_ count: Int) throws(ServerError) {
        guard count >= 1, count <= maxWriteBatchSize else {
            throw ServerError(code: 16, codeName: "InvalidLength", message: "Write batch sizes must be between 1 and \(maxWriteBatchSize). Got \(count) operations.")
        }
    }

    /// One `writeErrors` entry: `{ index, code, errmsg }`, with `keyPattern` and `keyValue` for a duplicate key.
    static func writeErrorEntry(_ index: Int, _ error: any Error) -> BSONDocument {
        if let failure = error as? DocumentValidationFailure {
            return [
                "index": .integer(index), "code": .int32(121), "errmsg": .string(DocumentValidationFailure.message), "errInfo": .document(failure.errInfo),
            ]
        }
        if let duplicate = error as? UniqueIndexes.Duplicate {
            return [
                "index": .integer(index), "code": .int32(11000), "errmsg": .string(duplicate.error.message),
                "keyPattern": .document(duplicate.keyPattern), "keyValue": .document(duplicate.keyValue),
            ]
        }
        let server = error as? ServerError ?? ServerError(code: 8, codeName: "UnknownError", message: String(describing: error))
        return ["index": .integer(index), "code": .int32(Int32(server.code ?? 8)), "errmsg": .string(server.message)]
    }

    private static func writeReply(count: Int, errors: [BSONDocument]) -> BSONDocument {
        var reply: BSONDocument = ["n": .integer(count)]
        if !errors.isEmpty { reply.append("writeErrors", .array(errors.map(BSONValue.document))) }
        reply.append("ok", .double(1))
        return reply
    }

    private static func inserting(_ key: String, _ value: BSONValue, before existing: String, in document: BSONDocument) -> BSONDocument {
        var elements = document.elements
        let position = elements.firstIndex { $0.key.utf8.elementsEqual(existing.utf8) } ?? elements.endIndex
        elements.insert(BSONElement(key: key, value: value), at: position)
        return BSONDocument(elements: elements)
    }

    /// A findAndModify whose document failed validation fails as a whole, with the failure's `errInfo` beside the error.
    private static func validationFailureReply(_ failure: DocumentValidationFailure) -> BSONDocument {
        var reply = failure.serverError.prefixed("Plan executor error during findAndModify :: caused by :: ").replyDocument
        reply.append("errInfo", .document(failure.errInfo))
        return reply
    }

    /// A findAndModify that hit a duplicate key fails as a whole, with the key's details beside the error.
    private static func duplicateKeyReply(_ error: any Error) -> BSONDocument {
        guard let duplicate = error as? UniqueIndexes.Duplicate else {
            return (error as? ServerError ?? ServerError(code: 8, codeName: "UnknownError", message: String(describing: error))).replyDocument
        }
        var reply = duplicate.error.replyDocument
        reply.append("keyPattern", .document(duplicate.keyPattern))
        reply.append("keyValue", .document(duplicate.keyValue))
        return reply
    }

    /// A capped collection keeps its newest documents within its `max` count and `size` bytes.
    static func enforceCappedLimits(_ collection: inout StoredCollection) {
        guard collection.options["capped"]?.isTruthyQueryFlag == true else { return }
        let maxDocuments = collection.options["max"]?.exactInteger ?? 0
        let maxSize = collection.options["size"]?.exactInteger ?? 0
        var total = collection.documents.reduce(0) { $0 + BSONSize.of($1) }
        var removed = 0
        while removed < collection.documents.count - 1 {
            let remaining = collection.documents.count - removed
            guard (maxDocuments > 0 && remaining > maxDocuments) || (maxSize > 0 && total > maxSize) else { break }
            total -= BSONSize.of(collection.documents[removed])
            removed += 1
        }
        if removed > 0 { collection.documents.removeFirst(removed) }
    }
}

/// The unique indexes of a collection (`_id_` always) with the keys its documents hold, to refuse duplicates as a
/// real server does: values compare as MongoDB compares them (1 and 1.0 are the same key), a missing field is a null
/// key, sparse indexes skip documents without the fields, partial indexes skip documents outside their filter, and a
/// single-field index holds each element of an array.
struct UniqueIndexes {
    struct Duplicate: Error {
        let error: ServerError
        let keyPattern: BSONDocument
        let keyValue: BSONDocument
    }

    private struct Index {
        let name: String
        let keyPattern: BSONDocument
        let paths: [[String]]
        let sparse: Bool
        let partial: QueryMatcher?
        var counts: [BSONEquivalenceKey: Int] = [:]
    }

    private var indexes: [Index]
    private let namespace: String

    /// The given index specifications that are unique (`_id_` counts as unique).
    init(indexes specifications: [BSONDocument], namespace: String) {
        self.namespace = namespace
        indexes = specifications.compactMap { specification in
            let name = specification["name"]?.stringValue ?? ""
            guard name == "_id_" || specification["unique"]?.isTruthyQueryFlag == true,
                  case .document(let key)? = specification["key"] else { return nil }
            var partial: QueryMatcher?
            if case .document(let filter)? = specification["partialFilterExpression"] { partial = try? QueryMatcher(filter) }
            return Index(name: name, keyPattern: key, paths: key.keys.map(DocumentPath.components),
                         sparse: specification["sparse"]?.isTruthyQueryFlag == true, partial: partial)
        }
    }

    /// A collection's unique indexes, filled with its documents' keys.
    init(collection: StoredCollection, namespace: String) {
        let specifications = (collection.kind == .collection ? [InMemoryMongoServer.idIndex] : []) + collection.indexes
        self.init(indexes: specifications, namespace: namespace)
        for document in collection.documents { add(document) }
    }

    func check(_ document: BSONDocument) throws(Duplicate) {
        if let duplicate = duplicate(of: document) { throw duplicate }
    }

    func duplicate(of document: BSONDocument) -> Duplicate? {
        for index in indexes {
            for key in Self.keys(of: document, in: index) where (index.counts[BSONEquivalenceKey(.array(key))] ?? 0) > 0 {
                var keyValue = BSONDocument()
                for (field, value) in zip(index.keyPattern.keys, key) { keyValue.append(field, value) }
                let message = "E11000 duplicate key error collection: \(namespace) index: \(index.name) dup key: \(ServerText.spacedDocument(keyValue))"
                return Duplicate(error: ServerError(code: 11000, codeName: "DuplicateKey", message: message),
                                 keyPattern: index.keyPattern, keyValue: keyValue)
            }
        }
        return nil
    }

    mutating func add(_ document: BSONDocument) {
        for position in indexes.indices {
            for key in Self.keys(of: document, in: indexes[position]) {
                indexes[position].counts[BSONEquivalenceKey(.array(key)), default: 0] += 1
            }
        }
    }

    mutating func remove(_ document: BSONDocument) {
        for position in indexes.indices {
            for key in Self.keys(of: document, in: indexes[position]) {
                let wrapped = BSONEquivalenceKey(.array(key))
                let count = (indexes[position].counts[wrapped] ?? 0) - 1
                indexes[position].counts[wrapped] = count > 0 ? count : nil
            }
        }
    }

    /// The keys a document has in an index: one tuple of values per key (several for an array in a single-field
    /// index), or none when a sparse or partial index skips it.
    private static func keys(of document: BSONDocument, in index: Index) -> [[BSONValue]] {
        if let partial = index.partial, !partial.matches(document) { return [] }
        if index.paths.count == 1 {
            let values = DocumentPath.distinctValues(index.paths[0], in: document)
            if values.isEmpty {
                if index.sparse, DocumentPath.plainValue(index.paths[0], in: document) == nil { return [] }
                return [[.null]]
            }
            var seen: Set<BSONEquivalenceKey> = []
            return values.filter { seen.insert(BSONEquivalenceKey($0)).inserted }.map { [$0] }
        }
        let values = index.paths.map { DocumentPath.plainValue($0, in: document) }
        if index.sparse, values.allSatisfy({ $0 == nil }) { return [] }
        return [values.map { $0 ?? .null }]
    }
}

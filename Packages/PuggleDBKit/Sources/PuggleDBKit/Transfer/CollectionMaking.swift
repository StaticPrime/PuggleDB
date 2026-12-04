import Foundation

/// Making collections, views and indexes from what `listCollections` and `listIndexes` reported elsewhere: a dump's
/// metadata, or another collection being copied.
enum CollectionMaking {
    /// Options `listCollections` may report that `create` refuses: the UUID is the server's own, and the others are
    /// gone from current servers (`autoIndexId: false` is refused outright).
    static let refusedOptions: Set<String> = ["uuid", "recordPreImages", "autoIndexId"]

    /// The server's "BSON field 'create.x' is an unknown field".
    static let unknownFieldCode = 40415

    /// Makes a collection with these options (validator, collation, capped size, time-series settings, clustered
    /// index…). An option this server doesn't know is left out and the collection made without it; the names of
    /// those left out are returned. Any other refusal throws.
    @discardableResult
    static func create(_ namespace: CollectionNamespace, options: BSONDocument, session: any MongoSession) async throws -> [String] {
        var options = BSONDocument(elements: options.elements.filter { !refusedOptions.contains($0.key) })
        var leftOut: [String] = []
        while true {
            do {
                try await session.createCollection(namespace, options: options)
                return leftOut
            } catch let error as DatabaseError where error.serverCode == unknownFieldCode {
                guard let field = unknownField(error), options[field] != nil else { throw error }
                options[field] = nil
                leftOut.append(field)
            }
        }
    }

    /// The option an unknown-field refusal names: "BSON field 'create.flags' is an unknown field."
    private static func unknownField(_ error: DatabaseError) -> String? {
        guard case .server(let refusal) = error, let start = refusal.message.range(of: "BSON field 'create.") else { return nil }
        let rest = refusal.message[start.upperBound...]
        guard let end = rest.firstIndex(of: "'") else { return nil }
        return String(rest[..<end])
    }

    static func leftOutIssue(_ option: String, collection: CollectionNamespace) -> TransferIssue {
        TransferIssue(location: collection.description, message: "The server doesn’t know the option \(TransferText.quoted(option)), so the collection was made without it.")
    }

    // MARK: Views

    /// A view's definition for `create`: what it's on, its pipeline and collation. `renamed` maps collections of the
    /// view's own database that go somewhere else by another name, so the view stays on its own collection's copy; by
    /// the names' scalars, as MongoDB tells `é` and `e` with U+0301 apart.
    static func viewOptions(_ options: BSONDocument, renamed: [ScalarName: String] = [:]) -> BSONDocument {
        var definition: BSONDocument = [:]
        if case .string(let viewOn)? = options["viewOn"] { definition["viewOn"] = .string(renamed[ScalarName(viewOn)] ?? viewOn) }
        definition["pipeline"] = options["pipeline"] ?? .array([])
        if let collation = options["collation"] { definition["collation"] = collation }
        return definition
    }

    /// Whether an existing collection is already this view.
    static func isSameView(_ existing: CollectionInfo, _ definition: BSONDocument) -> Bool {
        guard existing.kind == .view else { return false }
        return existing.options["viewOn"] == definition["viewOn"] && (existing.options["pipeline"] ?? .array([])) == (definition["pipeline"] ?? .array([]))
    }

    // MARK: Indexes

    /// Makes indexes as `listIndexes` gives them, except `_id_` (always there), without their `v` and `ns`. They go in
    /// one command; when the server refuses it, one at a time, so each refusal is its own issue and the rest are
    /// made. An index that's already there as it is counts as made.
    static func createIndexes(_ indexes: [BSONDocument], on namespace: CollectionNamespace, session: any MongoSession) async throws -> [TransferIssue] {
        let specifications = indexes.filter { $0["name"]?.stringValue != "_id_" }.map { index in
            BSONDocument(elements: index.elements.filter { $0.key != "v" && $0.key != "ns" })
        }
        guard !specifications.isEmpty else { return [] }
        do {
            try await session.createIndexes(specifications, on: namespace)
            return []
        } catch let error as DatabaseError where error.serverCode != nil {
            guard specifications.count > 1 else { return [indexIssue(specifications[0], error, on: namespace)] }
        }
        var issues: [TransferIssue] = []
        for specification in specifications {
            do {
                try await session.createIndexes([specification], on: namespace)
            } catch let error as DatabaseError where error.serverCode != nil {
                issues.append(indexIssue(specification, error, on: namespace))
            }
        }
        return issues
    }

    private static func indexIssue(_ index: BSONDocument, _ error: DatabaseError, on namespace: CollectionNamespace) -> TransferIssue {
        let name = index["name"]?.stringValue ?? ShellSyntax.format(index["key"] ?? .null)
        return TransferIssue(location: namespace.description, message: "The index \(TransferText.quoted(name, limit: 80)) wasn’t made: \(error.errorDescription ?? "the server refused it.")")
    }
}

/// The collections of a session's databases, listed once and listed again after a job changes them. Databases are told
/// apart by their names' scalars, as MongoDB tells them apart.
struct CollectionInfoCache {
    private var listed: [ScalarName: [CollectionInfo]] = [:]

    mutating func info(_ namespace: CollectionNamespace, session: any MongoSession) async throws -> CollectionInfo? {
        let database = ScalarName(namespace.database)
        if listed[database] == nil {
            listed[database] = try await session.collections(in: namespace.database)
        }
        return listed[database]?.first { $0.name.utf8.elementsEqual(namespace.collection.utf8) }
    }

    /// The collection's entry, or nil when it isn't there or the user may not list the database (the server then
    /// says what's wrong when the documents are written).
    mutating func infoIfListed(_ namespace: CollectionNamespace, session: any MongoSession) async throws -> CollectionInfo? {
        do {
            return try await info(namespace, session: session)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }

    /// Forgets a database's listing, after a collection in it was made or dropped.
    mutating func forget(_ database: String) {
        listed[ScalarName(database)] = nil
    }
}

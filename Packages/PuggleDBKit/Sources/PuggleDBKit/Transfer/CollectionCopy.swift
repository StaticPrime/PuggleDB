import Foundation

/// What a copy does when its target collection is already there.
public enum ExistingCollectionPolicy: String, Hashable, Sendable, Codable, CaseIterable {
    /// Add the documents. One whose `_id` is already there is skipped, and counted.
    case append
    /// Add the documents, replacing one with the same `_id`.
    case overwrite
    /// Drop the target first (its documents, indexes and options), then copy as if it weren't there.
    case replace
}

/// The documents a copy reads.
public enum CopySource: Hashable, Sendable {
    /// A whole collection or view: with its options and indexes, when the copy asks for them.
    case collection(CollectionNamespace)
    /// A find's results.
    case query(CollectionNamespace, QuerySpec)
    /// An aggregation's results. A pipeline that writes (`$out`, `$merge`) is refused.
    case aggregation(CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions)

    public var namespace: CollectionNamespace {
        switch self {
        case .collection(let namespace), .query(let namespace, _), .aggregation(let namespace, _, _): namespace
        }
    }
}

/// Copies one collection's documents (or a query's results) into another collection, on the same deployment or
/// another one: Paste Collection, Duplicate Collection, and exporting a query's results to a collection.
public struct CollectionCopy: Sendable {
    public var source: CopySource
    public var target: CollectionNamespace
    public var existing: ExistingCollectionPolicy
    /// Make the source's indexes on the target, after its documents (a whole collection only; `_id` always exists).
    public var copiesIndexes: Bool
    /// When the target is made, make it with the source's options: validator, collation, capped size, time-series
    /// settings, clustered index. Without them it's made plain. A view is copied as a view on the same pipeline
    /// either way, and never as documents. (A whole collection only.)
    public var copiesOptions: Bool
    /// Documents read and written per batch.
    public var batchSize: Int

    public init(source: CopySource, target: CollectionNamespace, existing: ExistingCollectionPolicy = .append, copiesIndexes: Bool = true,
                copiesOptions: Bool = true, batchSize: Int = 1000) {
        self.source = source
        self.target = target
        self.existing = existing
        self.copiesIndexes = copiesIndexes
        self.copiesOptions = copiesOptions
        self.batchSize = batchSize
    }

    /// Copies from `source` to `target`, which may be the same session. Throws when it can't go on (the source can't
    /// be read, the target refuses to be made, a read-only target, the connection is lost, a collection copied onto
    /// itself); documents the target refuses are counted in the report, with their issues. Documents are written
    /// past the target's validation rules, since they were valid where they came from. Progress counts the documents
    /// done against the source's count.
    public func run(from source: any MongoSession, to target: any MongoSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        var runner = CopyRunner(source: source, target: target, stop: stop, progress: progress)
        return try await runner.run(self)
    }
}

/// Copies several whole collections (and views) into a database, one after another, each as `CollectionCopy` does:
/// Paste Collections and Paste Database. Views are made after the collections, so a view on a copied collection
/// finds it.
public struct CollectionsCopy: Sendable {
    public var sources: [CollectionNamespace]
    public var targetDatabase: String
    /// A target name other than the source's, by source ("orders" pasted as "orders_copy").
    public var renames: [CollectionNamespace: String]
    public var existing: ExistingCollectionPolicy
    public var copiesIndexes: Bool
    public var copiesOptions: Bool
    public var batchSize: Int

    public init(sources: [CollectionNamespace], targetDatabase: String, renames: [CollectionNamespace: String] = [:],
                existing: ExistingCollectionPolicy = .append, copiesIndexes: Bool = true, copiesOptions: Bool = true, batchSize: Int = 1000) {
        self.sources = sources
        self.targetDatabase = targetDatabase
        self.renames = renames
        self.existing = existing
        self.copiesIndexes = copiesIndexes
        self.copiesOptions = copiesOptions
        self.batchSize = batchSize
    }

    /// The report's `parts` hold each collection's numbers. A collection that can't be copied (the target refuses to
    /// make it) is an issue, and the rest are copied. A view on a collection pasted under another name is made on the
    /// copy. Throws before anything is copied when a collection would be pasted onto itself (into its own database
    /// under its own name) or two would get the same name.
    public func run(from source: any MongoSession, to target: any MongoSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        var runner = CopyRunner(source: source, target: target, stop: stop, progress: progress)
        return try await runner.run(self)
    }
}

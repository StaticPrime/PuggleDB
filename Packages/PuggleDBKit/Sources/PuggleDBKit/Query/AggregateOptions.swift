import Foundation

/// An aggregation's options, beside its pipeline: what the aggregation editor's Options sheet sets, what the shell's
/// `aggregate(pipeline, options)` takes, and what Query Code writes out.
public struct AggregateOptions: Hashable, Sendable {
    /// Lets stages that need more memory than the server allows write temporary files.
    public var allowDiskUse: Bool?
    /// How strings compare and sort (`{ locale: "fr", strength: 2 }`).
    public var collation: BSONDocument?
    /// The index the first stages use: by name, or by key pattern.
    public var hint: QueryHint?
    /// How long the server may spend, in milliseconds: nil uses `CommandBuilder.defaultFindMaxTimeMS`, and 0 means
    /// no limit, as `maxTimeMS: 0` does to MongoDB.
    public var maxTimeMS: Int?
    /// Nil uses `CommandBuilder.defaultComment`.
    public var comment: String?

    public init(
        allowDiskUse: Bool? = nil,
        collation: BSONDocument? = nil,
        hint: QueryHint? = nil,
        maxTimeMS: Int? = nil,
        comment: String? = nil
    ) {
        self.allowDiskUse = allowDiskUse
        self.collation = collation
        self.hint = hint
        self.maxTimeMS = maxTimeMS
        self.comment = comment
    }

    /// Whether every option is left as the server's default.
    public var isDefault: Bool {
        allowDiskUse == nil && collation == nil && hint == nil && maxTimeMS == nil && comment == nil
    }
}

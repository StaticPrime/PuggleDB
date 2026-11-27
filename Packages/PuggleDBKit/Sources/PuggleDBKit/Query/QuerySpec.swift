import Foundation

/// A find query as parsed BSON (the typed text is editor state; this is the model), shared
/// by the query bar now and the query builder later.
public struct QuerySpec: Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public var filter: BSONDocument
    /// Nil returns every field.
    public var projection: BSONDocument?
    /// Ordered: `{ b: 1, a: -1 }` sorts by b first.
    public var sort: BSONDocument?
    /// Documents to skip before the first page.
    public var skip: Int
    /// Nil (or 0 or less, as MongoDB takes it) means no limit. The pages together never go past it.
    public var limit: Int?
    public var hint: QueryHint?
    public var collation: BSONDocument?
    public var allowDiskUse: Bool?
    /// How long the server may spend, in milliseconds: nil uses `CommandBuilder.defaultFindMaxTimeMS`, and 0 means
    /// no limit, as `maxTimeMS: 0` does to MongoDB. A count never takes longer than `CommandBuilder.countMaxTimeMS`.
    public var maxTimeMS: Int?
    /// Nil uses `CommandBuilder.defaultComment`.
    public var comment: String?

    public init(
        filter: BSONDocument = [:],
        projection: BSONDocument? = nil,
        sort: BSONDocument? = nil,
        skip: Int = 0,
        limit: Int? = nil,
        hint: QueryHint? = nil,
        collation: BSONDocument? = nil,
        allowDiskUse: Bool? = nil,
        maxTimeMS: Int? = nil,
        comment: String? = nil
    ) {
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.skip = skip
        self.limit = limit
        self.hint = hint
        self.collation = collation
        self.allowDiskUse = allowDiskUse
        self.maxTimeMS = maxTimeMS
        self.comment = comment
    }
}

/// `hint`: an index by name, or by key pattern.
public enum QueryHint: Hashable, Sendable {
    case indexName(String)
    case keyPattern(BSONDocument)

    public var bsonValue: BSONValue {
        switch self {
        case .indexName(let name): .string(name)
        case .keyPattern(let pattern): .document(pattern)
        }
    }
}

// MARK: Codable

/// BSON is stored as canonical Extended JSON strings, so every type survives,
/// and read back with `ExtendedJSON.parseStoredDocument`, so a `$regex`/`$options` pair of
/// strings in a filter stays a document.
extension QuerySpec: Codable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, filter, projection, sort, skip, limit, hint, collation, allowDiskUse, maxTimeMS, comment
    }

    /// Thrown for a query saved by a newer schema, which this version can't be sure to read.
    public struct NewerSchemaError: Error, Hashable {
        public var schemaVersion: Int
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version <= Self.currentSchemaVersion else { throw NewerSchemaError(schemaVersion: version) }
        func document(_ key: CodingKeys) throws -> BSONDocument? {
            try container.decodeIfPresent(String.self, forKey: key).map { try ExtendedJSON.parseStoredDocument($0) }
        }
        self.init(
            filter: try document(.filter) ?? [:],
            projection: try document(.projection),
            sort: try document(.sort),
            skip: try container.decodeIfPresent(Int.self, forKey: .skip) ?? 0,
            limit: try container.decodeIfPresent(Int.self, forKey: .limit),
            hint: try container.decodeIfPresent(QueryHint.self, forKey: .hint),
            collation: try document(.collation),
            allowDiskUse: try container.decodeIfPresent(Bool.self, forKey: .allowDiskUse),
            maxTimeMS: try container.decodeIfPresent(Int.self, forKey: .maxTimeMS),
            comment: try container.decodeIfPresent(String.self, forKey: .comment)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(ExtendedJSON.canonicalString(filter), forKey: .filter)
        try container.encodeIfPresent(projection.map(ExtendedJSON.canonicalString), forKey: .projection)
        try container.encodeIfPresent(sort.map(ExtendedJSON.canonicalString), forKey: .sort)
        try container.encode(skip, forKey: .skip)
        try container.encodeIfPresent(limit, forKey: .limit)
        try container.encodeIfPresent(hint, forKey: .hint)
        try container.encodeIfPresent(collation.map(ExtendedJSON.canonicalString), forKey: .collation)
        try container.encodeIfPresent(allowDiskUse, forKey: .allowDiskUse)
        try container.encodeIfPresent(maxTimeMS, forKey: .maxTimeMS)
        try container.encodeIfPresent(comment, forKey: .comment)
    }
}

/// Stored as `{"indexName": "…"}` or `{"keyPattern": "<canonical Extended JSON>"}`.
extension QueryHint: Codable {
    private enum CodingKeys: String, CodingKey {
        case indexName, keyPattern
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let name = try container.decodeIfPresent(String.self, forKey: .indexName) {
            self = .indexName(name)
        } else {
            self = .keyPattern(try ExtendedJSON.parseStoredDocument(try container.decode(String.self, forKey: .keyPattern)))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .indexName(let name): try container.encode(name, forKey: .indexName)
        case .keyPattern(let pattern): try container.encode(ExtendedJSON.canonicalString(pattern), forKey: .keyPattern)
        }
    }
}

/// A collection's full name. Two are the same when their names are, scalar by scalar, as MongoDB compares them: `é`
/// and `e` with U+0301 are two collections.
public struct CollectionNamespace: Hashable, Sendable, Codable, CustomStringConvertible {
    public var database: String
    public var collection: String

    public init(database: String, collection: String) {
        self.database = database
        self.collection = collection
    }

    /// Whether the two name one collection, scalar by scalar.
    public static func == (lhs: CollectionNamespace, rhs: CollectionNamespace) -> Bool {
        ScalarName.same(lhs.database, rhs.database) && ScalarName.same(lhs.collection, rhs.collection)
    }

    /// Hashes the names' scalars, as `==` compares them.
    public func hash(into hasher: inout Hasher) {
        ScalarName.hash(database, into: &hasher)
        ScalarName.hash(collection, into: &hasher)
    }

    /// "shop.orders", as the window subtitle shows it.
    public var description: String { database + "." + collection }
}

/// A database in the sidebar.
public struct DatabaseSummary: Hashable, Sendable, Identifiable {
    public var name: String

    public init(name: String) {
        self.name = name
    }

    public var id: String { name }
}

/// A collection or view in the sidebar.
public struct CollectionSummary: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        case collection
        case view
        case timeseries
        /// A type this version doesn't know, shown like a collection.
        case other(String)

        init(serverType: String?) {
            switch serverType {
            case "view": self = .view
            case "timeseries": self = .timeseries
            case "collection", nil: self = .collection
            case let other?: self = .other(other)
            }
        }
    }

    public var name: String
    public var kind: Kind

    public init(name: String, kind: Kind = .collection) {
        self.name = name
        self.kind = kind
    }

    public var id: String { name }

    /// `system.*` collections are never listed.
    public var isSystem: Bool { name.hasPrefix("system.") }
}

/// One page of documents, and how long the server took to return it.
public struct DocumentPage: Hashable, Sendable {
    public var documents: [BSONDocument] {
        didSet { documentsWithAmbiguousText = Self.indexesWithAmbiguousText(documents) }
    }
    /// The skip and limit that produced it, so a stale page can be recognized and dropped.
    public var window: PageWindow
    public var duration: Duration
    /// Indexes into `documents` of those holding text that wasn't valid UTF-8, shown with U+FFFD
    /// (�). They're marked in the results, and editing must never write them back.
    public var documentsWithReplacedText: Set<Int>
    /// Indexes into `documents` of those whose text may not read back as the same document
    /// (`ShellSyntax.hasAmbiguousText(_:)`), such as one holding a literal `{ $oid: "…" }`.
    /// Editing must never write them back from their text. Derived from `documents` when the
    /// page is built (off the main actor, in the client), so every producer marks them.
    public private(set) var documentsWithAmbiguousText: Set<Int>
    /// By index into `documents`, the key paths (within each document) of values nested past
    /// MongoDB's 100 levels (`BSONNesting`), each shown as an empty document in its place
    /// (`BSONDocument.readingForDisplay`). The page shows them instead of failing, but their
    /// text isn't the document: editing must never write them back from it, as with
    /// `documentsWithAmbiguousText`.
    public var truncatedNesting: [Int: [[String]]]

    /// Indexes into `documents` of those with values nested too deeply (`truncatedNesting`).
    public var documentsWithTruncatedNesting: Set<Int> {
        Set(truncatedNesting.filter { !$0.value.isEmpty }.keys)
    }

    public init(
        documents: [BSONDocument],
        window: PageWindow,
        duration: Duration,
        documentsWithReplacedText: Set<Int> = [],
        truncatedNesting: [Int: [[String]]] = [:]
    ) {
        self.documents = documents
        self.window = window
        self.duration = duration
        self.documentsWithReplacedText = documentsWithReplacedText
        self.truncatedNesting = truncatedNesting
        documentsWithAmbiguousText = Self.indexesWithAmbiguousText(documents)
    }

    private static func indexesWithAmbiguousText(_ documents: [BSONDocument]) -> Set<Int> {
        Set(documents.indices.filter { ShellSyntax.hasAmbiguousText(documents[$0]) })
    }
}

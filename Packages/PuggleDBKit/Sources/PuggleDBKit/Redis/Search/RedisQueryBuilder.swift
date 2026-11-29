import Foundation

// MARK: The visual query builder

/// The visual query builder for Redis search: a tree of clauses (one per field, in All and Any groups, each one
/// negatable or optional) that writes an `FT.SEARCH` or `FT.AGGREGATE` query; a vector search (KNN) that the tree
/// filters; the search’s options; and, for aggregations, a pipeline of steps. It always writes a valid command for
/// what it holds (clauses still being filled in are left out, and `problems` says so), with vector blobs and shapes
/// passed as parameters. Its state is Codable, with a version, so it’s stored with saved searches and reopens in the
/// builder; `reading(_:)` turns a hand-written command back into a builder when the builder can show it.
public struct RedisQueryBuilder: Hashable, Sendable, Codable {
    /// The version of the builder’s stored form. Bumped when the form changes in a way older builders can’t read.
    public static let currentVersion = 1

    /// Which command it writes.
    public enum Mode: String, Hashable, Sendable, Codable, CaseIterable {
        /// `FT.SEARCH`: documents.
        case search
        /// `FT.AGGREGATE`: rows from a pipeline of steps.
        case aggregate
    }

    /// The stored form’s version (`currentVersion` when made).
    public var version: Int
    /// The index it searches.
    public var index: String
    /// Whether it writes `FT.SEARCH` or `FT.AGGREGATE`.
    public var mode: Mode
    /// The query’s clauses; an empty tree matches every document (`*`).
    public var root: RedisQueryBuilderGroup
    /// A nearest-neighbor search the clause tree filters (`(…)=>[KNN …]`); nil for none.
    public var vectorSearch: RedisQueryBuilderVectorSearch?
    /// `FT.SEARCH`’s options.
    public var options: RedisQueryBuilderOptions
    /// `FT.AGGREGATE`’s steps, in order.
    public var pipeline: [RedisAggregateStep]
    /// `FT.AGGREGATE`’s options.
    public var aggregateOptions: RedisAggregateOptions

    public init(index: String, mode: Mode = .search, root: RedisQueryBuilderGroup = RedisQueryBuilderGroup(), vectorSearch: RedisQueryBuilderVectorSearch? = nil,
                options: RedisQueryBuilderOptions = RedisQueryBuilderOptions(), pipeline: [RedisAggregateStep] = [],
                aggregateOptions: RedisAggregateOptions = RedisAggregateOptions()) {
        version = Self.currentVersion
        self.index = index
        self.mode = mode
        self.root = root
        self.vectorSearch = vectorSearch
        self.options = options
        self.pipeline = pipeline
        self.aggregateOptions = aggregateOptions
    }

    /// Whether it holds nothing yet: no clauses, no vector search, no steps.
    public var isEmpty: Bool { root.items.isEmpty && vectorSearch == nil && pipeline.isEmpty }

    // MARK: Stored form

    private enum CodingKeys: String, CodingKey {
        case version, index, mode, root, vectorSearch, options, pipeline, aggregateOptions
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        guard version <= Self.currentVersion else { throw RedisQueryBuilderStorageError.newerVersion(version) }
        index = try container.decode(String.self, forKey: .index)
        mode = try container.decodeIfPresent(Mode.self, forKey: .mode) ?? .search
        root = try container.decodeIfPresent(RedisQueryBuilderGroup.self, forKey: .root) ?? RedisQueryBuilderGroup()
        vectorSearch = try container.decodeIfPresent(RedisQueryBuilderVectorSearch.self, forKey: .vectorSearch)
        options = try container.decodeIfPresent(RedisQueryBuilderOptions.self, forKey: .options) ?? RedisQueryBuilderOptions()
        pipeline = try container.decodeIfPresent([RedisAggregateStep].self, forKey: .pipeline) ?? []
        aggregateOptions = try container.decodeIfPresent(RedisAggregateOptions.self, forKey: .aggregateOptions) ?? RedisAggregateOptions()
    }

    /// The builder as JSON, for `RedisSavedSearch.builder`.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// A builder from its JSON (`RedisSavedSearch.builder`). A builder saved by a newer PuggleDB throws
    /// `RedisQueryBuilderStorageError.newerVersion`.
    public static func decode(_ data: Data) throws -> RedisQueryBuilder {
        try JSONDecoder().decode(RedisQueryBuilder.self, from: data)
    }

    /// The builder as a saved search: its index, its command as a line, and its state.
    public func savedSearch() throws -> RedisSavedSearch {
        RedisSavedSearch(index: index, command: line, builder: try encoded())
    }

    /// The builder a saved search holds: its stored state, or, for a search written by hand, its command read back
    /// (`reading(_:fields:)`), which throws when the builder can’t show it.
    public init(savedSearch: RedisSavedSearch, fields: [RedisQueryBuilderField] = []) throws {
        if let data = savedSearch.builder {
            self = try Self.decode(data)
        } else {
            self = try Self.reading(savedSearch.command, fields: fields)
        }
    }
}

/// Why a stored builder couldn’t be opened.
public enum RedisQueryBuilderStorageError: Error, Hashable, Sendable, LocalizedError {
    /// It was saved by a newer PuggleDB, whose builder this one can’t read.
    case newerVersion(Int)

    public var errorDescription: String? {
        switch self {
        case .newerVersion(let version):
            "This search was built with a newer version of PuggleDB (builder version \(version)). Update PuggleDB to open it in the builder, or edit it as text."
        }
    }
}

// MARK: Groups and items

/// A group of clauses: All (every one must match, written with spaces) or Any (at least one, written with `|`). A
/// group can be negated (`-`) or optional (`~`, adds to the score without being required), and weighted.
public struct RedisQueryBuilderGroup: Hashable, Sendable, Codable, Identifiable {
    /// How a group’s items combine.
    public enum Match: String, Hashable, Sendable, Codable, CaseIterable {
        /// Every item must match (an intersection).
        case all
        /// At least one item must match (a union).
        case any
    }

    public var id: UUID
    /// All (an intersection) or Any (a union).
    public var match: Match
    /// The clauses and groups inside, in order.
    public var items: [RedisQueryBuilderItem]
    /// Documents that match it are excluded (`-(…)`).
    public var isNegated: Bool
    /// It adds to the score but isn’t required (`~(…)`).
    public var isOptional: Bool
    /// How much it counts toward the score (`=> { $weight: n }`).
    public var weight: Double?
    /// A switched-off group writes nothing.
    public var isEnabled: Bool

    public init(id: UUID = UUID(), match: Match = .all, items: [RedisQueryBuilderItem] = [], isNegated: Bool = false, isOptional: Bool = false,
                weight: Double? = nil, isEnabled: Bool = true) {
        self.id = id
        self.match = match
        self.items = items
        self.isNegated = isNegated
        self.isOptional = isOptional
        self.weight = weight
        self.isEnabled = isEnabled
    }
}

/// A clause or a group inside a group.
public enum RedisQueryBuilderItem: Hashable, Sendable, Codable, Identifiable {
    /// One condition.
    case clause(RedisQueryBuilderClause)
    /// A group of items.
    case group(RedisQueryBuilderGroup)

    public var id: UUID {
        switch self {
        case .clause(let clause): clause.id
        case .group(let group): group.id
        }
    }

    /// The clause, when it is one.
    public var clause: RedisQueryBuilderClause? {
        if case .clause(let clause) = self { clause } else { nil }
    }

    /// The group, when it is one.
    public var group: RedisQueryBuilderGroup? {
        if case .group(let group) = self { group } else { nil }
    }

    /// Whether it’s switched on.
    public var isEnabled: Bool {
        switch self {
        case .clause(let clause): clause.isEnabled
        case .group(let group): group.isEnabled
        }
    }
}

// MARK: Clauses

/// One condition on a field (or, for text without a field, on every TEXT field), negatable or optional, and
/// weighted.
public struct RedisQueryBuilderClause: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    /// The field’s name as queries use it (its alias); nil for text searched in every TEXT field.
    public var field: String?
    /// What it matches.
    public var condition: RedisQueryBuilderCondition
    /// Documents that match it are excluded (`-`).
    public var isNegated: Bool
    /// It adds to the score but isn’t required (`~`).
    public var isOptional: Bool
    /// How much it counts toward the score (`=> { $weight: n }`); not written on a negated clause.
    public var weight: Double?
    /// A switched-off clause writes nothing.
    public var isEnabled: Bool

    public init(id: UUID = UUID(), field: String?, condition: RedisQueryBuilderCondition, isNegated: Bool = false, isOptional: Bool = false,
                weight: Double? = nil, isEnabled: Bool = true) {
        self.id = id
        self.field = field
        self.condition = condition
        self.isNegated = isNegated
        self.isOptional = isOptional
        self.weight = weight
        self.isEnabled = isEnabled
    }
}

/// What a clause matches, by the kind of field it’s on.
public enum RedisQueryBuilderCondition: Hashable, Sendable, Codable {
    /// TEXT: words, a phrase, a prefix, a suffix, a substring, a fuzzy match or a wildcard pattern.
    case text(RedisQueryBuilderTextMatch)
    /// TAG: one or more values.
    case tag(RedisQueryBuilderTagMatch)
    /// NUMERIC: a range.
    case numeric(RedisQueryBuilderRange)
    /// GEO: within a radius of a point.
    case geo(RedisQueryBuilderGeoRadius)
    /// GEOSHAPE: a relation to a shape written as WKT.
    case geoShape(RedisQueryBuilderGeoShape)
    /// VECTOR: within a distance of a vector (`VECTOR_RANGE`).
    case vectorRange(RedisQueryBuilderVectorRange)
    /// Documents without the field (`ismissing(@f)`); the field needs INDEXMISSING.
    case missing
    /// Documents whose TEXT or TAG field is empty (`@f:""`, `@f:{""}`); the field needs INDEXEMPTY.
    case empty(RedisIndexFieldType)

    /// The field type the condition belongs to; nil for `missing`, which any type can have.
    public var fieldType: RedisIndexFieldType? {
        switch self {
        case .text: .text
        case .tag: .tag
        case .numeric: .numeric
        case .geo: .geo
        case .geoShape: .geoShape
        case .vectorRange: .vector
        case .missing: nil
        case .empty(let type): type
        }
    }
}

/// How a TEXT clause matches.
public struct RedisQueryBuilderTextMatch: Hashable, Sendable, Codable {
    /// How the text matches words.
    public enum Mode: String, Hashable, Sendable, Codable, CaseIterable {
        /// Every word (`nap sunbeam`); words are stemmed unless the search is VERBATIM.
        case words
        /// The exact phrase (`"long walks"`), with SLOP and INORDER from the options.
        case phrase
        /// Words starting with the text (`bis*`).
        case prefix
        /// Words ending with the text (`*cuit`); fast with WITHSUFFIXTRIE.
        case suffix
        /// Words containing the text (`*isc*`); fast with WITHSUFFIXTRIE.
        case contains
        /// Words within a few edits of the text (`%word%`), 1 to 3.
        case fuzzy
        /// Words matching a pattern where `*` is any run of characters and `?` one character (`w'bis?uit'`).
        case wildcard

        /// "Words", "Phrase", "Starts with", "Ends with", "Contains", "Fuzzy", "Pattern".
        public var displayName: String {
            switch self {
            case .words: "Words"
            case .phrase: "Phrase"
            case .prefix: "Starts with"
            case .suffix: "Ends with"
            case .contains: "Contains"
            case .fuzzy: "Fuzzy"
            case .wildcard: "Pattern"
            }
        }
    }

    /// Whether it writes `FT.SEARCH` or `FT.AGGREGATE`.
    public var mode: Mode
    /// The text as typed (escaped when written).
    public var text: String
    /// For fuzzy matches: how many edits are allowed, 1 to 3.
    public var fuzziness: Int

    public init(mode: Mode = .words, text: String = "", fuzziness: Int = 1) {
        self.mode = mode
        self.text = text
        self.fuzziness = fuzziness
    }

    /// The words of `words` mode (the text split at spaces).
    public var words: [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }
}

/// How a TAG clause matches.
public struct RedisQueryBuilderTagMatch: Hashable, Sendable, Codable {
    /// The values, as written (escaped when the query is written).
    public var values: [String]
    /// Every value must be there (`@f:{a} @f:{b}`) rather than any of them (`@f:{a | b}`).
    public var matchesAll: Bool
    /// Each value is a prefix (`@f:{bea*}`).
    public var isPrefix: Bool

    public init(values: [String] = [], matchesAll: Bool = false, isPrefix: Bool = false) {
        self.values = values
        self.matchesAll = matchesAll
        self.isPrefix = isPrefix
    }

    /// The values that aren’t blank.
    public var nonEmptyValues: [String] { values.filter { !$0.isEmpty } }
}

/// A NUMERIC range; a missing end is unbounded (`-inf`, `+inf`).
public struct RedisQueryBuilderRange: Hashable, Sendable, Codable {
    /// The lowest value that matches; nil for no lower bound.
    public var minimum: Double?
    /// The minimum itself doesn’t match (`(3`).
    public var excludesMinimum: Bool
    /// The highest value that matches; nil for no upper bound.
    public var maximum: Double?
    /// The maximum itself doesn’t match (`(5`).
    public var excludesMaximum: Bool

    public init(minimum: Double? = nil, excludesMinimum: Bool = false, maximum: Double? = nil, excludesMaximum: Bool = false) {
        self.minimum = minimum
        self.excludesMinimum = excludesMinimum
        self.maximum = maximum
        self.excludesMaximum = excludesMaximum
    }

    /// Exactly one value.
    public static func equal(to value: Double) -> RedisQueryBuilderRange {
        RedisQueryBuilderRange(minimum: value, maximum: value)
    }
}

/// A GEO clause: within a radius of a point. Incomplete until all three numbers are set.
public struct RedisQueryBuilderGeoRadius: Hashable, Sendable, Codable {
    /// The center’s longitude.
    public var longitude: Double?
    /// The center’s latitude.
    public var latitude: Double?
    /// The distance from the center, in `unit`.
    public var radius: Double?
    /// The radius’s unit.
    public var unit: RedisGeoUnit

    public init(longitude: Double? = nil, latitude: Double? = nil, radius: Double? = nil, unit: RedisGeoUnit = .kilometers) {
        self.longitude = longitude
        self.latitude = latitude
        self.radius = radius
        self.unit = unit
    }
}

/// A GEOSHAPE clause: how documents’ shapes relate to a shape written as WKT (passed as a parameter).
public struct RedisQueryBuilderGeoShape: Hashable, Sendable, Codable {
    /// How documents’ shapes relate to the given shape.
    public enum Relation: String, Hashable, Sendable, Codable, CaseIterable {
        /// The document’s shape is inside the given one.
        case within = "WITHIN"
        /// The document’s shape holds the given one.
        case contains = "CONTAINS"
        /// They overlap.
        case intersects = "INTERSECTS"
        /// They don’t overlap.
        case disjoint = "DISJOINT"
    }

    /// How documents’ shapes relate to the given one.
    public var relation: Relation
    /// The shape as WKT: `POINT(x y)` or `POLYGON((x y, …))`.
    public var wkt: String

    public init(relation: Relation = .within, wkt: String = "") {
        self.relation = relation
        self.wkt = wkt
    }
}

// MARK: Vectors

/// Where a vector for a search comes from.
public enum RedisQueryBuilderVectorSource: Hashable, Sendable, Codable {
    /// Numbers pasted or typed, encoded in the field’s number type.
    case numbers([Double])
    /// A blob of bytes, sent as it is.
    case blob(Data)
    /// Another document’s vector field (`HGET`, or `JSON.GET` of a path), with the bytes fetched for it.
    case key(RedisQueryBuilderVectorKey)
}

/// A vector taken from another document.
public struct RedisQueryBuilderVectorKey: Hashable, Sendable, Codable {
    /// The document’s key.
    public var key: Data
    /// The hash field or JSON path holding its vector.
    public var field: String
    /// The vector’s bytes, as fetched (encoded in the field’s number type); nil until fetched.
    public var bytes: Data?

    public init(key: Data, field: String, bytes: Data? = nil) {
        self.key = key
        self.field = field
        self.bytes = bytes
    }
}

/// A vector to search with, and the type and size its field expects.
public struct RedisQueryBuilderVector: Hashable, Sendable, Codable {
    /// Where the vector comes from.
    public var source: RedisQueryBuilderVectorSource
    /// The field’s number type: pasted numbers are encoded in it.
    public var dataType: RedisIndexVectorType
    /// The field’s dimensions, when known, to check the vector against.
    public var dimensions: Int?

    public init(source: RedisQueryBuilderVectorSource = .numbers([]), dataType: RedisIndexVectorType = .float32, dimensions: Int? = nil) {
        self.source = source
        self.dataType = dataType
        self.dimensions = dimensions
    }

    /// The bytes sent as the vector’s parameter; nil while there’s no vector yet.
    public var bytes: Data? {
        switch source {
        case .numbers(let numbers): numbers.isEmpty ? nil : RedisQueryBuilderVectorEncoding.encode(numbers, as: dataType)
        case .blob(let data): data.isEmpty ? nil : data
        case .key(let reference): reference.bytes.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    /// How many numbers the vector has, as its bytes say.
    public var count: Int? {
        bytes.map { $0.count / dataType.byteCount }
    }
}

/// A nearest-neighbor search (`=>[KNN k @field $vector AS alias]`): the `k` documents closest to a vector, among those
/// the clause tree lets through. Needs DIALECT 2 or later, which the builder writes.
public struct RedisQueryBuilderVectorSearch: Hashable, Sendable, Codable {
    /// The VECTOR field.
    public var field: String
    /// How many neighbors.
    public var k: Int
    /// The vector to search with.
    public var vector: RedisQueryBuilderVector
    /// The name of the distance in results (`AS`); nil leaves the server’s (`__<field>_score`).
    public var scoreAlias: String?
    /// HNSW: how many candidates to consider (`EF_RUNTIME`).
    public var efRuntime: Int?
    /// A switched-off vector search writes nothing.
    public var isEnabled: Bool

    public init(field: String, k: Int = 10, vector: RedisQueryBuilderVector = RedisQueryBuilderVector(), scoreAlias: String? = nil,
                efRuntime: Int? = nil, isEnabled: Bool = true) {
        self.field = field
        self.k = k
        self.vector = vector
        self.scoreAlias = scoreAlias
        self.efRuntime = efRuntime
        self.isEnabled = isEnabled
    }

    /// The name the distance has in results: the alias, else the server’s `__<field>_score`.
    public var scoreName: String { scoreAlias.flatMap { $0.isEmpty ? nil : $0 } ?? "__\(field)_score" }
}

/// A vector range clause (`@f:[VECTOR_RANGE r $vector]`): documents within a distance of a vector.
public struct RedisQueryBuilderVectorRange: Hashable, Sendable, Codable {
    /// The distance from the center, in `unit`.
    public var radius: Double?
    /// The vector to search with.
    public var vector: RedisQueryBuilderVector
    /// The name of the distance in results (`$YIELD_DISTANCE_AS`).
    public var distanceAlias: String?
    /// HNSW and SVS-VAMANA: how far past the radius to look (`$EPSILON`).
    public var epsilon: Double?

    public init(radius: Double? = nil, vector: RedisQueryBuilderVector = RedisQueryBuilderVector(), distanceAlias: String? = nil, epsilon: Double? = nil) {
        self.radius = radius
        self.vector = vector
        self.distanceAlias = distanceAlias
        self.epsilon = epsilon
    }
}

// MARK: Search options

/// A field to return, perhaps under another name (`RETURN … AS`).
public struct RedisQueryBuilderReturnField: Hashable, Sendable, Codable {
    /// A field’s name or a JSON path.
    public var field: String
    /// The name it’s returned as (`AS`).
    public var alias: String?

    public init(field: String, alias: String? = nil) {
        self.field = field
        self.alias = alias
    }
}

/// How results are sorted (`SORTBY field ASC|DESC`).
public struct RedisQueryBuilderSort: Hashable, Sendable, Codable {
    /// A SORTABLE field, or the vector search’s distance.
    public var field: String
    /// Smallest first.
    public var ascending: Bool

    public init(field: String, ascending: Bool = true) {
        self.field = field
        self.ascending = ascending
    }
}

/// Highlighting of matched words (`HIGHLIGHT [FIELDS n …] [TAGS open close]`).
public struct RedisQueryBuilderHighlight: Hashable, Sendable, Codable {
    /// The TEXT fields to highlight in; empty for all.
    public var fields: [String]
    /// The text put before each match (`<b>` when nil).
    public var openTag: String?
    /// The text put after each match (`</b>` when nil).
    public var closeTag: String?

    public init(fields: [String] = [], openTag: String? = nil, closeTag: String? = nil) {
        self.fields = fields
        self.openTag = openTag
        self.closeTag = closeTag
    }
}

/// Fragments around matched words instead of whole fields (`SUMMARIZE [FIELDS n …] [FRAGS n] [LEN n] [SEPARATOR s]`).
public struct RedisQueryBuilderSummarize: Hashable, Sendable, Codable {
    /// The TEXT fields to summarize; empty for all.
    public var fields: [String]
    /// How many fragments.
    public var fragments: Int?
    /// How many words each fragment has.
    public var length: Int?
    /// What goes between fragments.
    public var separator: String?

    public init(fields: [String] = [], fragments: Int? = nil, length: Int? = nil, separator: String? = nil) {
        self.fields = fields
        self.fragments = fragments
        self.length = length
        self.separator = separator
    }
}

/// `FT.SEARCH`’s options.
public struct RedisQueryBuilderOptions: Hashable, Sendable, Codable {
    /// The fields to return; empty returns every field.
    public var returnFields: [RedisQueryBuilderReturnField]
    /// Return keys only (`NOCONTENT`).
    public var noContent: Bool
    /// How results are sorted; nil for by score.
    public var sortBy: RedisQueryBuilderSort?
    /// The first result to return (`LIMIT offset …`).
    public var offset: Int
    /// How many results to return (`LIMIT … num`), 10 by default.
    public var limit: Int
    /// Return each document’s score (`WITHSCORES`).
    public var withScores: Bool
    /// Don’t stem words (`VERBATIM`).
    public var verbatim: Bool
    /// Don’t ignore stop words (`NOSTOPWORDS`).
    public var noStopwords: Bool
    /// Phrase words must be in order (`INORDER`).
    public var inOrder: Bool
    /// How many words may come between a phrase’s words (`SLOP`).
    public var slop: Int?
    /// The language for stemming (`LANGUAGE`).
    public var language: String?
    /// How documents are scored (`SCORER`); see `scorers`.
    public var scorer: String?
    /// Highlighting of matched words; nil for none.
    public var highlight: RedisQueryBuilderHighlight?
    /// Fragments instead of whole fields; nil for whole fields.
    public var summarize: RedisQueryBuilderSummarize?
    /// The time limit in milliseconds (`TIMEOUT`).
    public var timeout: Int?
    /// The query dialect: 2 by default (needed for vectors, shapes, patterns and parameters). Queries that need 2
    /// get it even when this is 1.
    public var dialect: Int

    public init(returnFields: [RedisQueryBuilderReturnField] = [], noContent: Bool = false, sortBy: RedisQueryBuilderSort? = nil, offset: Int = 0,
                limit: Int = 10, withScores: Bool = false, verbatim: Bool = false, noStopwords: Bool = false, inOrder: Bool = false, slop: Int? = nil,
                language: String? = nil, scorer: String? = nil, highlight: RedisQueryBuilderHighlight? = nil, summarize: RedisQueryBuilderSummarize? = nil,
                timeout: Int? = nil, dialect: Int = 2) {
        self.returnFields = returnFields
        self.noContent = noContent
        self.sortBy = sortBy
        self.offset = offset
        self.limit = limit
        self.withScores = withScores
        self.verbatim = verbatim
        self.noStopwords = noStopwords
        self.inOrder = inOrder
        self.slop = slop
        self.language = language
        self.scorer = scorer
        self.highlight = highlight
        self.summarize = summarize
        self.timeout = timeout
        self.dialect = dialect
    }

    /// The scorers `SCORER` takes (BM25STD is the default on Redis 8, TFIDF before).
    public static let scorers = ["BM25STD", "BM25STD.NORM", "BM25STD.TANH", "BM25", "TFIDF", "TFIDF.DOCNORM", "DISMAX", "DOCSCORE", "HAMMING"]

    /// The languages `LANGUAGE` takes for stemming.
    public static let languages = ["arabic", "armenian", "basque", "catalan", "chinese", "danish", "dutch", "english", "finnish", "french", "german",
                                   "greek", "hindi", "hungarian", "indonesian", "irish", "italian", "lithuanian", "nepali", "norwegian", "portuguese",
                                   "romanian", "russian", "serbian", "spanish", "swedish", "tamil", "turkish", "yiddish"]
}

// MARK: Fields

/// A field as the builder offers it: its name, type, and what its options allow (sorting, missing and empty values,
/// a vector’s type and size). Made from `FT.INFO`.
public struct RedisQueryBuilderField: Hashable, Sendable, Codable, Identifiable {
    /// The name queries use (the alias).
    public var name: String
    /// The hash field or JSON path it reads.
    public var identifier: String
    /// The field’s type.
    public var type: RedisIndexFieldType
    /// Whether results can be sorted by it quickly (`SORTABLE`).
    public var isSortable: Bool
    /// Whether `ismissing()` works on it (`INDEXMISSING`).
    public var indexesMissing: Bool
    /// Whether empty values can be found (`INDEXEMPTY`).
    public var indexesEmpty: Bool
    /// Whether a TAG field’s values keep their case (`CASESENSITIVE`).
    public var isCaseSensitive: Bool
    /// A TAG field’s separator (a comma when nil).
    public var separator: String?
    /// A VECTOR field’s options.
    public var vector: RedisIndexVectorOptions?

    public var id: String { name }

    public init(name: String, identifier: String? = nil, type: RedisIndexFieldType, isSortable: Bool = false, indexesMissing: Bool = false,
                indexesEmpty: Bool = false, isCaseSensitive: Bool = false, separator: String? = nil, vector: RedisIndexVectorOptions? = nil) {
        self.name = name
        self.identifier = identifier ?? name
        self.type = type
        self.isSortable = isSortable
        self.indexesMissing = indexesMissing
        self.indexesEmpty = indexesEmpty
        self.isCaseSensitive = isCaseSensitive
        self.separator = separator
        self.vector = vector
    }

    public init(_ field: RedisIndexField) {
        self.init(name: field.name, identifier: field.identifier, type: field.type, isSortable: field.isSortable, indexesMissing: field.indexesMissing,
                  indexesEmpty: field.indexesEmpty, isCaseSensitive: field.isCaseSensitive, separator: field.separator, vector: field.vector)
    }
}

/// The fields of one type, as the palette groups them.
public struct RedisQueryBuilderPaletteSection: Hashable, Sendable, Identifiable {
    /// The field’s type.
    public var type: RedisIndexFieldType
    /// The fields of that type, in the index’s order.
    public var fields: [RedisQueryBuilderField]

    public var id: RedisIndexFieldType { type }

    public init(type: RedisIndexFieldType, fields: [RedisQueryBuilderField]) {
        self.type = type
        self.fields = fields
    }
}

extension RedisQueryBuilder {
    /// The fields of an index, as the builder offers them.
    public static func fields(of info: RedisIndexInfo) -> [RedisQueryBuilderField] {
        info.fields.map(RedisQueryBuilderField.init)
    }

    /// The palette: fields grouped by type, in the order the index list shows type badges (TEXT, TAG, NUMERIC, GEO,
    /// GEOSHAPE, VECTOR), each group in the index’s order.
    public static func palette(for fields: [RedisQueryBuilderField]) -> [RedisQueryBuilderPaletteSection] {
        RedisIndexFieldType.allCases.compactMap { type in
            let matching = fields.filter { $0.type == type }
            return matching.isEmpty ? nil : RedisQueryBuilderPaletteSection(type: type, fields: matching)
        }
    }

    /// A new builder for an index.
    public init(index info: RedisIndexInfo, mode: Mode = .search) {
        self.init(index: info.name, mode: mode)
    }

    /// What results can be sorted by: the SORTABLE fields, then the vector search’s distance when there is one.
    public func sortChoices(fields: [RedisQueryBuilderField]) -> [String] {
        var choices = fields.filter(\.isSortable).map(\.name)
        if let vectorSearch, vectorSearch.isEnabled { choices.append(vectorSearch.scoreName) }
        return choices
    }

    /// The conditions a clause on a field can have: the type’s own, plus missing values when the field indexes them
    /// (INDEXMISSING) and empty values for TEXT and TAG fields that index them (INDEXEMPTY).
    public static func conditionChoices(for field: RedisQueryBuilderField) -> [RedisQueryBuilderCondition] {
        var choices = [defaultCondition(for: field)]
        if field.indexesEmpty && (field.type == .text || field.type == .tag) { choices.append(.empty(field.type)) }
        if field.indexesMissing { choices.append(.missing) }
        return choices
    }
}

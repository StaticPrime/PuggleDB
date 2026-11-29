import Foundation

// MARK: Kinds of data and fields

/// What an index reads: hashes, or JSON documents.
public enum RedisIndexKeyType: String, Hashable, Sendable, Codable, CaseIterable {
    /// Hashes (`ON HASH`).
    case hash = "HASH"
    /// JSON documents (`ON JSON`).
    case json = "JSON"

    /// "Hash" or "JSON".
    public var displayName: String { self == .hash ? "Hash" : "JSON" }

    /// The key type `TYPE` reports for the keys it reads.
    public var keyType: RedisKeyType { self == .hash ? .hash : .json }

    /// The index key type for a key of this type; nil for types an index can’t read.
    public init?(keyType: RedisKeyType) {
        switch keyType {
        case .hash: self = .hash
        case .json: self = .json
        default: return nil
        }
    }
}

/// A field’s type in an index schema.
public enum RedisIndexFieldType: String, Hashable, Sendable, Codable, CaseIterable {
    /// Full-text search: words, phrases, prefixes, fuzzy matches.
    case text = "TEXT"
    /// Exact matches on one or more values (a separator splits them in hashes).
    case tag = "TAG"
    /// Numbers, for ranges and sorting.
    case numeric = "NUMERIC"
    /// A point (`"longitude,latitude"`), for radius searches.
    case geo = "GEO"
    /// A shape or point written as WKT, for within, contains, intersects and disjoint searches.
    case geoShape = "GEOSHAPE"
    /// A vector, for nearest-neighbor (KNN) and range searches.
    case vector = "VECTOR"

    /// "Text", "Tag", "Numeric", "Geo", "Geo Shape", "Vector".
    public var displayName: String {
        switch self {
        case .text: "Text"
        case .tag: "Tag"
        case .numeric: "Numeric"
        case .geo: "Geo"
        case .geoShape: "Geo Shape"
        case .vector: "Vector"
        }
    }

    /// The option words the server reads after a field of this type, without regard to case. A hash field named
    /// like one of them can’t follow a field of this type in `FT.CREATE`: the server would take its name as that
    /// field’s option.
    public var optionKeywords: Set<String> {
        switch self {
        case .text: ["SORTABLE", "UNF", "NOINDEX", "NOSTEM", "WITHSUFFIXTRIE", "INDEXEMPTY", "INDEXMISSING", "WEIGHT", "PHONETIC"]
        case .tag: ["SORTABLE", "UNF", "NOINDEX", "WITHSUFFIXTRIE", "INDEXEMPTY", "INDEXMISSING", "CASESENSITIVE", "SEPARATOR"]
        case .numeric, .geo: ["SORTABLE", "UNF", "NOINDEX", "INDEXMISSING"]
        case .geoShape: ["SORTABLE", "UNF", "NOINDEX", "INDEXMISSING", "FLAT", "SPHERICAL"]
        case .vector: ["INDEXMISSING"]
        }
    }
}

/// The coordinate system of a GEOSHAPE field.
public enum RedisIndexGeoShapeSystem: String, Hashable, Sendable, Codable, CaseIterable {
    /// Longitude and latitude on the globe (the default).
    case spherical = "SPHERICAL"
    /// Plain x and y on a plane.
    case flat = "FLAT"
}

/// How a vector field is indexed.
public enum RedisIndexVectorAlgorithm: String, Hashable, Sendable, Codable, CaseIterable {
    /// Brute force: exact, best for small sets.
    case flat = "FLAT"
    /// A navigable graph: approximate and fast on large sets.
    case hnsw = "HNSW"
    /// A compressed graph (Redis 8.2 and later), for FLOAT16 and FLOAT32 vectors.
    case svsVamana = "SVS-VAMANA"

    /// "Flat", "HNSW", "SVS-VAMANA".
    public var displayName: String {
        switch self {
        case .flat: "Flat"
        case .hnsw: "HNSW"
        case .svsVamana: "SVS-VAMANA"
        }
    }
}

/// The number type of a vector’s elements.
public enum RedisIndexVectorType: String, Hashable, Sendable, Codable, CaseIterable {
    /// Single precision (4 bytes a number), the usual choice.
    case float32 = "FLOAT32"
    /// Double precision (8 bytes a number).
    case float64 = "FLOAT64"
    /// IEEE half precision (search 2.10 and later).
    case float16 = "FLOAT16"
    /// The top half of a FLOAT32 (search 2.10 and later).
    case bfloat16 = "BFLOAT16"
    /// Signed bytes (Redis 8.0 and later).
    case int8 = "INT8"
    /// Unsigned bytes (Redis 8.0 and later).
    case uint8 = "UINT8"

    /// How many bytes each element takes in a vector’s blob.
    public var byteCount: Int {
        switch self {
        case .float32: 4
        case .float64: 8
        case .float16, .bfloat16: 2
        case .int8, .uint8: 1
        }
    }

    /// The oldest search version that has the type.
    public var minimumSearchVersion: RedisVersion {
        switch self {
        case .float32, .float64: RedisVersion(2, 4)
        case .float16, .bfloat16: RedisVersion(2, 10)
        case .int8, .uint8: RedisVersion(8, 0)
        }
    }
}

/// How the distance between two vectors is measured.
public enum RedisIndexDistanceMetric: String, Hashable, Sendable, Codable, CaseIterable {
    /// Euclidean distance.
    case l2 = "L2"
    /// Inner product.
    case innerProduct = "IP"
    /// Cosine distance (1 − cosine similarity).
    case cosine = "COSINE"

    /// "Euclidean (L2)", "Inner product (IP)", "Cosine".
    public var displayName: String {
        switch self {
        case .l2: "Euclidean (L2)"
        case .innerProduct: "Inner product (IP)"
        case .cosine: "Cosine"
        }
    }
}

/// How SVS-VAMANA compresses vectors.
public enum RedisIndexVectorCompression: String, Hashable, Sendable, Codable, CaseIterable {
    /// LVQ, 4 bits a number.
    case lvq4 = "LVQ4"
    /// LVQ, 4 bits plus 4 bits for a second pass.
    case lvq4x4 = "LVQ4x4"
    /// LVQ, 4 bits plus 8 bits for a second pass.
    case lvq4x8 = "LVQ4x8"
    /// LVQ, 8 bits a number.
    case lvq8 = "LVQ8"
    /// LeanVec, which also reduces the dimensions (`REDUCE`).
    case leanVec4x8 = "LeanVec4x8"
    /// LeanVec, 8 bits plus 8 bits for a second pass.
    case leanVec8x8 = "LeanVec8x8"

    /// Whether it’s a LeanVec compression, which takes `REDUCE`.
    public var isLeanVec: Bool { self == .leanVec4x8 || self == .leanVec8x8 }
}

/// The phonetic matching a TEXT field can do, by language.
public enum RedisIndexPhonetic: String, Hashable, Sendable, Codable, CaseIterable {
    /// Double Metaphone for English.
    case english = "dm:en"
    /// Double Metaphone for French.
    case french = "dm:fr"
    /// Double Metaphone for Portuguese.
    case portuguese = "dm:pt"
    /// Double Metaphone for Spanish.
    case spanish = "dm:es"

    /// "English", "French", "Portuguese", "Spanish".
    public var displayName: String {
        switch self {
        case .english: "English"
        case .french: "French"
        case .portuguese: "Portuguese"
        case .spanish: "Spanish"
        }
    }
}

/// A name and value the server reported that has no property of its own here, kept in order so nothing is hidden.
public struct RedisIndexProperty: Hashable, Sendable, Codable {
    /// The property’s name, as the server wrote it.
    public var name: String
    /// Its value, as text.
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

// MARK: Vector options

/// A vector field’s algorithm and parameters. Only the parameters its algorithm takes are written to `FT.CREATE`; nil
/// leaves a parameter at the server’s default.
public struct RedisIndexVectorOptions: Hashable, Sendable, Codable {
    /// How vectors are indexed.
    public var algorithm: RedisIndexVectorAlgorithm
    /// The number type of each element.
    public var dataType: RedisIndexVectorType
    /// How many numbers each vector has. Nil until known: it comes from the data (a blob’s length, a JSON array’s
    /// count) or from the person creating the index, never from a made-up default.
    public var dimensions: Int?
    /// How distance is measured.
    public var distanceMetric: RedisIndexDistanceMetric
    /// FLAT and HNSW: how many vectors to make room for at first.
    public var initialCapacity: Int?
    /// FLAT: how many vectors each block holds.
    public var blockSize: Int?
    /// HNSW: the most edges each node has (`M`).
    public var maxEdges: Int?
    /// HNSW: how many neighbors are considered while building (`EF_CONSTRUCTION`).
    public var efConstruction: Int?
    /// HNSW: how many candidates a search considers (`EF_RUNTIME`).
    public var efRuntime: Int?
    /// HNSW and SVS-VAMANA: how far beyond the radius range searches look (`EPSILON`).
    public var epsilon: Double?
    /// SVS-VAMANA: how vectors are compressed.
    public var compression: RedisIndexVectorCompression?
    /// SVS-VAMANA: the search window while building (`CONSTRUCTION_WINDOW_SIZE`).
    public var constructionWindowSize: Int?
    /// SVS-VAMANA: the most edges each node has (`GRAPH_MAX_DEGREE`).
    public var graphMaxDegree: Int?
    /// SVS-VAMANA: the search window while searching (`SEARCH_WINDOW_SIZE`).
    public var searchWindowSize: Int?
    /// SVS-VAMANA: how many vectors are collected before compression is trained (`TRAINING_THRESHOLD`).
    public var trainingThreshold: Int?
    /// SVS-VAMANA with LeanVec: the reduced number of dimensions (`REDUCE`).
    public var reducedDimensions: Int?
    /// Parameters the server reported (in `FT.INFO`) that have no property here.
    public var otherParameters: [RedisIndexProperty]

    public init(algorithm: RedisIndexVectorAlgorithm = .flat, dataType: RedisIndexVectorType = .float32, dimensions: Int? = nil,
                distanceMetric: RedisIndexDistanceMetric = .cosine, initialCapacity: Int? = nil, blockSize: Int? = nil, maxEdges: Int? = nil,
                efConstruction: Int? = nil, efRuntime: Int? = nil, epsilon: Double? = nil, compression: RedisIndexVectorCompression? = nil,
                constructionWindowSize: Int? = nil, graphMaxDegree: Int? = nil, searchWindowSize: Int? = nil, trainingThreshold: Int? = nil,
                reducedDimensions: Int? = nil, otherParameters: [RedisIndexProperty] = []) {
        self.algorithm = algorithm
        self.dataType = dataType
        self.dimensions = dimensions
        self.distanceMetric = distanceMetric
        self.initialCapacity = initialCapacity
        self.blockSize = blockSize
        self.maxEdges = maxEdges
        self.efConstruction = efConstruction
        self.efRuntime = efRuntime
        self.epsilon = epsilon
        self.compression = compression
        self.constructionWindowSize = constructionWindowSize
        self.graphMaxDegree = graphMaxDegree
        self.searchWindowSize = searchWindowSize
        self.trainingThreshold = trainingThreshold
        self.reducedDimensions = reducedDimensions
        self.otherParameters = otherParameters
    }

    /// The parameters written after the algorithm and their count, as `FT.CREATE` takes them: `TYPE`, `DIM` (when
    /// known) and `DISTANCE_METRIC` first, then whichever of the algorithm’s own parameters are set.
    public var parameters: [String] {
        var result = ["TYPE", dataType.rawValue]
        if let dimensions { result += ["DIM", String(dimensions)] }
        result += ["DISTANCE_METRIC", distanceMetric.rawValue]
        func add(_ name: String, _ value: Int?) { if let value { result += [name, String(value)] } }
        switch algorithm {
        case .flat:
            add("INITIAL_CAP", initialCapacity)
            add("BLOCK_SIZE", blockSize)
        case .hnsw:
            add("INITIAL_CAP", initialCapacity)
            add("M", maxEdges)
            add("EF_CONSTRUCTION", efConstruction)
            add("EF_RUNTIME", efRuntime)
            if let epsilon { result += ["EPSILON", RedisArgument.text(epsilon)] }
        case .svsVamana:
            if let compression { result += ["COMPRESSION", compression.rawValue] }
            add("CONSTRUCTION_WINDOW_SIZE", constructionWindowSize)
            add("GRAPH_MAX_DEGREE", graphMaxDegree)
            add("SEARCH_WINDOW_SIZE", searchWindowSize)
            if let epsilon { result += ["EPSILON", RedisArgument.text(epsilon)] }
            add("TRAINING_THRESHOLD", trainingThreshold)
            if compression?.isLeanVec == true { add("REDUCE", reducedDimensions) }
        }
        return result
    }

    /// How many bytes one vector of this field takes, when its dimensions are known.
    public var blobLength: Int? { dimensions.map { $0 * dataType.byteCount } }
}

// MARK: Fields

/// One field of an index schema: what it reads (a hash field or a JSON path), the name queries use, its type and its
/// options. Options that don’t apply to the type are ignored when the field is written.
public struct RedisIndexField: Hashable, Sendable, Codable, Identifiable {
    /// The hash field’s name, or the JSON path (`$.shelter.city`, `$.tags[*]`).
    public var identifier: String
    /// The name queries use (`AS`), when it isn’t the identifier.
    public var alias: String?
    /// The field’s type.
    public var type: RedisIndexFieldType
    /// Kept for sorting and returned without loading the document (`SORTABLE`).
    public var isSortable: Bool
    /// With SORTABLE: sorted as written, not lowercased or normalized (`UNF`).
    public var isUnnormalized: Bool
    /// Kept for sorting but not searchable (`NOINDEX`).
    public var isNotIndexed: Bool
    /// TEXT and TAG: empty values are indexed and can be searched for (`INDEXEMPTY`).
    public var indexesEmpty: Bool
    /// Documents without the field can be found with `ismissing()` (`INDEXMISSING`).
    public var indexesMissing: Bool
    /// TEXT: how much a match counts toward the score (`WEIGHT`, 1 by default).
    public var weight: Double?
    /// TEXT: words aren’t reduced to their stems (`NOSTEM`).
    public var noStemming: Bool
    /// TEXT: words that sound alike match (`PHONETIC`).
    public var phonetic: RedisIndexPhonetic?
    /// TEXT and TAG: suffix and contains searches are fast (`WITHSUFFIXTRIE`).
    public var withSuffixTrie: Bool
    /// TAG: the character between values in a hash field (`SEPARATOR`, a comma by default). JSON arrays need none.
    public var separator: String?
    /// TAG: values keep their case (`CASESENSITIVE`).
    public var isCaseSensitive: Bool
    /// GEOSHAPE: spherical (the default) or flat coordinates.
    public var geoShapeSystem: RedisIndexGeoShapeSystem?
    /// VECTOR: its algorithm and parameters.
    public var vector: RedisIndexVectorOptions?
    /// Properties the server reported (in `FT.INFO`) that have no property here.
    public var otherProperties: [RedisIndexProperty]

    public init(identifier: String, alias: String? = nil, type: RedisIndexFieldType, isSortable: Bool = false, isUnnormalized: Bool = false,
                isNotIndexed: Bool = false, indexesEmpty: Bool = false, indexesMissing: Bool = false, weight: Double? = nil, noStemming: Bool = false,
                phonetic: RedisIndexPhonetic? = nil, withSuffixTrie: Bool = false, separator: String? = nil, isCaseSensitive: Bool = false,
                geoShapeSystem: RedisIndexGeoShapeSystem? = nil, vector: RedisIndexVectorOptions? = nil, otherProperties: [RedisIndexProperty] = []) {
        self.identifier = identifier
        self.alias = alias
        self.type = type
        self.isSortable = isSortable
        self.isUnnormalized = isUnnormalized
        self.isNotIndexed = isNotIndexed
        self.indexesEmpty = indexesEmpty
        self.indexesMissing = indexesMissing
        self.weight = weight
        self.noStemming = noStemming
        self.phonetic = phonetic
        self.withSuffixTrie = withSuffixTrie
        self.separator = separator
        self.isCaseSensitive = isCaseSensitive
        self.geoShapeSystem = geoShapeSystem
        self.vector = vector
        self.otherProperties = otherProperties
    }

    /// The name queries use: the alias, else the identifier.
    public var name: String {
        if let alias, !alias.isEmpty { return alias }
        return identifier
    }

    public var id: String { name }

    /// Whether it reads a JSON path rather than a hash field.
    public var isJSONPath: Bool { identifier.hasPrefix("$") }

    /// The field as `FT.CREATE` and `FT.ALTER` write it, with its options in the order the server reads them: the
    /// type’s own options, then `INDEXEMPTY` and `INDEXMISSING`, then `SORTABLE` and `UNF`, then `NOINDEX` (the server
    /// stops reading a field’s options once it has read `SORTABLE`).
    public var arguments: [String] {
        var result = [identifier]
        if let alias, !alias.isEmpty, alias != identifier { result += ["AS", alias] }
        result.append(type.rawValue)
        switch type {
        case .text:
            if let weight, weight != 1 { result += ["WEIGHT", RedisArgument.text(weight)] }
            if noStemming { result.append("NOSTEM") }
            if let phonetic { result += ["PHONETIC", phonetic.rawValue] }
            if withSuffixTrie { result.append("WITHSUFFIXTRIE") }
        case .tag:
            if let separator, !separator.isEmpty, separator != "," { result += ["SEPARATOR", separator] }
            if isCaseSensitive { result.append("CASESENSITIVE") }
            if withSuffixTrie { result.append("WITHSUFFIXTRIE") }
        case .geoShape:
            if let geoShapeSystem { result.append(geoShapeSystem.rawValue) }
        case .vector:
            let options = vector ?? RedisIndexVectorOptions()
            let parameters = options.parameters
            result += [options.algorithm.rawValue, String(parameters.count)] + parameters
        case .numeric, .geo:
            break
        }
        if type == .text || type == .tag, indexesEmpty { result.append("INDEXEMPTY") }
        if indexesMissing { result.append("INDEXMISSING") }
        if type != .vector {
            if isSortable {
                result.append("SORTABLE")
                if isUnnormalized { result.append("UNF") }
            }
            if isNotIndexed { result.append("NOINDEX") }
        }
        return result
    }

    /// What’s wrong with the field, if anything: missing names, options that can’t go together, vector parameters
    /// its algorithm doesn’t take, and types or options the server’s search version doesn’t have yet.
    public func problems(keyType: RedisIndexKeyType, searchVersion: RedisVersion? = nil) -> [RedisIndexProblem] {
        var problems: [RedisIndexProblem] = []
        let label = name.isEmpty ? "A field" : "The field “\(name)”"
        func error(_ message: String) { problems.append(RedisIndexProblem(severity: .error, field: name, message: message)) }
        func warning(_ message: String) { problems.append(RedisIndexProblem(severity: .warning, field: name, message: message)) }
        func needs(_ version: RedisVersion, _ what: String) {
            if let searchVersion, searchVersion < version {
                error("Search \(version.major).\(version.minor) or later is needed for \(what); this server has \(searchVersion).")
            }
        }
        if identifier.trimmingCharacters(in: .whitespaces).isEmpty {
            error(keyType == .json ? "Enter the JSON path the field reads, such as $.name." : "Enter the hash field the field reads.")
        }
        if keyType == .json, !identifier.isEmpty, !identifier.hasPrefix("$") {
            warning("\(label) reads “\(identifier)”, which isn’t a JSONPath; JSON fields usually start with $. (such as $.\(identifier)).")
        }
        if keyType == .hash, identifier.hasPrefix("$") {
            warning("\(label) reads “\(identifier)”, which looks like a JSON path, but the index reads hashes.")
        }
        if isNotIndexed && indexesMissing { error("\(label) can’t be both not indexed (NOINDEX) and indexed when missing (INDEXMISSING).") }
        if isNotIndexed && !isSortable && type != .vector { warning("\(label) isn’t indexed (NOINDEX) or sortable, so it does nothing.") }
        if isUnnormalized && !isSortable { warning("UNF only matters for a sortable field; \(name) isn’t sortable.") }
        if indexesEmpty && type != .text && type != .tag { warning("Only TEXT and TAG fields can index empty values; INDEXEMPTY is left out for \(name).") }
        if indexesEmpty || indexesMissing { needs(RedisVersion(2, 10), "indexing empty or missing values") }
        if withSuffixTrie { needs(RedisVersion(2, 6), "WITHSUFFIXTRIE") }
        switch type {
        case .text:
            if let weight, weight <= 0 || !weight.isFinite { error("\(label)’s weight must be more than 0.") }
        case .tag:
            if let separator, separator.count > 1 { error("\(label)’s separator must be one character.") }
            if keyType == .json, let separator, !separator.isEmpty, separator != "," {
                warning("JSON fields read arrays of tags (such as $.tags[*]); a separator only applies to text holding several tags.")
            }
        case .geoShape:
            needs(RedisVersion(2, 8), "GEOSHAPE fields")
        case .vector:
            guard let vector else {
                error("Choose \(name)’s vector algorithm, type, dimensions and distance metric.")
                break
            }
            if let dimensions = vector.dimensions {
                if dimensions < 1 || dimensions > 32768 { error("\(label)’s dimensions must be between 1 and 32,768.") }
            } else {
                error("Enter how many dimensions \(name)’s vectors have.")
            }
            needs(vector.dataType.minimumSearchVersion, "\(vector.dataType.rawValue) vectors")
            if vector.algorithm == .svsVamana {
                needs(RedisVersion(8, 2), "SVS-VAMANA")
                if vector.dataType != .float16 && vector.dataType != .float32 {
                    error("SVS-VAMANA vectors must be FLOAT16 or FLOAT32.")
                }
                if vector.reducedDimensions != nil && vector.compression?.isLeanVec != true {
                    warning("REDUCE only applies with LeanVec compression; it’s left out.")
                }
                if let reduced = vector.reducedDimensions, let dimensions = vector.dimensions, reduced >= dimensions {
                    error("The reduced dimensions must be fewer than the vector’s \(dimensions).")
                }
            }
            if vector.algorithm != .flat && vector.blockSize != nil { warning("BLOCK_SIZE only applies to FLAT; it’s left out.") }
            if vector.algorithm != .hnsw && (vector.maxEdges != nil || vector.efConstruction != nil || vector.efRuntime != nil) {
                warning("M, EF_CONSTRUCTION and EF_RUNTIME only apply to HNSW; they’re left out.")
            }
            if vector.algorithm == .flat && vector.epsilon != nil { warning("EPSILON only applies to HNSW and SVS-VAMANA; it’s left out.") }
            if vector.algorithm == .svsVamana && vector.initialCapacity != nil { warning("INITIAL_CAP doesn’t apply to SVS-VAMANA; it’s left out.") }
            for (value, label) in [(vector.initialCapacity, "INITIAL_CAP"), (vector.blockSize, "BLOCK_SIZE"), (vector.maxEdges, "M"),
                                   (vector.efConstruction, "EF_CONSTRUCTION"), (vector.efRuntime, "EF_RUNTIME"),
                                   (vector.constructionWindowSize, "CONSTRUCTION_WINDOW_SIZE"), (vector.graphMaxDegree, "GRAPH_MAX_DEGREE"),
                                   (vector.searchWindowSize, "SEARCH_WINDOW_SIZE"), (vector.trainingThreshold, "TRAINING_THRESHOLD")] {
                if let value, value < 1 { error("\(label) must be at least 1.") }
            }
            if let epsilon = vector.epsilon, epsilon <= 0 { error("EPSILON must be more than 0.") }
            if isSortable || isNotIndexed { warning("Vector fields can’t be sortable or unindexed; those options are left out.") }
        case .numeric, .geo:
            break
        }
        return problems
    }
}

/// Something wrong with an index definition, found before it’s sent.
public struct RedisIndexProblem: Hashable, Sendable {
    /// How much a problem matters.
    public enum Severity: String, Hashable, Sendable {
        /// The server would refuse it: creating is disabled until it’s fixed.
        case error
        /// It works, but probably not as meant.
        case warning
    }

    /// Whether it stops the index from being created.
    public var severity: Severity
    /// The field it’s about (its name), nil for the index as a whole.
    public var field: String?
    /// What’s wrong, as a sentence with advice.
    public var message: String

    public init(severity: Severity, field: String? = nil, message: String) {
        self.severity = severity
        self.field = field
        self.message = message
    }
}

// MARK: The index definition (FT.CREATE)

/// Everything `FT.CREATE` takes: the index’s name, what keys it reads and how, and its fields. It writes the command
/// and a readable preview, says what’s wrong before anything is sent, and orders the fields so the server can’t
/// mistake a hash field named like an option (`weight`, `sortable`) for an option of the field before it.
public struct RedisIndexDefinition: Hashable, Sendable, Codable {
    /// The index’s name.
    public var name: String
    /// What it reads: hashes (the default) or JSON documents (`ON`).
    public var keyType: RedisIndexKeyType
    /// The key-name prefixes it reads (`PREFIX`); empty reads every key of its type.
    public var prefixes: [String]
    /// An expression a key must match to be indexed (`FILTER`, such as `@age>0`).
    public var filter: String?
    /// The default language for stemming and stop words (`LANGUAGE`, English by default).
    public var language: String?
    /// The field that holds each document’s language (`LANGUAGE_FIELD`).
    public var languageField: String?
    /// The default document score, 0 to 1 (`SCORE`, 1 by default).
    public var score: Double?
    /// The field that holds each document’s score (`SCORE_FIELD`).
    public var scoreField: String?
    /// The field that holds each document’s payload (`PAYLOAD_FIELD`, deprecated).
    public var payloadField: String?
    /// Allows more than 32 TEXT fields (`MAXTEXTFIELDS`).
    public var maxTextFields: Bool
    /// The index drops itself after this many idle seconds (`TEMPORARY`).
    public var temporarySeconds: Double?
    /// Term offsets aren’t kept, so exact phrases and highlighting can’t be used (`NOOFFSETS`).
    public var noOffsets: Bool
    /// Highlighting can’t be used, which saves memory (`NOHL`).
    public var noHighlights: Bool
    /// Which fields matched isn’t kept, so searches can’t be limited to fields (`NOFIELDS`).
    public var noFields: Bool
    /// Term frequencies aren’t kept, so scores ignore them (`NOFREQS`).
    public var noFrequencies: Bool
    /// The stop words, ignored in text: nil keeps the default list, an empty list has none (`STOPWORDS 0`).
    public var stopwords: [String]?
    /// Keys that already exist aren’t indexed, only new and changed ones (`SKIPINITIALSCAN`).
    public var skipInitialScan: Bool
    /// Keeps a list of every document so `*` searches stay fast under heavy updates (`INDEXALL ENABLE`; Redis 8.0 and
    /// later); nil leaves it unsaid.
    public var indexesAll: Bool?
    /// The schema’s fields, in the order given.
    public var fields: [RedisIndexField]

    public init(name: String, keyType: RedisIndexKeyType = .hash, prefixes: [String] = [], filter: String? = nil, language: String? = nil,
                languageField: String? = nil, score: Double? = nil, scoreField: String? = nil, payloadField: String? = nil, maxTextFields: Bool = false,
                temporarySeconds: Double? = nil, noOffsets: Bool = false, noHighlights: Bool = false, noFields: Bool = false, noFrequencies: Bool = false,
                stopwords: [String]? = nil, skipInitialScan: Bool = false, indexesAll: Bool? = nil, fields: [RedisIndexField] = []) {
        self.name = name
        self.keyType = keyType
        self.prefixes = prefixes
        self.filter = filter
        self.language = language
        self.languageField = languageField
        self.score = score
        self.scoreField = scoreField
        self.payloadField = payloadField
        self.maxTextFields = maxTextFields
        self.temporarySeconds = temporarySeconds
        self.noOffsets = noOffsets
        self.noHighlights = noHighlights
        self.noFields = noFields
        self.noFrequencies = noFrequencies
        self.stopwords = stopwords
        self.skipInitialScan = skipInitialScan
        self.indexesAll = indexesAll
        self.fields = fields
    }

    /// The field with this name (alias or identifier).
    public func field(named name: String) -> RedisIndexField? {
        fields.first { $0.name == name } ?? fields.first { $0.identifier == name }
    }

    /// The options before `SCHEMA`, one group per option with its values (`["PREFIX", "1", "dog:"]`).
    var optionGroups: [[String]] {
        var groups = [["ON", keyType.rawValue]]
        let prefixes = self.prefixes.filter { !$0.isEmpty }
        if !prefixes.isEmpty { groups.append(["PREFIX", String(prefixes.count)] + prefixes) }
        if let filter, !filter.trimmingCharacters(in: .whitespaces).isEmpty { groups.append(["FILTER", filter]) }
        if let language, !language.isEmpty { groups.append(["LANGUAGE", language]) }
        if let languageField, !languageField.isEmpty { groups.append(["LANGUAGE_FIELD", languageField]) }
        if let score { groups.append(["SCORE", RedisArgument.text(score)]) }
        if let scoreField, !scoreField.isEmpty { groups.append(["SCORE_FIELD", scoreField]) }
        if let payloadField, !payloadField.isEmpty { groups.append(["PAYLOAD_FIELD", payloadField]) }
        if maxTextFields { groups.append(["MAXTEXTFIELDS"]) }
        if let temporarySeconds { groups.append(["TEMPORARY", RedisArgument.text(temporarySeconds)]) }
        if noOffsets { groups.append(["NOOFFSETS"]) }
        if noHighlights { groups.append(["NOHL"]) }
        if noFields { groups.append(["NOFIELDS"]) }
        if noFrequencies { groups.append(["NOFREQS"]) }
        if let stopwords { groups.append(["STOPWORDS", String(stopwords.count)] + stopwords) }
        if skipInitialScan { groups.append(["SKIPINITIALSCAN"]) }
        if let indexesAll { groups.append(["INDEXALL", indexesAll ? "ENABLE" : "DISABLE"]) }
        return groups
    }

    /// The fields in the order they’re written: as given, except that a hash field named like an option word of the
    /// field before it is moved where nothing can misread it. Names no order can save are in `unresolved`.
    public var schemaOrder: (fields: [RedisIndexField], unresolved: [String]) {
        RedisIndexFieldOrdering.order(fields)
    }

    /// `FT.CREATE name ON … SCHEMA …`.
    public var command: RedisCommand {
        var arguments: [String] = [name]
        arguments += optionGroups.flatMap { $0 }
        arguments.append("SCHEMA")
        arguments += schemaOrder.fields.flatMap(\.arguments)
        return RedisCommand("FT.CREATE", arguments: arguments.map { RedisArgument($0) })
    }

    /// The command on several lines, as people read it: each option on a line, then `SCHEMA`, then one field per
    /// line, with a vector’s parameters in pairs on lines of their own. Every line after the first is indented, so
    /// the preview reads back as one command where indented lines continue the one before.
    public var preview: String {
        func line(_ arguments: [String]) -> String { arguments.map { RedisCommandLine.quote(Data($0.utf8)) }.joined(separator: " ") }
        var lines = [line(["FT.CREATE", name])]
        lines += optionGroups.map { "  " + line($0) }
        lines.append("  SCHEMA")
        for field in schemaOrder.fields {
            let arguments = field.arguments
            guard field.type == .vector, let typeIndex = arguments.firstIndex(of: "VECTOR"), typeIndex + 2 < arguments.count,
                  let count = Int(arguments[typeIndex + 2]) else {
                lines.append("    " + line(arguments))
                continue
            }
            lines.append("    " + line(Array(arguments[...(typeIndex + 2)])))
            let parameters = Array(arguments[(typeIndex + 3)..<min(typeIndex + 3 + count, arguments.count)])
            var position = 0
            while position < parameters.count {
                lines.append("      " + line(Array(parameters[position..<min(position + 2, parameters.count)])))
                position += 2
            }
            let rest = Array(arguments[min(typeIndex + 3 + count, arguments.count)...])
            if !rest.isEmpty { lines.append("      " + line(rest)) }
        }
        return lines.joined(separator: "\n")
    }

    /// What’s wrong before it’s sent: a missing name or field, duplicate field names, an option no order can keep
    /// from being misread, and each field’s own problems (for the server’s search version, when known).
    public func problems(searchVersion: RedisVersion? = nil) -> [RedisIndexProblem] {
        var problems: [RedisIndexProblem] = []
        if name.isEmpty {
            problems.append(RedisIndexProblem(severity: .warning, message: "The index has no name. Redis allows it, but it’s hard to refer to; give it one."))
        }
        if fields.isEmpty {
            problems.append(RedisIndexProblem(severity: .error, message: "Add at least one field to index."))
        }
        var seen: Set<String> = []
        for field in fields where !field.name.isEmpty {
            if !seen.insert(field.name).inserted {
                problems.append(RedisIndexProblem(severity: .error, field: field.name,
                                                  message: "Two fields are named “\(field.name)”. Give one of them another name with AS."))
            }
        }
        for name in schemaOrder.unresolved {
            problems.append(RedisIndexProblem(severity: .error, field: name,
                                              message: "The hash field “\(name)” is named like an option, and no order of the fields keeps the server from reading it as one. Rename the field in the data."))
        }
        if let score, score < 0 || score > 1 {
            problems.append(RedisIndexProblem(severity: .error, message: "The default score must be between 0 and 1."))
        }
        if let temporarySeconds, temporarySeconds <= 0 {
            problems.append(RedisIndexProblem(severity: .error, message: "A temporary index needs a number of seconds more than 0."))
        }
        if !maxTextFields, fields.filter({ $0.type == .text }).count > 32 {
            problems.append(RedisIndexProblem(severity: .error, message: "More than 32 TEXT fields need MAXTEXTFIELDS."))
        }
        if let indexesAll, indexesAll, let searchVersion, searchVersion < RedisVersion(8) {
            problems.append(RedisIndexProblem(severity: .error, message: "INDEXALL needs Redis 8.0 or later."))
        }
        for field in fields {
            problems += field.problems(keyType: keyType, searchVersion: searchVersion)
        }
        return problems
    }

    /// Whether nothing stops it from being created.
    public func canCreate(searchVersion: RedisVersion? = nil) -> Bool {
        !problems(searchVersion: searchVersion).contains { $0.severity == .error }
    }

    /// `FT.ALTER name [SKIPINITIALSCAN] SCHEMA ADD …` for fields added to an existing index, ordered as `FT.CREATE`
    /// orders them (the server reads the new fields on their own, after `ADD`).
    public static func alterCommand(index: String, adding fields: [RedisIndexField], skipInitialScan: Bool = false) -> RedisCommand {
        let ordered = RedisIndexFieldOrdering.order(fields).fields
        var arguments = [index]
        if skipInitialScan { arguments.append("SKIPINITIALSCAN") }
        arguments += ["SCHEMA", "ADD"] + ordered.flatMap(\.arguments)
        return RedisCommand("FT.ALTER", arguments: arguments.map { RedisArgument($0) })
    }

    /// `FT.DROPINDEX name`, with `DD` to delete the documents too.
    public static func dropCommand(index: String, deletingDocuments: Bool) -> RedisCommand {
        deletingDocuments ? RedisCommand("FT.DROPINDEX", RedisArgument(index), "DD") : RedisCommand("FT.DROPINDEX", RedisArgument(index))
    }
}

// MARK: Field order

/// Orders schema fields so no hash field’s name is read as an option of the field written before it.
enum RedisIndexFieldOrdering {
    /// Whether `field` may be written right after a field of type `previous` (or first, when `previous` is nil).
    static func canFollow(_ field: RedisIndexField, _ previous: RedisIndexFieldType?) -> Bool {
        guard let previous, !field.isJSONPath else { return true }
        return !previous.optionKeywords.contains(field.identifier.uppercased())
    }

    /// The fields in the given order wherever that’s safe; each field that would be misread moves to the nearest
    /// place where neither it nor the field after it can be.
    static func order(_ fields: [RedisIndexField]) -> (fields: [RedisIndexField], unresolved: [String]) {
        var list = fields
        var unresolved: [String] = []
        var attempts = 0
        func previousType(_ index: Int) -> RedisIndexFieldType? { index == 0 ? nil : list[index - 1].type }
        func fits(_ field: RedisIndexField, at index: Int, in list: [RedisIndexField]) -> Bool {
            let previous: RedisIndexFieldType? = index == 0 ? nil : list[index - 1].type
            guard canFollow(field, previous) else { return false }
            if index < list.count { return canFollow(list[index], field.type) }
            return true
        }
        while attempts < fields.count * fields.count + 1 {
            attempts += 1
            guard let bad = list.indices.first(where: { !canFollow(list[$0], previousType($0)) && !unresolved.contains(list[$0].identifier) }) else { break }
            let field = list.remove(at: bad)
            if let target = (0...list.count).first(where: { fits(field, at: $0, in: list) }) {
                list.insert(field, at: target)
            } else {
                list.insert(field, at: bad)
                unresolved.append(field.identifier)
            }
        }
        return (list, unresolved)
    }
}

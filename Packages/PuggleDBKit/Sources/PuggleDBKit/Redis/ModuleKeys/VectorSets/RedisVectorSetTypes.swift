import Foundation

// MARK: Vectors

/// How a vector set stores its vectors.
public enum RedisVectorSetQuantization: String, Hashable, Sendable, CaseIterable {
    /// 32-bit floats, unchanged (`NOQUANT`; `VINFO` says `f32`).
    case none = "f32"
    /// 8-bit integers, the default (`Q8`; `VINFO` says `int8`).
    case int8
    /// One bit per dimension (`BIN`; `VINFO` says `bin`).
    case binary = "bin"

    /// The `VADD` option.
    public var option: String {
        switch self {
        case .none: "NOQUANT"
        case .int8: "Q8"
        case .binary: "BIN"
        }
    }

    /// Reads `VINFO`’s name for it, or a `VADD` option.
    public init?(name: String) {
        switch name.lowercased() {
        case "f32", "noquant", "fp32": self = .none
        case "int8", "q8": self = .int8
        case "bin", "binary": self = .binary
        default: return nil
        }
    }
}

/// A vector, as numbers (`VALUES`) or as 32-bit floats in little-endian bytes (`FP32`).
public enum RedisVectorSetVector: Hashable, Sendable {
    /// Numbers (`VALUES`).
    case values([Double])
    /// 32-bit floats in little-endian bytes (`FP32`).
    case fp32(Data)

    /// How many dimensions it has.
    public var dimension: Int {
        switch self {
        case .values(let values): values.count
        case .fp32(let data): data.count / 4
        }
    }

    /// Its numbers (an FP32 blob read as little-endian 32-bit floats).
    public var values: [Double] {
        switch self {
        case .values(let values):
            return values
        case .fp32(let data):
            let bytes = Array(data)
            return stride(from: 0, to: bytes.count - bytes.count % 4, by: 4).map { index in
                let bits = UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
                return Double(Float(bitPattern: bits))
            }
        }
    }

    /// Reads a vector as a person types it: numbers separated by commas, spaces or both, in square brackets or not
    /// (`[0.1, 0.2, 0.3]`); or 32-bit floats written as escaped bytes, four per number (`\x00\x00\x80?`, where printable
    /// characters stand for themselves).
    public init(parsing text: String) throws(RedisVectorSetError) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("\\x") {
            var bytes: [UInt8] = []
            let scalars = Array(trimmed.unicodeScalars)
            var index = 0
            while index < scalars.count {
                let scalar = scalars[index]
                var hex = ""
                if scalar == "\\", index + 3 < scalars.count, scalars[index + 1] == "x" {
                    hex.unicodeScalars.append(scalars[index + 2])
                    hex.unicodeScalars.append(scalars[index + 3])
                }
                if hex.unicodeScalars.count == 2, hex.unicodeScalars.allSatisfy(\.properties.isASCIIHexDigit), let byte = UInt8(hex, radix: 16) {
                    bytes.append(byte)
                    index += 4
                } else if scalar == "\\", index + 1 < scalars.count, scalars[index + 1] == "\\" {
                    bytes.append(0x5C)
                    index += 2
                } else if scalar.isASCII {
                    bytes.append(UInt8(scalar.value))
                    index += 1
                } else {
                    throw .invalidVector("An FP32 vector can only hold \\xHH escapes and plain ASCII characters.")
                }
            }
            guard !bytes.isEmpty, bytes.count.isMultiple(of: 4) else {
                throw .invalidVector("An FP32 vector needs four bytes for each number, and it has \(bytes.count).")
            }
            self = .fp32(Data(bytes))
            return
        }
        var body = Substring(trimmed)
        if body.hasPrefix("["), body.hasSuffix("]") { body = body.dropFirst().dropLast() }
        let parts = body.split { $0 == "," || $0.isWhitespace }
        guard !parts.isEmpty else { throw .invalidVector("Enter the vector’s numbers, separated by commas or spaces.") }
        var values: [Double] = []
        for part in parts {
            guard let value = Double(part), value.isFinite else { throw .invalidVector("“\(part)” isn’t a number.") }
            values.append(value)
        }
        self = .values(values)
    }

    /// Why it can’t be sent, or nil: it must have numbers, all finite, and an FP32 blob four bytes for each.
    public var problem: RedisVectorSetError? {
        switch self {
        case .values(let values):
            if values.isEmpty { return .invalidVector("A vector needs at least one number.") }
            if values.contains(where: { !$0.isFinite }) { return .invalidVector("A vector’s numbers must be finite.") }
        case .fp32(let data):
            if data.isEmpty || !data.count.isMultiple(of: 4) {
                return .invalidVector("An FP32 vector needs four bytes for each number, and it has \(data.count).")
            }
        }
        return nil
    }

    /// `VALUES n v1 … vn`, or `FP32 blob`.
    var arguments: [RedisArgument] {
        switch self {
        case .values(let values): ["VALUES", RedisArgument(values.count)] + values.map { RedisArgument($0) }
        case .fp32(let data): ["FP32", RedisArgument(data)]
        }
    }
}

/// A vector as stored (`VEMB … RAW`): before it’s scaled back to the numbers that were added.
public struct RedisVectorSetRawVector: Hashable, Sendable {
    /// `f32`, `int8` or `bin`.
    public var quantization: String
    /// The stored bytes.
    public var data: Data
    /// The vector’s length (L2 norm) before it was normalized.
    public var norm: Double
    /// For `int8`, the range the integers were scaled from.
    public var range: Double?

    /// A raw vector from its parts.
    public init(quantization: String, data: Data, norm: Double, range: Double? = nil) {
        self.quantization = quantization
        self.data = data
        self.norm = norm
        self.range = range
    }
}

// MARK: Sets and elements

/// What `VINFO` says about a vector set.
public struct RedisVectorSetInfo: Hashable, Sendable {
    /// As `VINFO` names it (`int8`), and as a case when PuggleDB knows it.
    public var quantizationName: String
    /// The quantization as a case; nil for one PuggleDB doesn’t know.
    public var quantization: RedisVectorSetQuantization?
    /// The stored vectors’ dimension.
    public var dimension: Int
    /// The dimension vectors are added with when they’re projected down (`REDUCE`); nil or 0 when they aren’t.
    public var projectionInputDimension: Int?
    /// How many elements it has.
    public var size: Int
    /// The highest level of its HNSW graph.
    public var maxLevel: Int?
    /// Links per node in its HNSW graph (`M`).
    public var hnswM: Int?
    /// How many elements have attributes.
    public var attributesCount: Int?
    /// The set’s ID on the server (`vset-uid`).
    public var uid: Int64?
    /// The largest node ID in its graph.
    public var maxNodeUID: Int64?
    /// Every field the server sent, in its order.
    public var fields: [RedisPair]

    /// Information from its parts.
    public init(quantizationName: String, dimension: Int, projectionInputDimension: Int? = nil, size: Int = 0, maxLevel: Int? = nil, hnswM: Int? = nil,
                attributesCount: Int? = nil, uid: Int64? = nil, maxNodeUID: Int64? = nil, fields: [RedisPair] = []) {
        self.quantizationName = quantizationName
        quantization = RedisVectorSetQuantization(name: quantizationName)
        self.dimension = dimension
        self.projectionInputDimension = projectionInputDimension
        self.size = size
        self.maxLevel = maxLevel
        self.hnswM = hnswM
        self.attributesCount = attributesCount
        self.uid = uid
        self.maxNodeUID = maxNodeUID
        self.fields = fields
    }
}

/// An element of a vector set: its name (bytes) and its attributes (usually JSON), when it has any.
public struct RedisVectorSetElement: Hashable, Sendable, Identifiable {
    /// The element’s name.
    public var name: Data
    /// Its attributes, usually a JSON object; nil when it has none (or they weren’t read).
    public var attributes: Data?

    /// The name, which identifies the element in lists.
    public var id: Data { name }

    /// An element from its name and attributes.
    public init(name: Data, attributes: Data? = nil) {
        self.name = name
        self.attributes = attributes
    }

    /// The attributes as text.
    public var attributesText: String? { attributes.map { String(decoding: $0, as: UTF8.self) } }

    /// The attributes read as JSON; nil when there are none or they aren’t JSON (filters can’t see them then).
    public var attributesJSON: RedisJSONDocumentValue? { attributes.flatMap { try? RedisJSONDocumentValue(parsing: $0) } }
}

/// One page of a set’s elements.
public struct RedisVectorSetPage: Hashable, Sendable {
    /// The page’s elements, in byte order (or at random, for a sample).
    public var elements: [RedisVectorSetElement]
    /// Where the next page starts (after this element); nil when this page wasn’t full, or for a sample.
    public var nextCursor: Data?
    /// Whether these are random elements rather than a page in order: servers without `VRANGE` only have
    /// `VRANDMEMBER`.
    public var isSample: Bool

    /// A page from its parts.
    public init(elements: [RedisVectorSetElement], nextCursor: Data?, isSample: Bool) {
        self.elements = elements
        self.nextCursor = nextCursor
        self.isSample = isSample
    }
}

// MARK: Similarity

/// A similarity search (`VSIM`).
public struct RedisVectorSetQuery: Hashable, Sendable {
    /// What to find elements similar to.
    public enum Target: Hashable, Sendable {
        /// An element of the set (`ELE`).
        case element(Data)
        /// A vector (`VALUES` or `FP32`).
        case vector(RedisVectorSetVector)
    }

    /// The most results there can be.
    public static let maximumCount = 1000
    /// The longest filter expression.
    public static let maximumFilterLength = 2048

    /// What to find elements similar to.
    public var target: Target
    /// How many results, from 1 to 1,000.
    public var count: Int
    /// `WITHSCORES`: each result’s similarity, from 0 to 1.
    public var withScores: Bool
    /// Each result’s attributes (`WITHATTRIBS` on Redis 8.0.3 and later; asked for separately before).
    public var withAttributes: Bool
    /// `FILTER`: an expression over attributes (`.year > 2000 and .genre == "jazz"`), at most 2,048 characters.
    public var filter: String?
    /// `EF`: how many candidates to explore; more is slower and more accurate.
    public var explorationFactor: Int?
    /// `FILTER-EF`: how many candidates to examine for the filter.
    public var filterExplorationFactor: Int?
    /// `TRUTH`: compare every element rather than searching the graph (slow, exact).
    public var exact: Bool
    /// `NOTHREAD`: run in the server’s main thread.
    public var noThread: Bool

    /// A search: by default the 10 most similar elements, with their scores.
    public init(target: Target, count: Int = 10, withScores: Bool = true, withAttributes: Bool = false, filter: String? = nil,
                explorationFactor: Int? = nil, filterExplorationFactor: Int? = nil, exact: Bool = false, noThread: Bool = false) {
        self.target = target
        self.count = count
        self.withScores = withScores
        self.withAttributes = withAttributes
        self.filter = filter
        self.explorationFactor = explorationFactor
        self.filterExplorationFactor = filterExplorationFactor
        self.exact = exact
        self.noThread = noThread
    }
}

/// A result of a similarity search, most similar first.
public struct RedisVectorSetMatch: Hashable, Sendable, Identifiable {
    /// The element’s name.
    public var element: Data
    /// The similarity, from 0 to 1, when asked for.
    public var score: Double?
    /// The element’s attributes, when asked for and it has any.
    public var attributes: Data?

    /// The element’s name, which identifies the result in lists.
    public var id: Data { element }

    /// A result from its parts.
    public init(element: Data, score: Double? = nil, attributes: Data? = nil) {
        self.element = element
        self.score = score
        self.attributes = attributes
    }
}

// MARK: Adding and removing

/// An element to add: its name, vector and attributes (usually JSON).
public struct RedisVectorSetNewElement: Hashable, Sendable {
    /// The element’s name.
    public var name: Data
    /// Its vector.
    public var vector: RedisVectorSetVector
    /// Its attributes, usually a JSON object; nil for none.
    public var attributes: String?

    /// An element to add from its parts.
    public init(name: Data, vector: RedisVectorSetVector, attributes: String? = nil) {
        self.name = name
        self.vector = vector
        self.attributes = attributes
    }
}

/// How `VADD` adds.
public struct RedisVectorSetAddOptions: Hashable, Sendable {
    /// `REDUCE`: project vectors down to this many dimensions (only when the set is made).
    public var reduceTo: Int?
    /// `CAS`: find the new element’s neighbours in a background thread.
    public var checkAndSet: Bool
    /// How vectors are stored (only when the set is made; later elements must match).
    public var quantization: RedisVectorSetQuantization?
    /// `EF`: how many candidates to explore when linking the element.
    public var explorationFactor: Int?
    /// `M`: links per node (only when the set is made).
    public var maxLinks: Int?

    /// Options: by default, none (the server’s defaults, or an existing set’s own).
    public init(reduceTo: Int? = nil, checkAndSet: Bool = false, quantization: RedisVectorSetQuantization? = nil, explorationFactor: Int? = nil,
                maxLinks: Int? = nil) {
        self.reduceTo = reduceTo
        self.checkAndSet = checkAndSet
        self.quantization = quantization
        self.explorationFactor = explorationFactor
        self.maxLinks = maxLinks
    }
}

/// What removing elements did.
public struct RedisVectorSetRemoval: Hashable, Sendable {
    /// How many of the elements were in the set.
    public var removed: Int
    /// Whether the key is gone: Redis deletes a vector set when its last element goes.
    public var keyDeleted: Bool

    /// What removing did, from its parts.
    public init(removed: Int, keyDeleted: Bool) {
        self.removed = removed
        self.keyDeleted = keyDeleted
    }
}

/// What making a vector set did.
public struct RedisVectorSetCreation: Hashable, Sendable {
    /// How many elements were added.
    public var added: Int
    /// Why the time to live couldn’t be set, when it couldn’t: the key was made without one.
    public var expiryError: RedisError?

    /// What making the set did, from its parts.
    public init(added: Int, expiryError: RedisError? = nil) {
        self.added = added
        self.expiryError = expiryError
    }
}

// MARK: Errors

/// Why a vector set call couldn’t go ahead.
public enum RedisVectorSetError: Error, Hashable, Sendable, LocalizedError {
    /// The server has no vector sets (they came in Redis 8.0).
    case unavailable
    /// A vector that can’t be sent.
    case invalidVector(String)
    /// Vectors of different dimensions.
    case dimensionMismatch(expected: Int, found: Int)
    /// A search that can’t be sent: a count outside 1 to 1,000, a filter too long…
    case invalidQuery(String)
    /// The key exists already, so it can’t be made.
    case keyExists(RedisKey)
    /// Making a set needs at least one element.
    case noElements
    /// The time to live isn’t one Redis takes.
    case invalidTTL(String)

    /// The reason as a sentence, with advice where there is some.
    public var errorDescription: String? {
        switch self {
        case .unavailable: "This server doesn’t have vector sets. They need Redis 8.0 or later."
        case .invalidVector(let reason): reason
        case .dimensionMismatch(let expected, let found): "The vector has \(found) dimensions, and the set’s have \(expected)."
        case .invalidQuery(let reason): reason
        case .keyExists(let key): "The key “\(key.text)” exists already. Choose another name."
        case .noElements: "A vector set needs at least one element."
        case .invalidTTL(let reason): reason
        }
    }
}

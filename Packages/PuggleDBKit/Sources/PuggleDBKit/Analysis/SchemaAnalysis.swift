import Foundation

/// Which documents a schema analysis reads.
public struct SchemaAnalysisOptions: Hashable, Sendable {
    public enum Sample: Hashable, Sendable {
        /// A random sample (`$sample`) of this many documents.
        case random(Int)
        /// The first or last documents in natural order. The last are read newest first.
        case first(Int)
        case last(Int)
        case all
    }

    public var sample: Sample
    /// Only documents matching this query.
    public var filter: BSONDocument
    /// Arrays are described by what's in them as a whole, without a field for each index ("tags", not "tags.0").
    public var omitsArrayElements: Bool

    public init(sample: Sample = .random(1000), filter: BSONDocument = [:], omitsArrayElements: Bool = true) {
        self.sample = sample
        self.filter = filter
        self.omitsArrayElements = omitsArrayElements
    }
}

/// What the values of one type, at one field, look like.
///
/// Which statistics are filled in depends on the type: top values and the distinct count for every type but documents
/// and arrays; the rest only for the types they're named for, and empty or nil otherwise.
public struct ValueStatistics: Hashable, Sendable {
    /// One bar of a histogram: values from `lower` (inclusive) to `upper` (exclusive, inclusive for the last).
    public struct Bucket: Hashable, Sendable {
        public var lower: Double
        public var upper: Double
        public var count: Int

        public init(lower: Double, upper: Double, count: Int) {
            self.lower = lower
            self.upper = upper
            self.count = count
        }
    }

    /// The most common values, most common first (at most 10), with how many times each was seen. Values seen as
    /// often keep the order they were first seen in.
    public var topValues: [(value: BSONValue, count: Int)]
    /// How many different values, up to the first 10,000 kept for counting (`distinctIsCapped` past that). Once the
    /// limit is reached, values not kept yet aren't counted, so `topValues` is then counted among the kept ones. Long
    /// values have a budget of their own: past 16 MB of them at one field and type, no more are kept either.
    public var distinctCount: Int
    public var distinctIsCapped: Bool
    /// Numbers (each numeric type on its own): the smallest, largest and average, and a histogram of about 10 buckets
    /// whose edges are round numbers (1, 2 or 5 times a power of ten apart; whole numbers for integers). NaN and the
    /// infinities are left out of them. Past 100,000 values, the histogram's counts are estimated from a random
    /// 100,000 of them; the minimum, maximum and average are always exact.
    public var minimum: Double?
    public var maximum: Double?
    public var average: Double?
    public var histogram: [Bucket]
    /// Strings: the shortest, longest and average length, in characters.
    public var minimumLength: Int?
    public var maximumLength: Int?
    public var averageLength: Double?
    /// Dates and ObjectIds (their time): the earliest and latest, and how many fall in each hour of the day (24),
    /// each weekday (7, Sunday first), each month (12) and each year, all in UTC, as the app shows dates.
    public var earliest: Date?
    public var latest: Date?
    public var byHour: [Int]
    public var byWeekday: [Int]
    public var byMonth: [Int]
    /// Oldest first.
    public var byYear: [(year: Int, count: Int)]
    /// Booleans.
    public var trueCount: Int
    public var falseCount: Int
    /// Arrays: the fewest, most and average items.
    public var minimumItems: Int?
    public var maximumItems: Int?
    public var averageItems: Double?

    public init() {
        topValues = []
        distinctCount = 0
        distinctIsCapped = false
        histogram = []
        byHour = []
        byWeekday = []
        byMonth = []
        byYear = []
        trueCount = 0
        falseCount = 0
    }

    public static func == (lhs: ValueStatistics, rhs: ValueStatistics) -> Bool {
        lhs.topValues.map(\.value) == rhs.topValues.map(\.value) && lhs.topValues.map(\.count) == rhs.topValues.map(\.count)
            && lhs.distinctCount == rhs.distinctCount && lhs.distinctIsCapped == rhs.distinctIsCapped
            && lhs.minimum == rhs.minimum && lhs.maximum == rhs.maximum && lhs.average == rhs.average && lhs.histogram == rhs.histogram
            && lhs.minimumLength == rhs.minimumLength && lhs.maximumLength == rhs.maximumLength && lhs.averageLength == rhs.averageLength
            && lhs.earliest == rhs.earliest && lhs.latest == rhs.latest
            && lhs.byHour == rhs.byHour && lhs.byWeekday == rhs.byWeekday && lhs.byMonth == rhs.byMonth
            && lhs.byYear.map(\.year) == rhs.byYear.map(\.year) && lhs.byYear.map(\.count) == rhs.byYear.map(\.count)
            && lhs.trueCount == rhs.trueCount && lhs.falseCount == rhs.falseCount
            && lhs.minimumItems == rhs.minimumItems && lhs.maximumItems == rhs.maximumItems && lhs.averageItems == rhs.averageItems
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(distinctCount)
        hasher.combine(topValues.count)
        hasher.combine(minimum)
        hasher.combine(maximum)
        hasher.combine(histogram)
        hasher.combine(earliest)
        hasher.combine(trueCount)
        hasher.combine(falseCount)
    }
}

/// One type a field had, how often, and what its values look like.
public struct TypeSummary: Hashable, Sendable, Identifiable {
    public var type: BSONType
    /// Values of this type seen at the field. Inside arrays every item counts, so this can be more than the field's
    /// `count` of documents.
    public var count: Int
    /// `count` over the field's values of every type.
    public var probability: Double
    public var statistics: ValueStatistics

    public init(type: BSONType, count: Int, probability: Double, statistics: ValueStatistics) {
        self.type = type
        self.count = count
        self.probability = probability
        self.statistics = statistics
    }

    public var id: BSONType { type }
}

/// A field of the analyzed documents, with its types and, for embedded documents (and arrays of them), its fields.
///
/// Arrays: a field that holds arrays has the type Array, whose statistics count items, and a child named "[]"
/// ("tags.[]") that describes every item of every array: their types and values, and for items that are documents,
/// their fields as its own children ("items.[].price"). When the analysis keeps array elements (`omitsArrayElements`
/// false), each position is a child of the array's field too, after "[]": "tags.0", "tags.1", … A document key and an
/// array position of the same name ("0") are one field, as a query's dotted path reaches both.
public struct FieldSummary: Hashable, Sendable, Identifiable {
    /// "address.city"; an array's items are "tags.[]", and with array elements kept, its positions "tags.0".
    public var path: String
    /// The last part: "city".
    public var name: String
    /// Documents of the sample that have the field. Inside arrays a document counts once, however many of its items
    /// have the field.
    public var count: Int
    /// `count` over the documents analyzed: how often the field is there at all.
    public var probability: Double
    /// How many of the documents holding the field (the analyzed documents, or the embedded documents of the field
    /// above) have it as a key. The same as `count` outside arrays; inside them each item counts, so
    /// "items.[].price" in 150 of 200 items is 150 here, where `count` counts documents. 0 for "[]" and array
    /// positions, which aren't keys.
    public var occurrences: Int
    /// Most common first.
    public var types: [TypeSummary]
    /// In the order first seen.
    public var children: [FieldSummary]

    public init(path: String, name: String, count: Int, probability: Double, types: [TypeSummary], children: [FieldSummary], occurrences: Int? = nil) {
        self.path = path
        self.name = name
        self.count = count
        self.probability = probability
        self.occurrences = occurrences ?? count
        self.types = types
        self.children = children
    }

    public var id: String { path }
    public var hasMixedTypes: Bool { types.filter { $0.type != .null }.count > 1 }

    /// The query for documents that have the field (or with `present` false, that don't).
    ///
    /// A query names a field inside arrays without the "[]" marker, as MongoDB reaches into arrays by itself:
    /// "items.[].price" is `{ "items.price": { $exists: true } }`. A path ending in "[]" stands for an array's items,
    /// so it asks for a first item: "tags.[]" is `{ "tags.0": { $exists: true } }`.
    public func filter(present: Bool) -> BSONDocument {
        let query = SchemaQueryPath(path)
        let field = query.endsInItems ? query.dotted + ".0" : query.dotted
        return [field: .document(["$exists": .bool(present)])]
    }

    /// The query for documents whose field holds a value of `type`. As MongoDB matches `$type`, an array holding a value
    /// of the type matches too; for a path ending in "[]", the items themselves are asked for, with `$elemMatch`.
    public func filter(type: BSONType) -> BSONDocument {
        let query = SchemaQueryPath(path)
        let condition: BSONDocument = ["$type": .string(type.queryAlias)]
        if query.endsInItems { return [query.dotted: .document(["$elemMatch": .document(condition)])] }
        return [query.dotted: .document(condition)]
    }
}

/// A collection's schema, as a sample of its documents shows it: every field, how often it's there, its types and
/// their values.
public struct SchemaAnalysis: Hashable, Sendable {
    public var namespace: CollectionNamespace
    public var options: SchemaAnalysisOptions
    /// Documents read.
    public var documentCount: Int
    public var duration: Duration
    /// Top-level fields, in the order first seen.
    public var fields: [FieldSummary]
    /// The analysis was stopped before it read the whole sample; it describes what was read.
    public var wasStopped: Bool

    public init(namespace: CollectionNamespace, options: SchemaAnalysisOptions, documentCount: Int, duration: Duration, fields: [FieldSummary],
                wasStopped: Bool = false) {
        self.namespace = namespace
        self.options = options
        self.documentCount = documentCount
        self.duration = duration
        self.fields = fields
        self.wasStopped = wasStopped
    }

    /// Reads the sample through cursors and describes it. Progress counts documents; `stop` ends it early, with what
    /// was read so far.
    ///
    /// A random sample is `$sample` (after a `$match` for the filter); the first and last documents are a find sorted
    /// by `$natural`, ascending or descending, with a limit; all of them, a find through a cursor. Documents arrive
    /// `batchSize` at a time, and each batch is described as it comes, so memory doesn't grow with the sample.
    public static func run(_ namespace: CollectionNamespace, options: SchemaAnalysisOptions, session: any MongoSession,
                           stop: TransferStopSignal = TransferStopSignal(), batchSize: Int = 1000,
                           progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> SchemaAnalysis {
        try await SchemaSampling(namespace: namespace, options: options, batchSize: batchSize).run(session: session, stop: stop, progress: progress)
    }

    /// Describes documents already at hand. The options' sample and filter don't apply here: every document given is
    /// described.
    public static func describe(_ documents: [BSONDocument], namespace: CollectionNamespace, options: SchemaAnalysisOptions = SchemaAnalysisOptions()) -> SchemaAnalysis {
        let clock = ContinuousClock()
        let start = clock.now
        var describer = SchemaDescriber(omitsArrayElements: options.omitsArrayElements)
        for document in documents { describer.add(document) }
        let fields = describer.fields()
        return SchemaAnalysis(namespace: namespace, options: options, documentCount: describer.documentCount, duration: start.duration(to: clock.now), fields: fields)
    }

    /// The analysis as a CSV document: one row per field and type, with its probability and statistics.
    ///
    /// Columns: the path; the type; the documents with the field and their share of those analyzed; the values of the
    /// type and their share of the field's values; then the type's statistics: distinct values, top values (each in
    /// compact relaxed Extended JSON, with its count), the minimum, maximum and average of numbers, string lengths,
    /// the earliest and latest dates (ISO 8601, UTC), true and false counts, and array items. Shares are fractions
    /// rounded to four places. A statistic a type doesn't have is an empty cell.
    public func csv() -> String {
        SchemaTable.csv(self)
    }

    /// A `$jsonSchema` validator matching what was found: every document analyzed passes it.
    ///
    /// Each field's `bsonType` names every type it had, most common first (one alias alone when there's one). An
    /// embedded document's fields nest under `properties`, with `required` naming those every one of its documents
    /// had; an array's items are described by `items`, from the field's "[]". At the top, `required` names the fields
    /// every document had. Nothing else is restricted: fields not seen are allowed.
    public func jsonSchema() -> BSONDocument {
        SchemaTable.jsonSchema(self)
    }

    /// Every field, depth first.
    public var allFields: [FieldSummary] {
        func walk(_ fields: [FieldSummary]) -> [FieldSummary] { fields.flatMap { [$0] + walk($0.children) } }
        return walk(fields)
    }
}

/// A field's path as a query names it: without the "[]" markers of array items.
struct SchemaQueryPath {
    /// "items.price" for "items.[].price".
    var dotted: String
    /// The path ends at an array's items ("tags.[]").
    var endsInItems: Bool

    init(_ path: String) {
        let parts = FieldPath(dotted: path).keys
        let kept = parts.filter { $0 != SchemaDescriber.itemsName }
        endsInItems = parts.count > 1 && parts.last == SchemaDescriber.itemsName && !kept.isEmpty
        // A path of markers alone is a field named "[]" at the top: it's asked for by its name.
        dotted = kept.isEmpty ? path : kept.joined(separator: ".")
    }
}

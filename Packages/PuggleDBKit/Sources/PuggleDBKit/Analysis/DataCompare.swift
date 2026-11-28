import Foundation

/// How two collections are compared.
public struct CompareOptions: Hashable, Sendable {
    /// The fields that pair a source document with a target one: `_id` by default. Plain fields, not ones inside
    /// arrays: documents are paired by the values at these paths.
    public var matchFields: [String]
    /// Int32 1, Int64 1, Double 1.0 and Decimal128 1 count as the same.
    public var numbersAsEqual: Bool
    /// Fields left out of the comparison (paths; `_id` when matching on other fields, say). A path leaves out the
    /// fields inside it too, and inside arrays the field of every item ("items.price").
    public var ignoredFields: [String]
    /// Only documents matching this query, on both sides.
    public var filter: BSONDocument
    /// Documents read per batch from each side.
    public var batchSize: Int

    public init(matchFields: [String] = ["_id"], numbersAsEqual: Bool = false, ignoredFields: [String] = [], filter: BSONDocument = [:], batchSize: Int = 1000) {
        self.matchFields = matchFields
        self.numbersAsEqual = numbersAsEqual
        self.ignoredFields = ignoredFields
        self.filter = filter
        self.batchSize = batchSize
    }
}

/// One field that differs between a source document and its target.
public struct FieldDifference: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        /// Only the source has it.
        case onlyInSource
        case onlyInTarget
        /// Both have it, with different values (or types).
        case changed
    }

    /// "address.city", "tags.2".
    public var path: String
    public var kind: Kind
    public var source: BSONValue?
    public var target: BSONValue?

    public init(path: String, kind: Kind, source: BSONValue?, target: BSONValue?) {
        self.path = path
        self.kind = kind
        self.source = source
        self.target = target
    }

    public var id: String { path }
}

/// A document that isn't the same on both sides.
public struct DocumentDifference: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        case onlyInSource
        case onlyInTarget
        case different
    }

    /// The match fields' values, by their paths: `{ _id: 7 }`, `{ sku: "A-1", region: "eu" }`. A match field the
    /// documents don't have is left out.
    public var key: BSONDocument
    public var kind: Kind
    public var source: BSONDocument?
    public var target: BSONDocument?
    /// For `different`: each field that differs, in the source's order (the target's own after).
    public var fields: [FieldDifference]

    public init(key: BSONDocument, kind: Kind, source: BSONDocument?, target: BSONDocument?, fields: [FieldDifference]) {
        self.key = key
        self.kind = kind
        self.source = source
        self.target = target
        self.fields = fields
    }

    public var id: BSONDocument { key }
}

/// What comparing two collections found.
public struct CompareResult: Hashable, Sendable {
    public var source: CollectionNamespace
    public var target: CollectionNamespace
    public var options: CompareOptions
    /// Documents compared on each side: every one the filter matches, unless the comparison was stopped.
    public var sourceCount: Int
    public var targetCount: Int
    public var identical: Int
    public var different: Int
    public var onlyInSource: Int
    public var onlyInTarget: Int
    /// Match values found more than once on a side (they can't be paired), with how many on each side, in the order of
    /// the match values. Their documents aren't compared, so they're in none of the other counts. At most `maxKept`;
    /// `multipleMatchCount` counts them all.
    public var multipleMatches: [(key: BSONDocument, source: Int, target: Int)]
    /// Every match value found more than once on a side, those past `maxKept` too.
    public var multipleMatchCount: Int
    /// Every difference, up to `maxKept` (the counts count them all), in the order of the match values.
    public var differences: [DocumentDifference]
    public var duration: Duration
    /// The comparison was stopped before the end.
    public var wasStopped: Bool

    public static let maxKept = 10_000

    public init(source: CollectionNamespace, target: CollectionNamespace, options: CompareOptions, sourceCount: Int = 0, targetCount: Int = 0, identical: Int = 0,
                different: Int = 0, onlyInSource: Int = 0, onlyInTarget: Int = 0, multipleMatches: [(key: BSONDocument, source: Int, target: Int)] = [],
                differences: [DocumentDifference] = [], duration: Duration = .zero, wasStopped: Bool = false, multipleMatchCount: Int? = nil) {
        self.source = source
        self.target = target
        self.options = options
        self.sourceCount = sourceCount
        self.targetCount = targetCount
        self.identical = identical
        self.different = different
        self.onlyInSource = onlyInSource
        self.onlyInTarget = onlyInTarget
        self.multipleMatches = multipleMatches
        self.multipleMatchCount = multipleMatchCount ?? multipleMatches.count
        self.differences = differences
        self.duration = duration
        self.wasStopped = wasStopped
    }

    public static func == (lhs: CompareResult, rhs: CompareResult) -> Bool {
        lhs.source == rhs.source && lhs.target == rhs.target && lhs.options == rhs.options
            && lhs.sourceCount == rhs.sourceCount && lhs.targetCount == rhs.targetCount && lhs.identical == rhs.identical
            && lhs.different == rhs.different && lhs.onlyInSource == rhs.onlyInSource && lhs.onlyInTarget == rhs.onlyInTarget
            && lhs.multipleMatches.map(\.key) == rhs.multipleMatches.map(\.key) && lhs.multipleMatches.map(\.source) == rhs.multipleMatches.map(\.source)
            && lhs.multipleMatches.map(\.target) == rhs.multipleMatches.map(\.target) && lhs.multipleMatchCount == rhs.multipleMatchCount
            && lhs.differences == rhs.differences && lhs.duration == rhs.duration && lhs.wasStopped == rhs.wasStopped
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(source)
        hasher.combine(target)
        hasher.combine(identical)
        hasher.combine(differences.count)
        hasher.combine(multipleMatches.count)
    }

    /// The differences as CSV, for a spreadsheet: one row per document difference, with columns kind ("only in
    /// source", "only in target", "different") and key, then for each field that differs, its path, source value and
    /// target value ("path", "source", "target", then "path 2", "source 2", "target 2", …, as many as the most fields
    /// any row has). A document on one side only has one such group with an empty path, for the whole document.
    /// Keys and values are compact relaxed Extended JSON; a value a side doesn't have is an empty cell.
    public func csv() -> String {
        CompareTable.csv(self)
    }
}

/// Why a comparison or a sync can't go on, in a sentence the app shows as it is. Errors from the server or the
/// connection arrive as `DatabaseError`.
public struct DataCompareError: Error, Hashable, Sendable, LocalizedError {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Compares two collections, on the same deployment or two: documents are paired by their match fields (both sides
/// read in that order, a batch at a time), and each pair compared field by field.
public enum DataCompare {
    /// Reads both sides sorted by the match fields and merges them, so memory holds a batch of each, not the
    /// collections. Progress counts the documents compared on the side further along, against the larger of the two
    /// sides' counts; `stop` ends the comparison between two runs of documents, with what was compared so far.
    ///
    /// Documents are paired by their match values, equal as MongoDB compares values (1 and 1.0 are the same `_id`).
    /// When matching on other fields than `_id`, values can repeat: a value found more than once on either side is
    /// reported in `multipleMatches`, with how many documents had it on each side, and those documents aren't paired.
    public static func run(source: CollectionNamespace, in sourceSession: any MongoSession, target: CollectionNamespace, in targetSession: any MongoSession,
                           options: CompareOptions = CompareOptions(), stop: TransferStopSignal = TransferStopSignal(),
                           progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> CompareResult {
        var merge = CompareMerge(source: source, target: target, options: options)
        return try await merge.run(sourceSession: sourceSession, targetSession: targetSession, stop: stop, progress: progress)
    }

    /// Which way a sync goes.
    public enum Direction: Hashable, Sendable {
        case toTarget
        case toSource
    }

    /// Makes one side's document like the other's: replaces it (or inserts it when it's missing there), keeping the
    /// changed side's `_id` when the documents are matched on other fields. Returns the difference as it now stands
    /// (nil once they're the same).
    ///
    /// The copying side's document is read again first, so what's copied is what's there now, and so is the other
    /// side's, by the match values. Matched on `_id`, the copy is exact: a replacement by `_id`, an upsert when the
    /// other side doesn't have it. Matched on other fields, the document the other side has with those values keeps
    /// its own `_id` and takes everything else; when it has none, the document is inserted with the copying side's
    /// `_id`, and refused if another document there already has that `_id`. The whole document is copied, ignored
    /// fields too. Refused on a read-only connection, and when several documents on a side have the match values.
    public static func copyDocument(_ difference: DocumentDifference, _ direction: Direction, result: CompareResult,
                                    sourceSession: any MongoSession, targetSession: any MongoSession) async throws -> DocumentDifference? {
        try await CompareSync(result: result, sourceSession: sourceSession, targetSession: targetSession).copyDocument(difference, direction)
    }

    /// Deletes a document from one side, by its `_id`: `.toTarget` deletes the target's document, `.toSource` the
    /// source's. Returns the difference as it now stands (nil once neither side has the document). Refused on a
    /// read-only connection.
    public static func deleteDocument(_ difference: DocumentDifference, from side: Direction, result: CompareResult,
                                      sourceSession: any MongoSession, targetSession: any MongoSession) async throws -> DocumentDifference? {
        try await CompareSync(result: result, sourceSession: sourceSession, targetSession: targetSession).deleteDocument(difference, from: side)
    }

    /// Makes one field the same on the other side (`$set`, or `$unset` when the copying side doesn't have it). Returns
    /// the difference as it now stands (nil once the documents are the same).
    ///
    /// The value copied is the copying side's as it is now. A field that's an array's item (or missing from it) is
    /// copied as the whole array, since `$unset` would leave a null in an array and `$set` pad it with nulls. Refused
    /// on a read-only connection, for `_id` (which can't change), and for a path with a part starting with `$` or
    /// empty, which `$set` can't name.
    public static func copyField(_ field: FieldDifference, of difference: DocumentDifference, _ direction: Direction, result: CompareResult,
                                 sourceSession: any MongoSession, targetSession: any MongoSession) async throws -> DocumentDifference? {
        try await CompareSync(result: result, sourceSession: sourceSession, targetSession: targetSession).copyField(field, of: difference, direction)
    }

    // MARK: Match values

    /// The match fields, each once, `_id` when there are none.
    static func keyFields(_ options: CompareOptions) -> [String] {
        var seen: Set<String> = []
        let fields = options.matchFields.filter { !$0.isEmpty && seen.insert($0).inserted }
        return fields.isEmpty ? ["_id"] : fields
    }

    /// A document's match values, by field path: the value at each path, following embedded documents and array
    /// positions, and left out when the document doesn't have it.
    static func key(of document: BSONDocument, fields: [String]) -> BSONDocument {
        BSONDocument(elements: fields.compactMap { field in
            DocumentPath.plainValue(DocumentPath.components(field), in: document).map { BSONElement(key: field, value: $0) }
        })
    }
}

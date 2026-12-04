import Foundation

// MARK: Sources

/// What an import reads.
public enum ImportFormat: String, Hashable, Sendable, Codable, CaseIterable {
    /// JSON: an array of documents, documents one after another (JSON Lines or not), in Extended JSON (canonical,
    /// relaxed or the older forms other tools write) or shell syntax (`ObjectId("…")`, `ISODate("…")`).
    case json
    case csv
    /// One `.bson` file: documents laid end to end, as a dump holds a collection's documents.
    case bson

    /// The format of a file, from its extension or else its first bytes. Nil when it doesn't look like any.
    public static func detect(_ url: URL) -> ImportFormat? {
        ImportFormatDetection.detect(url)
    }
}

/// Where an import's text or bytes come from.
public enum ImportInput: Hashable, Sendable {
    case file(URL)
    /// Text pasted from the clipboard.
    case text(String)
}

// MARK: CSV

/// The type a CSV column's cells become.
public enum CSVValueType: Hashable, Sendable, Codable {
    case string
    case int32
    case int64
    case double
    case decimal
    /// true/false in any case. A column chosen as Boolean also reads yes/no and 1/0; those aren't guessed, since a
    /// column of 0s and 1s is as often numbers.
    case bool
    case objectId
    case date(CSVDateFormat)
    /// Shell syntax or Extended JSON in the cell: an object or an array, as a CSV export writes them.
    case json

    /// Every choice a column's type menu offers, dates once per format.
    public static var allChoices: [CSVValueType] {
        [.string, .int32, .int64, .double, .decimal, .bool, .objectId] + CSVDateFormat.allCases.map(CSVValueType.date) + [.json]
    }

    /// "String", "Int32", "Date (MM/DD/YYYY)"…
    public var displayName: String {
        switch self {
        case .string: "String"
        case .int32: "Int32"
        case .int64: "Int64"
        case .double: "Double"
        case .decimal: "Decimal128"
        case .bool: "Boolean"
        case .objectId: "ObjectId"
        case .date(let format): "Date (\(format.example))"
        case .json: "Object or Array (JSON)"
        }
    }
}

/// How a CSV column writes its dates. Any of `/`, `-` and `.` may separate the parts, and a time may follow.
public enum CSVDateFormat: String, Hashable, Sendable, Codable, CaseIterable {
    /// 2024-03-01, 2024-03-01T14:05:00Z, 2024-03-01 14:05:00.123+01:00
    case iso8601
    /// 03/01/2024
    case monthDayYear
    /// 01/03/2024
    case dayMonthYear
    /// 2024/03/01
    case yearMonthDay

    /// "YYYY-MM-DD", "MM/DD/YYYY"…
    public var example: String {
        switch self {
        case .iso8601: "ISO 8601"
        case .monthDayYear: "MM/DD/YYYY"
        case .dayMonthYear: "DD/MM/YYYY"
        case .yearMonthDay: "YYYY/MM/DD"
        }
    }
}

/// One column of a CSV import.
public struct CSVColumn: Hashable, Sendable, Codable, Identifiable {
    /// Its position in each row, from 0.
    public var index: Int
    /// The field it becomes: the header's name (or `field_<index>`), which may be a path ("address.city").
    public var name: String
    public var type: CSVValueType
    public var isIncluded: Bool

    public init(index: Int, name: String, type: CSVValueType = .string, isIncluded: Bool = true) {
        self.index = index
        self.name = name
        self.type = type
        self.isIncluded = isIncluded
    }

    public var id: Int { index }
}

public struct CSVImportOptions: Hashable, Sendable, Codable {
    /// What an empty cell becomes.
    public enum EmptyCells: String, Hashable, Sendable, Codable, CaseIterable {
        /// No field.
        case omit
        case null
        /// An empty string.
        case emptyString
    }

    public enum Trimming: String, Hashable, Sendable, Codable, CaseIterable {
        case none, leading, trailing, both
    }

    /// The text between cells. Nil: found from the first lines (",", ";", tab or "|").
    public var delimiter: String?
    /// The character that quotes a cell holding delimiters or line breaks (doubled inside it).
    public var qualifier: String
    /// The first row (after the skipped lines) names the columns.
    public var hasHeader: Bool
    /// Lines skipped at the start, before the header.
    public var skippedLines: Int
    public var emptyCells: EmptyCells
    public var trimming: Trimming
    /// A name with dots ("address.city") makes an embedded document; without this, the dots become "_".
    public var nestsDottedNames: Bool
    /// Names ending in an index ("tags.0", "tags.1") make an array.
    public var makesArrays: Bool
    /// The columns as `CSVImport.analyze` found them and the person changed them. Empty: found when the import runs.
    public var columns: [CSVColumn]

    public init(delimiter: String? = nil, qualifier: String = "\"", hasHeader: Bool = true, skippedLines: Int = 0, emptyCells: EmptyCells = .omit,
                trimming: Trimming = .none, nestsDottedNames: Bool = true, makesArrays: Bool = true, columns: [CSVColumn] = []) {
        self.delimiter = delimiter
        self.qualifier = qualifier
        self.hasHeader = hasHeader
        self.skippedLines = skippedLines
        self.emptyCells = emptyCells
        self.trimming = trimming
        self.nestsDottedNames = nestsDottedNames
        self.makesArrays = makesArrays
        self.columns = columns
    }
}

/// The start of a CSV source, read for the Import sheet.
public struct CSVAnalysis: Hashable, Sendable {
    /// The delimiter used: the one given, or the one found.
    public var delimiter: String
    /// Every column, with the type found from the rows read (or kept from the options).
    public var columns: [CSVColumn]
    /// The first rows' cells, after the header.
    public var rows: [[String]]
    /// The first rows as the import would make them.
    public var documents: [BSONDocument]
    /// Rows that didn't read (a quote never closed, more cells than the header).
    public var issues: [TransferIssue]

    public init(delimiter: String, columns: [CSVColumn], rows: [[String]], documents: [BSONDocument], issues: [TransferIssue]) {
        self.delimiter = delimiter
        self.columns = columns
        self.rows = rows
        self.documents = documents
        self.issues = issues
    }
}

public enum CSVImport {
    /// Reads the first `limit` rows of a CSV source: its columns, each column's type (the narrowest that every cell
    /// reads as without losing anything, else String), and the first documents. Columns already in
    /// `options.columns` keep their names, types and whether they're imported.
    public static func analyze(_ input: ImportInput, options: CSVImportOptions, limit: Int = 1000) throws -> CSVAnalysis {
        try CSVAnalyzer.analyze(input, options: options, limit: limit, chunkSize: ChunkSize.standard)
    }
}

// MARK: Previews

/// The first documents of a JSON or BSON source, for the Import sheet.
public struct ImportPreview: Hashable, Sendable {
    public var documents: [BSONDocument]
    /// Documents that didn't read, with where.
    public var issues: [TransferIssue]
    /// What was found, in a few words: "JSON array of Extended JSON", "JSON Lines", "Shell syntax", "BSON".
    public var summary: String

    public init(documents: [BSONDocument], issues: [TransferIssue], summary: String) {
        self.documents = documents
        self.issues = issues
        self.summary = summary
    }

    /// The first `limit` documents of a JSON or BSON source (CSV is previewed by `CSVImport.analyze`).
    public static func read(_ input: ImportInput, format: ImportFormat, limit: Int = 20) throws -> ImportPreview {
        try ImportPreviewReading.read(input, format: format, limit: limit, chunkSize: ChunkSize.standard)
    }
}

// MARK: Jobs

/// How an import (or a copy) writes documents into a collection that already has some.
public enum InsertionMode: String, Hashable, Sendable, Codable, CaseIterable {
    /// Insert each document. One whose `_id` is already in the collection is skipped, and counted.
    case insert
    /// Insert each document, replacing one with the same `_id`.
    case upsert
    /// Drop the collection first (its documents, indexes and options), then insert.
    case dropFirst
}

/// One import of a JSON, CSV or BSON source into a collection, made when it isn't there.
public struct ImportJob: Sendable {
    public var input: ImportInput
    public var format: ImportFormat
    /// For CSV.
    public var csv: CSVImportOptions
    public var target: CollectionNamespace
    public var mode: InsertionMode
    /// Stop at the first document that doesn't read or isn't written, instead of counting it and going on. Writes are
    /// then ordered, and the job returns its report at that document: what came before it written, and the document
    /// as its one failure, with its issue. A document whose `_id` is already there is skipped and doesn't stop it.
    public var stopsAtFirstError: Bool
    /// Documents written per batch.
    public var batchSize: Int
    /// Bytes read from the input at a time; tests make it tiny, so documents and records cross chunk boundaries.
    var chunkSize = ChunkSize.standard

    public init(input: ImportInput, format: ImportFormat, csv: CSVImportOptions = CSVImportOptions(), target: CollectionNamespace,
                mode: InsertionMode = .insert, stopsAtFirstError: Bool = false, batchSize: Int = 1000) {
        self.input = input
        self.format = format
        self.csv = csv
        self.target = target
        self.mode = mode
        self.stopsAtFirstError = stopsAtFirstError
        self.batchSize = batchSize
    }

    /// Runs the import. Throws when it can't go on (the file can't be read, the connection is lost, the target is
    /// read-only); documents that fail are counted in the report, with their issues, in the order of the source.
    /// Progress counts the source's bytes read against its size, and the documents done (written, skipped or
    /// failed).
    public func run(session: any MongoSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        var runner = ImportRunner(job: self, session: session, stop: stop, progress: progress)
        return try await runner.run()
    }

    /// It empties its collection first (Drop First).
    public var preparesTarget: Bool { mode == .dropFirst }

    /// The same import into a collection another file of the import has already dropped: it only adds to it.
    public func addingToPreparedTarget() -> ImportJob {
        var job = self
        if job.mode == .dropFirst { job.mode = .insert }
        return job
    }

    /// The source's size, for the schedule of an import of several.
    var sourceBytes: Int64 {
        switch input {
        case .file(let url): ImportFileSize.of(url)
        case .text(let text): Int64(text.utf8.count)
        }
    }

    /// Imports several sources side by side, as many at once as `concurrency` allows (by default, what the session's
    /// connection pool can spare: `ImportConcurrency.mongoDB`), as `ParallelImport.run` runs them. `name` names each in
    /// the report ("orders.json"). Sources going into the same collection share it: with Drop First, the first of them
    /// drops it and the others only add to it once it has.
    public static func run(_ jobs: [(name: String, job: ImportJob)], session: any MongoSession, concurrency: ImportConcurrency? = nil,
                           stopsAtFirstError: Bool = false, stop: TransferStopSignal = TransferStopSignal(),
                           progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        let items = jobs.map { ParallelImport.Item(name: $0.name, bytes: $0.job.sourceBytes, target: $0.job.target.description, preparesTarget: $0.job.preparesTarget) }
        let jobs = jobs.map(\.job)
        return try await ParallelImport.run(
            items, concurrency: concurrency ?? .mongoDB(maxConnections: session.profile.effectiveMaxConnections), stopsAtFirstError: stopsAtFirstError,
            stop: stop, progress: progress
        ) { index, isFirst, stop, progress in
            let job = isFirst ? jobs[index] : jobs[index].addingToPreparedTarget()
            return try await job.run(session: session, stop: stop, progress: progress)
        }
    }
}

/// A file's size for an import's schedule and progress; 0 when it can't be read (its import then says why).
enum ImportFileSize {
    static func of(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

// MARK: Dump folders

/// A collection's `<name>.metadata.json` in a dump: its options, indexes and type, in canonical Extended JSON.
public struct DumpMetadata: Hashable, Sendable {
    /// As `listCollections` gives them: validator, collation, capped size, time-series settings, a view's
    /// `viewOn` and `pipeline`.
    public var options: BSONDocument
    /// As `listIndexes` gives them.
    public var indexes: [BSONDocument]
    public var uuid: String?
    public var collectionName: String?
    /// "collection", "view" or "timeseries".
    public var type: String?

    public init(options: BSONDocument = [:], indexes: [BSONDocument] = [], uuid: String? = nil, collectionName: String? = nil, type: String? = nil) {
        self.options = options
        self.indexes = indexes
        self.uuid = uuid
        self.collectionName = collectionName
        self.type = type
    }

    /// Reads a metadata file. Throws `TransferError` when it isn't UTF-8 Extended JSON.
    public init(json: Data) throws {
        self = try DumpMetadataCoding.decode(json)
    }

    /// The file's contents as MongoDB's tools write them: compact canonical Extended JSON, `options` left out when
    /// empty, then `indexes`, `uuid` (when known), `collectionName` and `type`.
    public func json() -> Data {
        DumpMetadataCoding.encode(self)
    }
}

/// What a dump folder holds, as `DumpFolder.read(_:)` finds it.
public struct DumpFolder: Hashable, Sendable {
    public struct Collection: Hashable, Sendable, Identifiable {
        public var database: String
        public var name: String
        /// `<name>.bson`; none for a view.
        public var documentsFile: URL?
        /// `<name>.metadata.json`, when there is one.
        public var metadata: DumpMetadata?
        /// The size of `documentsFile`.
        public var bytes: Int64

        public init(database: String, name: String, documentsFile: URL?, metadata: DumpMetadata?, bytes: Int64) {
            self.database = database
            self.name = name
            self.documentsFile = documentsFile
            self.metadata = metadata
            self.bytes = bytes
        }

        /// "database.collection", told apart scalar by scalar: `é` and `e` with U+0301 are two collections.
        public var id: ScalarName { ScalarName(database + "." + name) }
        public var isView: Bool { metadata?.type == "view" }
    }

    public var url: URL
    /// In database, then name order.
    public var collections: [Collection]

    public init(url: URL, collections: [Collection]) {
        self.url = url
        self.collections = collections
    }

    /// The databases, each once (told apart by their names' scalars), in the collections' order.
    public var databases: [String] {
        collections.map(\.database).uniqueByScalars()
    }

    /// Reads a dump folder: a folder of database folders, or one database's folder (named for the database). Files
    /// compressed with gzip (`.bson.gz`, `.metadata.json.gz`) are read too. Throws `TransferError` for a folder that
    /// holds no dump or a metadata file that doesn't read.
    public static func read(_ url: URL) throws -> DumpFolder {
        try DumpFolderReading.read(url)
    }
}

/// Restores collections from a dump folder into a deployment: their documents, and when asked their options and indexes.
public struct DumpImportJob: Sendable {
    public struct Item: Hashable, Sendable {
        public var source: DumpFolder.Collection
        /// Where it goes: the same names, or others chosen in the Import sheet.
        public var target: CollectionNamespace

        public init(source: DumpFolder.Collection, target: CollectionNamespace) {
            self.source = source
            self.target = target
        }
    }

    public var items: [Item]
    public var mode: InsertionMode
    /// Make the indexes in each metadata file.
    public var restoresIndexes: Bool
    /// Make each collection with its options (validator, collation, capped, time-series) when it's created. Without
    /// them it's made plain. Views are made as views either way, since their definition is all they hold; a
    /// time-series collection dumped as buckets is always made as one, since its buckets can go nowhere else.
    public var restoresOptions: Bool
    /// As for `ImportJob`: the restore ends at the first document that fails, and nothing after it is restored.
    public var stopsAtFirstError: Bool
    public var batchSize: Int
    /// Bytes read from each file at a time; tests make it tiny, so documents cross chunk boundaries.
    var chunkSize = ChunkSize.standard

    public init(items: [Item], mode: InsertionMode = .insert, restoresIndexes: Bool = true, restoresOptions: Bool = true,
                stopsAtFirstError: Bool = false, batchSize: Int = 1000) {
        self.items = items
        self.mode = mode
        self.restoresIndexes = restoresIndexes
        self.restoresOptions = restoresOptions
        self.stopsAtFirstError = stopsAtFirstError
        self.batchSize = batchSize
    }

    /// Restores the items: the collections side by side, as many at once as `concurrency` allows (by default, what
    /// the session's connection pool can spare: `ImportConcurrency.mongoDB`), the largest first; then the views. Throws
    /// when it can't start (the target is read-only, two items have the same target) or when no collection could be
    /// restored; a collection whose file can't be read is a part with its problem, and the others go on. What fails
    /// for one collection (a document, an index, an option) is an issue, and `parts` holds each collection's numbers,
    /// in the items' order. Progress counts the bytes of the documents files read against all of theirs, with `item`
    /// saying how many collections are done (with one collection, naming it).
    public func run(session: any MongoSession, concurrency: ImportConcurrency? = nil, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        var runner = DumpImportRunner(job: self, session: session, concurrency: concurrency ?? .mongoDB(maxConnections: session.profile.effectiveMaxConnections),
                                      stop: stop, progress: progress)
        return try await runner.run()
    }
}

import Foundation

// MARK: Formats

/// How documents are written as JSON.
public enum JSONExportFlavor: String, Hashable, Sendable, Codable, CaseIterable {
    /// Shell syntax, as the JSON view writes it: `ObjectId("…")`, `ISODate("…")`, `NumberLong(…)`. It reads back
    /// exactly in PuggleDB and in the MongoDB shell.
    case shell
    /// Relaxed Extended JSON: plain JSON numbers and strings where they can't be mistaken, `{"$oid": …}` and
    /// `{"$date": "…"}` for the rest. What most tools read.
    case relaxed
    /// Canonical Extended JSON: every value wrapped with its type, so nothing is guessed when it's read back.
    case canonical
}

/// How the documents of a JSON export follow each other.
public enum JSONExportLayout: String, Hashable, Sendable, Codable, CaseIterable {
    /// One document after another: one per line (JSON Lines), or when pretty, each indented, separated by a newline.
    case documents
    /// One JSON array holding every document.
    case array
}

public struct JSONExportOptions: Hashable, Sendable, Codable {
    public var flavor: JSONExportFlavor
    public var layout: JSONExportLayout
    /// Indented, one field per line.
    public var pretty: Bool

    public init(flavor: JSONExportFlavor = .relaxed, layout: JSONExportLayout = .documents, pretty: Bool = false) {
        self.flavor = flavor
        self.layout = layout
        self.pretty = pretty
    }
}

public struct CSVExportOptions: Hashable, Sendable, Codable {
    public enum LineEnding: String, Hashable, Sendable, Codable, CaseIterable {
        /// "\n", as macOS and Linux write lines.
        case lf
        /// "\r\n", as Windows writes them.
        case crlf
    }

    /// How a null (or a missing field) is written.
    public enum NullStyle: String, Hashable, Sendable, Codable, CaseIterable {
        /// An empty cell.
        case empty
        /// The word null.
        case text
    }

    /// The columns, in order, each a field path: "name", "address.city", "tags.0". Empty: each collection's own
    /// fields, from a scan of its first documents (`FieldScan.defaultLimit`).
    public var fields: [String]
    /// The text between cells: ",", ";", "\t", "|" or any other.
    public var delimiter: String
    public var lineEnding: LineEnding
    /// A first row naming the columns.
    public var includesHeader: Bool
    public var nullStyle: NullStyle

    public init(fields: [String] = [], delimiter: String = ",", lineEnding: LineEnding = .lf, includesHeader: Bool = true, nullStyle: NullStyle = .empty) {
        self.fields = fields
        self.delimiter = delimiter
        self.lineEnding = lineEnding
        self.includesHeader = includesHeader
        self.nullStyle = nullStyle
    }
}

/// What an export writes.
public enum ExportFormat: Hashable, Sendable, Codable {
    /// A JSON file (a folder of them, one per collection, for several collections).
    case json(JSONExportOptions)
    /// A CSV file (a folder of them, one per collection, for several collections).
    case csv(CSVExportOptions)
    /// A dump folder: a folder for each database, holding for each collection `<name>.bson` (its documents) and
    /// `<name>.metadata.json` (its options and indexes), the layout MongoDB's own database tools read and write.
    case bsonDump

    /// The extension of a file of one collection's documents: "json", "csv" or "bson".
    public var fileExtension: String {
        switch self {
        case .json: "json"
        case .csv: "csv"
        case .bsonDump: "bson"
        }
    }

    /// Whether the export goes to a folder whatever it holds (a dump always does).
    public var writesFolder: Bool {
        if case .bsonDump = self { true } else { false }
    }
}

// MARK: Jobs

/// The documents an export reads.
public enum ExportSource: Hashable, Sendable {
    /// Every document of a collection or view.
    case collection(CollectionNamespace)
    /// A find: its filter, projection, sort, skip and limit.
    case query(CollectionNamespace, QuerySpec)
    /// An aggregation's results. A pipeline that writes (`$out`, `$merge`) is refused.
    case aggregation(CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions)
    /// Documents already at hand: the ones selected in a result view. `name` names the file ("orders").
    case documents([BSONDocument], name: String)
    /// Several whole collections (and views), each to its own file, or all into one dump folder.
    case collections([CollectionNamespace])

    /// The collections read, in order (none for `documents`).
    public var namespaces: [CollectionNamespace] {
        switch self {
        case .collection(let namespace), .query(let namespace, _), .aggregation(let namespace, _, _): [namespace]
        case .documents: []
        case .collections(let namespaces): namespaces
        }
    }
}

/// Where an export goes.
public enum ExportDestination: Hashable, Sendable {
    /// One file, replaced if it's there. Only for a source of one collection (or documents) and a JSON or CSV
    /// format. The file appears when the export finishes; a stopped or failed export leaves none.
    case file(URL)
    /// A folder (made if need be): a dump, or a file per collection named `<collection>.<extension>`, replacing
    /// files of the same names. Collections of the same name from several databases are named
    /// `<database>.<collection>.<extension>`, and `/` and `%` in a name are written `%2F` and `%25`. A stopped export
    /// keeps the files it finished and leaves no partial one.
    case folder(URL)
    /// Text, returned in the report (`TransferReport.text`) for the app to put on the pasteboard. Only for JSON and
    /// CSV of one collection or documents.
    case text
}

/// One export: reads its source through a session, a batch at a time, and writes it in its format.
public struct ExportJob: Sendable {
    public var source: ExportSource
    public var format: ExportFormat
    public var destination: ExportDestination
    /// Documents asked for per batch.
    public var batchSize: Int
    /// Added to each file's name before its extension in a folder of JSON or CSV files: a task's date and time
    /// (" 2026-11-28 03.00"), so each of its runs writes files of its own.
    var fileNameSuffix = ""

    public init(source: ExportSource, format: ExportFormat, destination: ExportDestination, batchSize: Int = 1000) {
        self.source = source
        self.format = format
        self.destination = destination
        self.batchSize = batchSize
    }

    /// Why the job can't run as it's set up ("A dump goes to a folder." / "Several collections go to a folder."), or
    /// nil when it can.
    public var problem: String? {
        ExportPlanning.problem(self)
    }

    /// Runs the export. Progress is reported along the way (at most a few times a second): documents written against
    /// the source's count, in all for several collections, with `item` naming the one being written. `stop` ends it
    /// between two batches. Throws when it can't go on (the file can't be written, the connection is lost, the server
    /// refuses the query, `problem` isn't nil); a stopped export returns its report with `wasStopped` set. Reading a
    /// whole collection sets no time limit; a query or an aggregation sends its own when it sets one.
    public func run(session: any MongoSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        var runner = ExportRunner(job: self, session: session, stop: stop, progress: progress)
        return try await runner.run()
    }
}

// MARK: Previews and fields

public enum ExportPreview {
    /// How the export's output starts, for these documents (the first few of the source): the live preview in the
    /// Export sheet. A dump's preview is the documents as shell syntax, since its output isn't text.
    public static func text(for documents: [BSONDocument], format: ExportFormat) -> String {
        ExportPreviewText.text(for: documents, format: format)
    }
}

/// The fields of documents, for choosing a CSV export's columns (and an index's fields).
public enum FieldScan {
    /// How many documents a quick scan reads.
    public static let defaultLimit = 1000

    /// Every field path of the documents, in the order first seen: an embedded document's fields as "a.b", an array as
    /// one field, or with `expandingArrays` its items as "tags.0", "tags.1"…
    public static func paths(in documents: some Sequence<BSONDocument>, expandingArrays: Bool = false) -> [String] {
        var collector = FieldPathCollector(expandingArrays: expandingArrays)
        for document in documents { collector.add(document) }
        return collector.paths
    }

    /// The field paths of a source's documents: of its first `limit` documents, or every one when `limit` is nil.
    public static func scan(_ source: ExportSource, session: any MongoSession, limit: Int? = defaultLimit,
                            expandingArrays: Bool = false) async throws -> [String] {
        try await FieldScanning.scan(source, session: session, limit: limit, expandingArrays: expandingArrays)
    }
}

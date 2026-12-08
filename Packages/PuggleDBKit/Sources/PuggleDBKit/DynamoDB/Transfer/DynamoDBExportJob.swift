import Foundation

/// What an export reads.
public enum DynamoDBExportSource: Hashable, Sendable {
    /// Every item of a table (a Scan).
    case table(String)
    /// A Query's or a Scan's results, with their expressions.
    case request(DynamoDBSavedRequest)
    /// A PartiQL SELECT's results.
    case statement(String)
    /// Items already read (the rows chosen in a table tab), and what to call them.
    case items([DynamoDBItem], name: String)

    /// The name a file is given: the table's, or "items".
    public var name: String {
        switch self {
        case .table(let table): table
        case .request(let request): request.tableName
        case .statement(let statement): DynamoDBExportSource.tableName(inStatement: statement) ?? "statement"
        case .items(_, let name): name
        }
    }

    /// The table the source reads, when it reads one.
    public var tableName: String? {
        switch self {
        case .table(let table): table
        case .request(let request): request.tableName
        case .statement(let statement): DynamoDBExportSource.tableName(inStatement: statement)
        case .items: nil
        }
    }

    /// The table after FROM in a SELECT: `"orders"`, `orders`, `"orders"."by-status"` (the table, not the index).
    static func tableName(inStatement statement: String) -> String? {
        guard let range = statement.range(of: "from", options: [.caseInsensitive]) else { return nil }
        let rest = statement[range.upperBound...].drop { $0.isWhitespace }
        if rest.first == "\"" {
            let name = rest.dropFirst().prefix { $0 != "\"" }
            return name.isEmpty ? nil : String(name)
        }
        let name = rest.prefix { !$0.isWhitespace && $0 != "." && $0 != ";" }
        return name.isEmpty ? nil : String(name)
    }
}

/// Exports items to a file (or to text for the pasteboard) as DynamoDB JSON, plain JSON or CSV: a table's items, a
/// Query's, a Scan's or a SELECT's results, or items already read. Items are read a page at a time and written as
/// they come, at the pace given; CSV without columns named first finds every attribute (the keys first), through a
/// temporary file. The file appears when the export finishes, and a stopped or failed export leaves none.
public struct DynamoDBExportJob: Sendable {
    public var source: DynamoDBExportSource
    public var options: DynamoDBFileOptions
    /// A file, a folder (the file named after the source inside it) or text.
    public var destination: ExportDestination
    /// The most items to export; nil for all.
    public var limit: Int?
    /// Read units a second to keep to; nil for as fast as DynamoDB answers.
    public var readUnitsPerSecond: Double?

    public init(source: DynamoDBExportSource, options: DynamoDBFileOptions = DynamoDBFileOptions(), destination: ExportDestination, limit: Int? = nil,
                readUnitsPerSecond: Double? = nil) {
        self.source = source
        self.options = options
        self.destination = destination
        self.limit = limit
        self.readUnitsPerSecond = readUnitsPerSecond
    }

    /// The file a folder destination gets: `<table>.json`, `<table>.csv`.
    public var fileName: String {
        TransferFileNames.plainName(source.name) + "." + options.format.fileExtension
    }

    /// Runs the export. Throws `DynamoDBError` for a read DynamoDB refused, `TransferError` for a statement that isn't a
    /// SELECT (before anything is sent) or a destination that can't be written, the system's file errors, and
    /// `CancellationError`.
    public func run(on session: DynamoDBSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        if case .statement(let statement) = source, DynamoDBPartiQLStatement(statement).changesData {
            throw TransferError("Only a SELECT’s items can be exported, and “\(DynamoDBPartiQLSyntax.sentText(statement).prefix(60))” isn’t one.")
        }
        let clock = ContinuousClock()
        let started = clock.now
        var reporter = ProgressReporter(TransferProgress(item: source.name), send: progress)
        var report = TransferReport()

        // What's known up front: the table's keys (CSV's first columns) and about how many items it holds.
        var keyNames: [String] = []
        if let table = source.tableName {
            if let description = try? await session.client.send(DynamoDBDescribeTableRequest(tableName: table)) {
                keyNames = description.keyAttributeNames
                if case .table = source { reporter.progress.expectedDocuments = description.itemCount.map { min($0, limit ?? .max) } }
            }
        }
        if case .items(let items, _) = source { reporter.progress.expectedDocuments = min(items.count, limit ?? .max) }
        reporter.reportNow()

        let url: URL?
        switch destination {
        case .file(let file): url = file
        case .folder(let folder):
            try ExportFolders.make(folder)
            url = folder.appendingPathComponent(fileName, isDirectory: false)
        case .text: url = nil
        }
        let sink = try url.map(ExportSink.file) ?? ExportSink.text()
        var reader = try DynamoDBItemReader(source: source, session: session, readUnitsPerSecond: readUnitsPerSecond)

        let writesCSVLater = options.format == .csv && options.csvColumns.isEmpty
        let staging = writesCSVLater ? ExportSink.text() : nil
        var columns = DynamoDBColumnOrder(keys: keyNames)
        var first = true
        if options.format != .csv, options.layout == .array { sink.buffer.append(contentsOf: Array("[".utf8)) }
        if options.format == .csv, !writesCSVLater, options.csvHeader {
            sink.buffer.append(contentsOf: Array((options.csvColumns.map { DynamoDBCSVCells.quoted($0, delimiter: options.csvDelimiter, isEmptyString: false) }
                .joined(separator: options.csvDelimiter) + options.csvLineEnding).utf8))
        }
        do {
            reading: while let page = try await reader.next() {
                for item in page {
                    if let limit, report.documents >= limit { break reading }
                    switch options.format {
                    case .csv where writesCSVLater:
                        columns.add(item)
                        staging?.buffer.append(contentsOf: Array((DynamoDBJSON.text(item) + "\n").utf8))
                    case .csv:
                        sink.buffer.append(contentsOf: Array((DynamoDBCSVCells.line(item, columns: options.csvColumns, delimiter: options.csvDelimiter)
                            + options.csvLineEnding).utf8))
                    default:
                        var text = DynamoDBJSONItems.text(item, format: options.format, pretty: options.pretty && options.layout == .array)
                        if options.layout == .array {
                            text = (first ? "\n" : ",\n") + (options.pretty ? text.split(separator: "\n", omittingEmptySubsequences: false)
                                .map { "  " + $0 }.joined(separator: "\n") : text)
                        } else {
                            text += "\n"
                        }
                        sink.buffer.append(contentsOf: Array(text.utf8))
                    }
                    first = false
                    report.documents += 1
                }
                try sink.flushIfNeeded()
                reporter.progress.documents = report.documents
                reporter.report()
                if stop.isStopped {
                    report.wasStopped = true
                    break
                }
            }
            if report.wasStopped {
                sink.discard()
                report.duration = started.duration(to: clock.now)
                reporter.reportNow()
                return report
            }
            if options.format != .csv, options.layout == .array { sink.buffer.append(contentsOf: Array((first ? "]\n" : "\n]\n").utf8)) }
            if writesCSVLater, let staging {
                try writeCSV(from: staging, columns: columns.names, into: sink)
            }
            report.text = try sink.finish()
            report.output = url
        } catch {
            sink.discard()
            throw error
        }
        report.duration = started.duration(to: clock.now)
        reporter.progress.documents = report.documents
        reporter.reportNow()
        return report
    }

    /// The CSV file from the items gathered, now that every column is known.
    private func writeCSV(from staging: ExportSink, columns: [String], into sink: ExportSink) throws {
        let gathered = try staging.finish() ?? ""
        if options.csvHeader {
            sink.buffer.append(contentsOf: Array((columns.map { DynamoDBCSVCells.quoted($0, delimiter: options.csvDelimiter, isEmptyString: false) }
                .joined(separator: options.csvDelimiter) + options.csvLineEnding).utf8))
        }
        for line in gathered.split(separator: "\n") {
            guard let item = try? DynamoDBJSON.item(from: String(line)) else { continue }
            sink.buffer.append(contentsOf: Array((DynamoDBCSVCells.line(item, columns: columns, delimiter: options.csvDelimiter)
                + options.csvLineEnding).utf8))
            try sink.flushIfNeeded()
        }
    }
}

/// The columns of a CSV export: the keys first, then every other attribute in the order it was first seen.
struct DynamoDBColumnOrder {
    private(set) var names: [String]
    private var seen: Set<String>

    init(keys: [String]) {
        names = keys
        seen = Set(keys)
    }

    mutating func add(_ item: DynamoDBItem) {
        for name in item.names where !seen.contains(name) {
            seen.insert(name)
            names.append(name)
        }
    }
}

/// Reads a source's items a page at a time, keeping to a pace of read units.
struct DynamoDBItemReader {
    private enum State {
        case pager(DynamoDBPager)
        case statement(DynamoDBStatementPager)
        case items([DynamoDBItem]?)
    }

    private var state: State
    private var pacer: DynamoDBCapacityPacer

    /// Throws `DynamoDBValueError` for a saved request whose values don't read.
    init(source: DynamoDBExportSource, session: DynamoDBSession, readUnitsPerSecond: Double?, dataPlane: (any DynamoDBDataPlane)? = nil) throws {
        let dataPlane = dataPlane ?? session.dataPlane
        pacer = DynamoDBCapacityPacer(unitsPerSecond: readUnitsPerSecond)
        switch source {
        case .table(let table):
            state = .pager(.scan(DynamoDBScanRequest(tableName: table, options: DynamoDBReadOptions(returnConsumedCapacity: .total)), on: dataPlane))
        case .request(let saved):
            if let query = try saved.queryRequest() {
                var query = query
                query.options.returnConsumedCapacity = .total
                state = .pager(.query(query, on: dataPlane))
            } else if let scan = try saved.scanRequest() {
                var scan = scan
                scan.options.returnConsumedCapacity = .total
                state = .pager(.scan(scan, on: dataPlane))
            } else {
                state = .items([])
            }
        case .statement(let statement):
            // Sent as the console sends it, its comments taken out; its own kind says whether it writes, so a read-only
            // connection turns away one that does.
            let request = DynamoDBExecuteStatementRequest(statement: DynamoDBPartiQLSyntax.sentText(statement), returnConsumedCapacity: .total,
                                                          isWrite: DynamoDBPartiQLStatement(statement).changesData)
            state = .statement(DynamoDBStatementPager(request, on: session.client))
        case .items(let items, _):
            state = .items(items)
        }
    }

    /// A pager over a Scan, for a copy (which reads every item of the source).
    init(scanning table: String, on dataPlane: any DynamoDBDataPlane, readUnitsPerSecond: Double?) {
        state = .pager(.scan(DynamoDBScanRequest(tableName: table, options: DynamoDBReadOptions(returnConsumedCapacity: .total)), on: dataPlane))
        pacer = DynamoDBCapacityPacer(unitsPerSecond: readUnitsPerSecond)
    }

    /// The next page's items; nil after the last page.
    mutating func next() async throws -> [DynamoDBItem]? {
        switch state {
        case .pager(var pager):
            guard let page = try await pager.next() else { return nil }
            state = .pager(pager)
            try await pacer.spend(DynamoDBCapacityPacer.units(page.consumedCapacity.map { [$0] } ?? [],
                                                              estimate: Double(page.scannedCount) * 0.5))
            return page.items
        case .statement(var pager):
            guard let page = try await pager.next() else { return nil }
            state = .statement(pager)
            try await pacer.spend(DynamoDBCapacityPacer.units(page.consumedCapacity.map { [$0] } ?? [], estimate: Double(page.items.count) * 0.5))
            return page.items
        case .items(let items):
            guard let items else { return nil }
            state = .items(nil)
            return items
        }
    }
}

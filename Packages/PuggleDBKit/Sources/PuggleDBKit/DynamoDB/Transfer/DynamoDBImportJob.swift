import Foundation

/// Imports items into a table from a file (or pasted text) of DynamoDB JSON, plain JSON or CSV, gzip-compressed or
/// not (`.gz`). JSON may hold one item per line, items one after another, an array, an export's lines
/// (`{"Item":{…}}`) or a Scan's reply (`{"Items":[…]}`); CSV's cells become values by their columns' types, key
/// attributes always by the table's own types.
///
/// Items go in BatchWriteItem's batches of 25 (no two of the same key in one batch), or one conditional PutItem at a
/// time when items already there are to be kept; what DynamoDB doesn't get to is sent again after a growing wait. An
/// item that doesn't read or that DynamoDB refuses is counted and noted, and the import goes on, unless it's asked to
/// stop at the first one. Stopping ends after the batch being written; what was written stays.
public struct DynamoDBImportJob: Sendable {
    public var input: ImportInput
    public var tableName: String
    public var format: DynamoDBFileFormat
    public var csv: DynamoDBCSVImportOptions
    public var mode: DynamoDBImportMode
    public var stopsAtFirstError: Bool
    /// Write units a second to keep to; nil for as fast as DynamoDB takes them.
    public var writeUnitsPerSecond: Double?

    public init(input: ImportInput, tableName: String, format: DynamoDBFileFormat, csv: DynamoDBCSVImportOptions = DynamoDBCSVImportOptions(),
                mode: DynamoDBImportMode = .replace, stopsAtFirstError: Bool = false, writeUnitsPerSecond: Double? = nil) {
        self.input = input
        self.tableName = tableName
        self.format = format
        self.csv = csv
        self.mode = mode
        self.stopsAtFirstError = stopsAtFirstError
        self.writeUnitsPerSecond = writeUnitsPerSecond
    }

    /// Runs the import. Throws `DynamoDBError` when the table can't be read or written at all, `TransferError` for a
    /// file that can't be read as the format (or the first bad item, when asked to stop there), the system's file
    /// errors, and `CancellationError`.
    public func run(on session: DynamoDBSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        let clock = ContinuousClock()
        let started = clock.now
        let table = try await session.client.send(DynamoDBDescribeTableRequest(tableName: tableName))
        var writer = DynamoDBItemWriter(tableName: tableName, keyNames: table.keyAttributeNames, dataPlane: session.dataPlane)
        writer.mode = mode
        writer.stopsAtFirstError = stopsAtFirstError
        writer.pacer = DynamoDBCapacityPacer(unitsPerSecond: writeUnitsPerSecond)
        var reporter = ProgressReporter(TransferProgress(item: tableName), send: progress)
        var report = TransferReport()
        reporter.reportNow()

        let source = try Self.textSource(input)
        reporter.progress.expectedBytes = source.total
        if format == .csv {
            try await importCSV(source, table: table, writer: &writer, report: &report, reporter: &reporter, stop: stop)
        } else {
            try await importJSON(source, writer: &writer, report: &report, reporter: &reporter, stop: stop)
        }
        if !report.wasStopped { try await writer.flush(report: &report) }
        report.duration = started.duration(to: clock.now)
        reporter.progress.documents = report.documents + report.skipped + report.failed
        reporter.progress.bytes = source.consumed
        reporter.reportNow()
        return report
    }

    /// The input as UTF-8 text, inflated first when it's gzip (a `.gz` file, or bytes that start as gzip does).
    static func textSource(_ input: ImportInput) throws -> TextChunkSource {
        if case .file(let url) = input {
            let file = try FileChunkSource(url: url, chunkSize: ChunkSize.standard)
            let head = (try? FileHandle(forReadingFrom: url)).flatMap { handle in
                defer { try? handle.close() }
                return try? handle.read(upToCount: 2)
            }
            if url.pathExtension.lowercased() == "gz" || head == Data([0x1F, 0x8B]) {
                return TextChunkSource(GzipChunkSource(file, name: url.lastPathComponent))
            }
            return TextChunkSource(file)
        }
        return try ImportSources.text(input, chunkSize: ChunkSize.standard)
    }

    private func importJSON(_ source: TextChunkSource, writer: inout DynamoDBItemWriter, report: inout TransferReport,
                            reporter: inout ProgressReporter, stop: TransferStopSignal) async throws {
        var splitter = JSONValueSplitter(source)
        var count = 0
        while let value = try splitter.next() {
            try Task.checkCancellation()
            let location = value.isArrayItem ? "item \(TransferText.number(value.number))" : "line \(TransferText.number(value.line))"
            do {
                let json = try DynamoDBJSON.parse(Data(value.bytes))
                for item in try DynamoDBJSONItems.items(in: json, format: format) {
                    count += 1
                    try await writer.add(item, location: location, report: &report)
                }
            } catch let error as DynamoDBValueError {
                report.failed += 1
                report.record(TransferIssue(location: location, message: error.message))
                if stopsAtFirstError { throw TransferError("\(location.prefix(1).uppercased() + location.dropFirst()): \(error.message)") }
            }
            reporter.progress.documents = report.documents + report.skipped + report.failed
            reporter.progress.bytes = source.consumed
            reporter.report()
            if stop.isStopped {
                try await writer.flush(report: &report)
                report.wasStopped = true
                return
            }
        }
        if count == 0, report.failed == 0 { report.notes.append("The file holds no items.") }
    }

    private func importCSV(_ source: TextChunkSource, table: DynamoDBTableDescription, writer: inout DynamoDBItemWriter, report: inout TransferReport,
                           reporter: inout ProgressReporter, stop: TransferStopSignal) async throws {
        var delimiter = csv.delimiter
        var leading: [UInt8] = []
        if delimiter.isEmpty {
            // A sample of the start, to see the delimiter; the reader then gets it back before the rest.
            while leading.count < 64 * 1024, let chunk = try source.nextChunk() { leading += chunk }
            delimiter = CSVDelimiterDetection.detect(sample: leading, qualifier: "\"", isComplete: leading.count < 64 * 1024)
        }
        var reader = CSVRecordReader(DynamoDBPrefixedSource(leading, then: source), delimiter: delimiter, qualifier: "\"")
        var names = csv.columnNames
        if csv.hasHeader {
            guard let header = try reader.next() else {
                report.notes.append("The file holds no items.")
                return
            }
            names = header.cells.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let keyTypes = Dictionary(table.attributeDefinitions.map { ($0.attributeName, $0.attributeType) }) { first, _ in first }
        let keys = Set(table.keyAttributeNames)
        while let record = try reader.next() {
            try Task.checkCancellation()
            if record.isBlank { continue }
            let location = "row \(TransferText.number(record.row))"
            do {
                if record.hasUnclosedQuote { throw DynamoDBValueError("A quoted cell never ends.") }
                if record.cells.count > names.count, names.isEmpty || record.cells[names.count...].contains(where: { !$0.isEmpty }) {
                    throw DynamoDBValueError("The row has \(record.cells.count) cells, more than the \(names.count) columns named.")
                }
                var attributes: [DynamoDBAttribute] = []
                for (index, name) in names.enumerated() where index < record.cells.count && !name.isEmpty {
                    let type = csv.types[name] ?? .detect
                    do {
                        if let value = try DynamoDBCSVCells.value(record.cells[index], quoted: record.quoted[index], type: type,
                                                                  keyType: keys.contains(name) ? keyTypes[name] : nil, emptyCells: csv.emptyCells) {
                            attributes.append(DynamoDBAttribute(name: name, value: value))
                        }
                    } catch {
                        throw DynamoDBValueError("Column \(TransferText.quoted(name)): \(error.message)")
                    }
                }
                try await writer.add(DynamoDBItem(attributes), location: location, report: &report)
            } catch let error as DynamoDBValueError {
                report.failed += 1
                report.record(TransferIssue(location: location, message: error.message))
                if stopsAtFirstError { throw TransferError("Row \(TransferText.number(record.row)): \(error.message)") }
            }
            reporter.progress.documents = report.documents + report.skipped + report.failed
            reporter.progress.bytes = source.consumed
            reporter.report()
            if stop.isStopped {
                try await writer.flush(report: &report)
                report.wasStopped = true
                return
            }
        }
    }
}

/// What the start of an import's input reads as, for the Import sheet: the format it looks like, a CSV's delimiter and
/// columns, the first items as they'd be written, and why any of the first items doesn't read.
public struct DynamoDBImportPreview: Hashable, Sendable {
    public var format: DynamoDBFileFormat
    /// The CSV's delimiter, as given or as found.
    public var delimiter: String
    /// The CSV's columns: its header's, or the names given.
    public var columns: [String]
    public var items: [DynamoDBItem]
    /// "Row 3: …", "Line 2: …".
    public var problems: [String]

    public init(format: DynamoDBFileFormat, delimiter: String = "", columns: [String] = [], items: [DynamoDBItem] = [], problems: [String] = []) {
        self.format = format
        self.delimiter = delimiter
        self.columns = columns
        self.items = items
        self.problems = problems
    }
}

extension DynamoDBImportJob {
    /// The size of the start of an input a preview reads.
    static let previewSample = 64 * 1024

    /// The format an input's start looks like: CSV for a `.csv` or `.tsv` file or text that isn't JSON, DynamoDB JSON
    /// when its first item's values are typed, else plain JSON.
    public static func detectFormat(_ input: ImportInput) -> DynamoDBFileFormat {
        if case .file(let url) = input {
            let name = url.lastPathComponent.lowercased().replacingOccurrences(of: ".gz", with: "")
            if name.hasSuffix(".csv") || name.hasSuffix(".tsv") { return .csv }
        }
        guard let sample = try? sample(input) else { return .dynamoDBJSON }
        let text = String(decoding: sample, as: UTF8.self)
        guard let first = text.first(where: { !$0.isWhitespace }), first == "{" || first == "[" else { return .csv }
        return DynamoDBJSONItems.looksLikeDynamoDBJSON(text) ? .dynamoDBJSON : .plainJSON
    }

    /// The start of the input, inflated when it's gzip.
    static func sample(_ input: ImportInput) throws -> [UInt8] {
        let source = try textSource(input)
        var bytes: [UInt8] = []
        while bytes.count < previewSample, let chunk = try source.nextChunk() { bytes += chunk }
        return bytes
    }

    /// The first `limit` items of an input as the import would write them into a table of `table`'s key types (as the
    /// format and CSV options say), read from its start. Throws only when the input can't be read at all.
    public static func preview(_ input: ImportInput, format: DynamoDBFileFormat, csv: DynamoDBCSVImportOptions = DynamoDBCSVImportOptions(),
                               table: DynamoDBTableDescription? = nil, limit: Int = 5) throws -> DynamoDBImportPreview {
        let bytes = try sample(input)
        let isComplete = bytes.count < previewSample
        var preview = DynamoDBImportPreview(format: format)
        if format != .csv {
            var splitter = JSONValueSplitter(MemoryChunkSource(bytes))
            while preview.items.count < limit {
                let value: JSONTextValue?
                do {
                    value = try splitter.next()
                } catch {
                    // The sample may end in the middle of an item.
                    if isComplete { preview.problems.append(RelationalTransferErrors.message(error)) }
                    break
                }
                guard let value else { break }
                let location = value.isArrayItem ? "Item \(TransferText.number(value.number))" : "Line \(TransferText.number(value.line))"
                do {
                    let json = try DynamoDBJSON.parse(Data(value.bytes))
                    preview.items += try DynamoDBJSONItems.items(in: json, format: format).prefix(limit - preview.items.count)
                } catch {
                    preview.problems.append("\(location): \(error.message)")
                }
            }
            return preview
        }
        let delimiter = csv.delimiter.isEmpty ? CSVDelimiterDetection.detect(sample: bytes, qualifier: "\"", isComplete: isComplete) : csv.delimiter
        preview.delimiter = delimiter
        var reader = CSVRecordReader(MemoryChunkSource(bytes), delimiter: delimiter, qualifier: "\"")
        var names = csv.columnNames
        if csv.hasHeader {
            guard let header = try reader.next() else { return preview }
            names = header.cells.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        preview.columns = names
        let keyTypes = Dictionary((table?.attributeDefinitions ?? []).map { ($0.attributeName, $0.attributeType) }) { first, _ in first }
        let keys = Set(table?.keyAttributeNames ?? [])
        while preview.items.count < limit, let record = try reader.next() {
            if record.isBlank { continue }
            // A last row the sample cut short isn't shown.
            if record.hasUnclosedQuote, !isComplete { break }
            var attributes: [DynamoDBAttribute] = []
            var problem: String?
            for (index, name) in names.enumerated() where index < record.cells.count && !name.isEmpty {
                do {
                    if let value = try DynamoDBCSVCells.value(record.cells[index], quoted: record.quoted[index], type: csv.types[name] ?? .detect,
                                                              keyType: keys.contains(name) ? keyTypes[name] : nil, emptyCells: csv.emptyCells) {
                        attributes.append(DynamoDBAttribute(name: name, value: value))
                    }
                } catch {
                    problem = "Row \(TransferText.number(record.row)), column \(TransferText.quoted(name)): \(error.message)"
                    break
                }
            }
            if let problem { preview.problems.append(problem) } else { preview.items.append(DynamoDBItem(attributes)) }
        }
        return preview
    }
}

/// Bytes already read from a source, handed out again before the rest of it.
final class DynamoDBPrefixedSource: ChunkSource {
    private var leading: [UInt8]?
    private let rest: any ChunkSource

    init(_ leading: [UInt8], then rest: any ChunkSource) {
        self.leading = leading.isEmpty ? nil : leading
        self.rest = rest
    }

    var consumed: Int64 { rest.consumed }
    var total: Int64? { rest.total }

    func nextChunk() throws -> [UInt8]? {
        if let leading {
            self.leading = nil
            return leading
        }
        return try rest.nextChunk()
    }
}

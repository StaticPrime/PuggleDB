import Foundation

extension PGExportJob {
    /// Runs the export with `services` standing in for the catalog and the query builder. `fileNameSuffix` goes before
    /// each file's extension in a folder: a task's date and time (" 2026-11-28 03.00").
    func run(session: any PostgresSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
             services: PGTransferServices, fileNameSuffix: String = "") async throws -> TransferReport {
        var runner = PGExportRunner(job: self, session: session, stop: stop, progress: progress, services: services, fileNameSuffix: fileNameSuffix)
        return try await runner.run()
    }
}

/// How an export's output starts, for rows already at hand: the live preview in the Export sheet.
public enum PGExportPreview {
    /// The text the export writes for these rows (the first few of its source) in `format`. `name` names the table
    /// INSERT statements go into when the format doesn't ("orders" for `INSERT INTO orders …`).
    public static func text(columns: [PGColumn], rows: [PGRow], format: PGExportFormat, name: String = "my_table") -> String {
        let table = PGExportPlanning.insertTable(format: format, fallback: PostgresSQL.quoteIdentifier(name))
        guard var encoder = try? PGRowEncoder(format: format, columns: columns, insertTable: table) else { return "" }
        var buffer: [UInt8] = []
        encoder.start(into: &buffer)
        for row in rows { encoder.encode(row, into: &buffer) }
        encoder.finish(into: &buffer)
        return String(decoding: buffer, as: UTF8.self)
    }
}

extension PGExportFormat: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, csv, lines, pretty, table, rowsPerStatement
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "csv": self = .csv(try container.decode(CSVExportOptions.self, forKey: .csv))
        case "json": self = .json(lines: try container.decode(Bool.self, forKey: .lines), pretty: try container.decode(Bool.self, forKey: .pretty))
        case "sqlInserts":
            self = .sqlInserts(table: try container.decodeIfPresent(PGRelationRef.self, forKey: .table),
                               rowsPerStatement: try container.decode(Int.self, forKey: .rowsPerStatement))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "An export format this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .csv(let options):
            try container.encode("csv", forKey: .kind)
            try container.encode(options, forKey: .csv)
        case .json(let lines, let pretty):
            try container.encode("json", forKey: .kind)
            try container.encode(lines, forKey: .lines)
            try container.encode(pretty, forKey: .pretty)
        case .sqlInserts(let table, let rowsPerStatement):
            try container.encode("sqlInserts", forKey: .kind)
            try container.encodeIfPresent(table, forKey: .table)
            try container.encode(rowsPerStatement, forKey: .rowsPerStatement)
        }
    }
}

// MARK: Planning

/// One file's worth of an export: what it reads, and the names it goes by.
struct PGExportPart: Sendable {
    enum Reading: Sendable {
        case relation(PGRelationRef, PGTableQuery?)
        case query(sql: String, database: String)
        case rows(columns: [PGColumn], rows: [PGRow])
    }

    var reading: Reading
    /// The relation it reads, for a file's name; nil for a query or rows.
    var ref: PGRelationRef?
    /// A file's name without a relation: "query", or the rows' name.
    var name: String
    /// What INSERT statements write into when the format names no table.
    var insertTable: String?
}

enum PGExportPlanning {
    static func parts(_ source: PGExportSource) -> [PGExportPart] {
        switch source {
        case .relation(let ref, let query):
            return [PGExportPart(reading: .relation(ref, query), ref: ref, name: ref.name, insertTable: ref.qualifiedName)]
        case .query(let sql, let database):
            return [PGExportPart(reading: .query(sql: sql, database: database), ref: nil, name: "query", insertTable: nil)]
        case .rows(let columns, let rows, let name):
            return [PGExportPart(reading: .rows(columns: columns, rows: rows), ref: nil, name: name.isEmpty ? "rows" : name,
                                 insertTable: PostgresSQL.quoteIdentifier(name.isEmpty ? "my_table" : name))]
        case .relations(let refs):
            // Each relation once, in the order given.
            return refs.reduce(into: [PGRelationRef]()) { list, ref in
                if !list.contains(ref) { list.append(ref) }
            }.map { PGExportPart(reading: .relation($0, nil), ref: $0, name: $0.name, insertTable: $0.qualifiedName) }
        }
    }

    /// The table INSERT statements name: the format's, or the source's own.
    static func insertTable(format: PGExportFormat, fallback: String?) -> String? {
        if case .sqlInserts(let table?, _) = format { return table.qualifiedName }
        return fallback
    }

    static func problem(_ job: PGExportJob) -> String? {
        if case .relations(let refs) = job.source, refs.isEmpty { return "Choose at least one table to export." }
        if case .query(let sql, _) = job.source, sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "The query is empty." }
        switch job.format {
        case .csv(let options):
            if options.delimiter.isEmpty { return "The CSV delimiter can’t be empty." }
            if options.delimiter.contains(where: { $0 == "\"" || $0.isNewline }) { return "The CSV delimiter can’t hold a quote or a line break." }
        case .json:
            break
        case .sqlInserts(let table, _):
            if table == nil, case .query = job.source {
                return "Name the table the INSERT statements write to: a query has no table of its own."
            }
        }
        if parts(job.source).count > 1 {
            switch job.destination {
            case .file: return "Several tables go to a folder, a file for each."
            case .text: return "Several tables can’t be copied as text. Export them to a folder."
            case .folder: break
            }
        }
        return nil
    }

    /// The `COPY … TO STDOUT` options for CSV as these options write it, or nil when COPY can't: a delimiter longer
    /// than one byte, or Windows line endings.
    static func copyOptions(_ options: CSVExportOptions) -> String? {
        guard options.lineEnding == .lf, options.delimiter.utf8.count == 1, let byte = options.delimiter.utf8.first,
              byte >= 0x20 || byte == UInt8(ascii: "\t"), byte < 0x7F, byte != UInt8(ascii: "\\"), byte != UInt8(ascii: "\"") else { return nil }
        let delimiter = byte == UInt8(ascii: "\t") ? "E'\\t'" : PGValues.literal(options.delimiter)
        let null = options.nullStyle == .empty ? "''" : "'null'"
        return "FORMAT csv, HEADER \(options.includesHeader ? "true" : "false"), DELIMITER \(delimiter), NULL \(null)"
    }
}

// MARK: Running

/// Runs one export.
struct PGExportRunner {
    let job: PGExportJob
    let session: any PostgresSession
    let stop: TransferStopSignal
    let services: PGTransferServices
    let fileNameSuffix: String
    var reporter: ProgressReporter
    var report = TransferReport()

    init(job: PGExportJob, session: any PostgresSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
         services: PGTransferServices, fileNameSuffix: String) {
        self.job = job
        self.session = session
        self.stop = stop
        self.services = services
        self.fileNameSuffix = fileNameSuffix
        reporter = ProgressReporter(send: progress)
    }

    private var batchSize: Int { max(job.batchSize, 1) }

    mutating func run() async throws -> TransferReport {
        if let problem = PGExportPlanning.problem(job) { throw TransferError(problem) }
        let clock = ContinuousClock()
        let start = clock.now
        let parts = PGExportPlanning.parts(job.source)
        let several = parts.count > 1
        reporter.progress.expectedDocuments = try await expectedTotal(parts)
        if several { reporter.progress.item = parts.first?.ref?.qualifiedName }
        reporter.reportNow()
        if case .folder(let folder) = job.destination {
            try ExportFolders.make(folder)
            report.output = folder
        }
        let names = PGTransferNames.fileNames(parts.map { ($0.ref, $0.name) })
        for (index, part) in parts.enumerated() {
            if stop.isStopped {
                report.wasStopped = true
                break
            }
            if several {
                reporter.progress.item = part.ref?.qualifiedName
                reporter.report()
            }
            let sink: ExportSink
            switch job.destination {
            case .file(let url): sink = try ExportSink.file(url)
            case .folder(let folder):
                sink = try ExportSink.file(folder.appendingPathComponent(names[index] + fileNameSuffix + "." + job.format.fileExtension, isDirectory: false))
            case .text: sink = ExportSink.text()
            }
            let written: Int?
            do {
                written = try await write(part, to: sink)
            } catch {
                sink.discard()
                throw error
            }
            guard let written else {
                sink.discard()
                report.wasStopped = true
                break
            }
            let text = try sink.finish()
            report.documents += written
            if several { report.parts.append(TransferReport.Part(name: part.ref?.qualifiedName ?? names[index], documents: written)) }
            switch job.destination {
            case .file(let url): report.output = url
            case .text: report.text = text
            case .folder: break
            }
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.item = nil
        reporter.reportNow()
        return report
    }

    /// The rows expected in all, or nil when any count is unknown. A query isn't counted, since counting would run it
    /// twice.
    private func expectedTotal(_ parts: [PGExportPart]) async throws -> Int? {
        var total = 0
        for part in parts {
            switch part.reading {
            case .rows(_, let rows):
                total += rows.count
            case .query:
                return nil
            case .relation(let ref, let query):
                let count: Int?
                if let query, !query.whereClause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    count = try await PGRowEstimates.count(services.countSQL(query), database: ref.database, session: session)
                } else {
                    count = try await PGRowEstimates.rows(of: ref, session: session)
                }
                guard let count else { return nil }
                total += count
            }
        }
        return total
    }

    /// Writes one part. Nil when the export was stopped first.
    private mutating func write(_ part: PGExportPart, to sink: ExportSink) async throws -> Int? {
        let insertTable = PGExportPlanning.insertTable(format: job.format, fallback: part.insertTable)
        switch part.reading {
        case .rows(let columns, let rows):
            var encoder = try PGRowEncoder(format: job.format, columns: columns, insertTable: insertTable)
            encoder.start(into: &sink.buffer)
            for row in rows { encoder.encode(row, into: &sink.buffer) }
            encoder.finish(into: &sink.buffer)
            try sink.flushIfNeeded()
            reporter.progress.documents += rows.count
            reporter.report()
            return rows.count
        case .query(let sql, let database):
            return try await stream(sql, database: database, insertTable: insertTable, into: sink)
        case .relation(let ref, let query):
            let select = query.map(services.selectSQL) ?? "SELECT * FROM " + ref.qualifiedName
            if case .csv(let options) = job.format, let copyOptions = PGExportPlanning.copyOptions(options) {
                let columns = options.fields.isEmpty ? select : "SELECT " + options.fields.map(PostgresSQL.quoteIdentifier).joined(separator: ", ")
                    + " FROM (" + select + ") AS puggledb_export"
                return try await copy("COPY (" + columns + ") TO STDOUT WITH (" + copyOptions + ")", database: ref.database,
                                      hasHeader: options.includesHeader, into: sink)
            }
            return try await stream(select, database: ref.database, insertTable: insertTable, into: sink)
        }
    }

    private struct StreamState {
        var encoder: PGRowEncoder?
        var written = 0
        var reporter: ProgressReporter
    }

    /// Writes a query's rows as they arrive, a batch at a time.
    private mutating func stream(_ sql: String, database: String, insertTable: String?, into sink: ExportSink) async throws -> Int? {
        let box = PGTransferBox(StreamState(reporter: reporter))
        let sinkBox = PGTransferBox(sink)
        let format = job.format
        let stop = stop
        let batchSize = batchSize
        defer { reporter = box.value.reporter }
        do {
            _ = try await PGConnections.with(session, database: database) { connection in
                try await connection.stream(sql, parameters: [], batchSize: batchSize, columns: { columns in
                    let encoder = try PGRowEncoder(format: format, columns: columns, insertTable: insertTable)
                    encoder.start(into: &sinkBox.value.buffer)
                    box.value.encoder = encoder
                }, rows: { rows in
                    for row in rows { box.value.encoder?.encode(row, into: &sinkBox.value.buffer) }
                    try sinkBox.value.flushIfNeeded()
                    box.value.written += rows.count
                    box.value.reporter.progress.documents += rows.count
                    box.value.reporter.report()
                    if stop.isStopped { throw PGTransferStopped() }
                })
            }
        } catch is PGTransferStopped {
            return nil
        }
        if box.value.encoder == nil {
            // A statement that returned no columns (an UPDATE, say) still makes a file: an empty one.
            box.value.encoder = try PGRowEncoder(format: format, columns: [], insertTable: insertTable)
            box.value.encoder?.start(into: &sink.buffer)
        }
        box.value.encoder?.finish(into: &sink.buffer)
        try sink.flushIfNeeded()
        return box.value.written
    }

    private struct CopyState {
        var counter = PGCSVRowCounter()
        var reporter: ProgressReporter
        var base: Int
    }

    /// Writes CSV as the server makes it with `COPY … TO STDOUT`, a chunk at a time.
    private mutating func copy(_ sql: String, database: String, hasHeader: Bool, into sink: ExportSink) async throws -> Int? {
        let box = PGTransferBox(CopyState(reporter: reporter, base: reporter.progress.documents))
        let sinkBox = PGTransferBox(sink)
        let stop = stop
        defer { reporter = box.value.reporter }
        let tag: String
        do {
            tag = try await PGConnections.with(session, database: database) { connection in
                try await connection.copyOut(sql) { chunk in
                    try sinkBox.value.append(chunk)
                    box.value.counter.add(chunk)
                    box.value.reporter.progress.documents = box.value.base + max(box.value.counter.rows - (hasHeader ? 1 : 0), 0)
                    box.value.reporter.report()
                    if stop.isStopped { throw PGTransferStopped() }
                }
            }
        } catch is PGTransferStopped {
            return nil
        }
        let rows = PGResult(commandTag: tag).rowCount ?? max(box.value.counter.rows - (hasHeader ? 1 : 0), 0)
        box.value.reporter.progress.documents = box.value.base + rows
        return rows
    }
}

// MARK: Encoding

/// Writes rows as an export's text, a row at a time, as UTF-8 bytes appended to a buffer: CSV under its header, JSON
/// (an array, or a line per row), or INSERT statements.
struct PGRowEncoder {
    private enum Kind {
        case csv(PGCSVRowWriter)
        case json(lines: Bool, pretty: Bool)
        case inserts(table: String, rowsPerStatement: Int)
    }

    private let kind: Kind
    private let columns: [PGColumn]
    private let jsonKinds: [PGTypeTraits.JSONKind]
    private var written = 0

    /// Throws when a CSV export names a column the result doesn't have.
    init(format: PGExportFormat, columns: [PGColumn], insertTable: String?) throws {
        self.columns = columns
        jsonKinds = columns.map { PGTypeTraits.jsonKind($0.typeOID) }
        switch format {
        case .csv(let options):
            kind = .csv(try PGCSVRowWriter(options: options, columns: columns))
        case .json(let lines, let pretty):
            kind = .json(lines: lines, pretty: pretty)
        case .sqlInserts(_, let rowsPerStatement):
            kind = .inserts(table: insertTable ?? "my_table", rowsPerStatement: max(rowsPerStatement, 1))
        }
    }

    /// What comes before the first row: a CSV header, a JSON array's `[`.
    func start(into buffer: inout [UInt8]) {
        switch kind {
        case .csv(let writer): writer.writeHeader(into: &buffer)
        case .json(let lines, _): if !lines { buffer.append(UInt8(ascii: "[")) }
        case .inserts: break
        }
    }

    mutating func encode(_ row: PGRow, into buffer: inout [UInt8]) {
        defer { written += 1 }
        switch kind {
        case .csv(let writer):
            writer.writeRow(row, into: &buffer)
        case .json(let lines, let pretty):
            if lines {
                writeObject(row, pretty: false, level: 0, into: &buffer)
                buffer.append(UInt8(ascii: "\n"))
            } else {
                if written > 0 { buffer.append(UInt8(ascii: ",")) }
                if pretty { PGJSONWriter.newLine(1, into: &buffer) }
                writeObject(row, pretty: pretty, level: 1, into: &buffer)
            }
        case .inserts(let table, let rowsPerStatement):
            if written % rowsPerStatement == 0 {
                if written > 0 { buffer += Array(";\n".utf8) }
                buffer += Array(("INSERT INTO " + table + " " + PGTransferNames.columnList(columns.map(\.name)) + " VALUES\n  ").utf8)
            } else {
                buffer += Array(",\n  ".utf8)
            }
            buffer.append(UInt8(ascii: "("))
            for (index, column) in columns.enumerated() {
                if index > 0 { buffer += Array(", ".utf8) }
                let value = index < row.count ? row[index] : nil
                buffer += Array(PGLiterals.value(value, oid: column.typeOID, typeName: column.typeName).utf8)
            }
            buffer.append(UInt8(ascii: ")"))
        }
    }

    /// What comes after the last row: a JSON array's `]`, the last INSERT's `;`.
    func finish(into buffer: inout [UInt8]) {
        switch kind {
        case .csv: break
        case .json(let lines, let pretty):
            guard !lines else { return }
            if pretty, written > 0 { buffer.append(UInt8(ascii: "\n")) }
            buffer += Array("]\n".utf8)
        case .inserts:
            if written > 0 { buffer += Array(";\n".utf8) }
        }
    }

    /// A row as a JSON object: numbers and booleans as such, json and jsonb values as JSON, NULL as null, anything
    /// else as a string of its text.
    private func writeObject(_ row: PGRow, pretty: Bool, level: Int, into buffer: inout [UInt8]) {
        guard !columns.isEmpty else {
            buffer += Array("{}".utf8)
            return
        }
        buffer.append(UInt8(ascii: "{"))
        for (index, column) in columns.enumerated() {
            if index > 0 { buffer.append(UInt8(ascii: ",")) }
            if pretty { PGJSONWriter.newLine(level + 1, into: &buffer) }
            PGJSONWriter.string(column.name, into: &buffer)
            buffer.append(UInt8(ascii: ":"))
            if pretty { buffer.append(UInt8(ascii: " ")) }
            let value = index < row.count ? row[index] : nil
            writeValue(value, kind: jsonKinds[index], pretty: pretty, level: level + 1, into: &buffer)
        }
        if pretty { PGJSONWriter.newLine(level, into: &buffer) }
        buffer.append(UInt8(ascii: "}"))
    }

    private func writeValue(_ text: String?, kind: PGTypeTraits.JSONKind, pretty: Bool, level: Int, into buffer: inout [UInt8]) {
        guard let text else {
            buffer += Array("null".utf8)
            return
        }
        switch kind {
        case .number where PGTypeTraits.isJSONNumber(text):
            buffer += Array(text.utf8)
        case .boolean where text == "t" || text == "true":
            buffer += Array("true".utf8)
        case .boolean where text == "f" || text == "false":
            buffer += Array("false".utf8)
        case .json:
            // Written again rather than as it is: a json value keeps the line breaks it was stored with.
            if let value = try? PGJSONParser.parse(text) {
                PGJSONWriter.write(value, pretty: pretty, level: level, into: &buffer)
            } else {
                PGJSONWriter.string(text, into: &buffer)
            }
        default:
            PGJSONWriter.string(text, into: &buffer)
        }
    }
}

/// CSV rows: each value's text as a cell, quoted when it must be, NULL as the options say.
struct PGCSVRowWriter {
    private let options: CSVExportOptions
    /// The result's column for each of the file's columns.
    private let indexes: [Int]
    private let names: [String]
    private let delimiter: [UInt8]
    private let lineEnding: [UInt8]
    private let nullText: String

    init(options: CSVExportOptions, columns: [PGColumn]) throws {
        self.options = options
        if options.fields.isEmpty {
            indexes = Array(columns.indices)
            names = columns.map(\.name)
        } else {
            indexes = try options.fields.map { field in
                guard let index = columns.firstIndex(where: { ScalarName.same($0.name, field) }) else {
                    throw TransferError("\(TransferText.quoted(field)) isn’t one of the result’s columns, so it can’t be exported.")
                }
                return index
            }
            names = options.fields
        }
        delimiter = Array(options.delimiter.utf8)
        lineEnding = options.lineEnding == .crlf ? [UInt8(ascii: "\r"), UInt8(ascii: "\n")] : [UInt8(ascii: "\n")]
        nullText = options.nullStyle == .empty ? "" : "null"
    }

    func writeHeader(into buffer: inout [UInt8]) {
        guard options.includesHeader, !names.isEmpty else { return }
        writeLine(names.map { $0 as String? }, into: &buffer)
    }

    func writeRow(_ row: PGRow, into buffer: inout [UInt8]) {
        writeLine(indexes.map { $0 < row.count ? row[$0] : nil }, into: &buffer)
    }

    private func writeLine(_ cells: [String?], into buffer: inout [UInt8]) {
        for (index, cell) in cells.enumerated() {
            if index > 0 { buffer += delimiter }
            if let cell {
                appendCell(cell, into: &buffer)
            } else {
                buffer += Array(nullText.utf8)
            }
        }
        buffer += lineEnding
    }

    /// A value in quotes (its quotes doubled) when it holds the delimiter, a quote or a line break, starts or ends
    /// with a space, or reads as NULL would (the empty string, or "null"), so it reads back as itself.
    private func appendCell(_ cell: String, into buffer: inout [UInt8]) {
        let utf8 = Array(cell.utf8)
        let needsQuotes = cell == nullText || cell == "\\." || utf8.first == UInt8(ascii: " ") || utf8.last == UInt8(ascii: " ")
            || utf8.contains(where: { $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") })
            || Self.contains(utf8, delimiter)
        guard needsQuotes else {
            buffer += utf8
            return
        }
        buffer.append(UInt8(ascii: "\""))
        for byte in utf8 {
            if byte == UInt8(ascii: "\"") { buffer.append(byte) }
            buffer.append(byte)
        }
        buffer.append(UInt8(ascii: "\""))
    }

    private static func contains(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
        guard let first = part.first, bytes.count >= part.count else { return false }
        if part.count == 1 { return bytes.contains(first) }
        for start in 0...(bytes.count - part.count) where bytes[start] == first && bytes[start..<start + part.count].elementsEqual(part) {
            return true
        }
        return false
    }
}

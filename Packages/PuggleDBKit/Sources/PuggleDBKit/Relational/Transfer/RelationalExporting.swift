import Foundation

/// How an export’s output starts, for rows already at hand: the live preview in the Export sheet.
public enum RelationalExportPreview {
    /// The text the export writes for these rows (the first few of its source) in `format`. `name` names the table
    /// INSERT statements go into when the format doesn’t ("orders" for `INSERT INTO [orders] …`).
    public static func text(columns: [RelationalColumn], rows: [RelationalRow], format: RelationalExportFormat, name: String = "my_table",
                            dialect: any RelationalDialect) -> String {
        let table = RelationalExportPlanning.insertTable(format: format, fallback: RelationalObjectRef(database: "", schema: "", name: name))
        guard var encoder = try? RelationalRowEncoder(format: format, columns: columns, insertTable: table, dialect: dialect) else { return "" }
        var buffer: [UInt8] = []
        encoder.start(into: &buffer)
        for row in rows { encoder.encode(row, into: &buffer) }
        encoder.finish(into: &buffer)
        return String(decoding: buffer, as: UTF8.self)
    }
}

// MARK: Planning

/// One file’s worth of an export: what it reads, and the names it goes by.
struct RelationalExportPart: Sendable {
    enum Reading: Sendable {
        case object(RelationalObjectRef, RelationalTableQuery?)
        case query(sql: String, database: String)
        case rows(columns: [RelationalColumn], rows: [RelationalRow])
    }

    var reading: Reading
    /// The object it reads, for a file’s name; nil for a query or rows.
    var ref: RelationalObjectRef?
    /// A file’s name without an object: "query", or the rows’ name.
    var name: String
    /// What INSERT statements write into when the format names no table.
    var insertTable: RelationalObjectRef?
}

enum RelationalExportPlanning {
    static func parts(_ source: RelationalExportSource) -> [RelationalExportPart] {
        switch source {
        case .object(let ref, let query):
            return [RelationalExportPart(reading: .object(ref, query), ref: ref, name: ref.name, insertTable: ref)]
        case .query(let sql, let database):
            return [RelationalExportPart(reading: .query(sql: sql, database: database), ref: nil, name: "query", insertTable: nil)]
        case .rows(let columns, let rows, let name):
            return [RelationalExportPart(reading: .rows(columns: columns, rows: rows), ref: nil, name: name.isEmpty ? "rows" : name,
                                         insertTable: RelationalObjectRef(database: "", schema: "", name: name.isEmpty ? "my_table" : name))]
        case .objects(let refs):
            // Each object once, in the order given.
            return refs.reduce(into: [RelationalObjectRef]()) { list, ref in
                if !list.contains(ref) { list.append(ref) }
            }.map { RelationalExportPart(reading: .object($0, nil), ref: $0, name: $0.name, insertTable: $0) }
        }
    }

    /// The table INSERT statements name: the format’s, or the source’s own.
    static func insertTable(format: RelationalExportFormat, fallback: RelationalObjectRef?) -> RelationalObjectRef? {
        if case .sqlInserts(let table?, _) = format { return table }
        return fallback
    }

    static func problem(_ job: RelationalExportJob) -> String? {
        if case .objects(let refs) = job.source, refs.isEmpty { return "Choose at least one table to export." }
        if case .query(let sql, _) = job.source, sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "The query is empty." }
        switch job.format {
        case .csv(let options):
            if options.delimiter.isEmpty { return "The CSV delimiter can’t be empty." }
            if options.delimiter.contains(where: { $0 == "\"" || $0.isNewline }) { return "The CSV delimiter can’t hold a quote or a line break." }
        case .json:
            break
        case .sqlInserts(let table, let rowsPerStatement):
            if table == nil, case .query = job.source {
                return "Name the table the INSERT statements write to: a query has no table of its own."
            }
            if rowsPerStatement < 1 { return "Each INSERT statement needs at least one row." }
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
}

// MARK: Running

/// Runs one export.
struct RelationalExportRunner {
    let job: RelationalExportJob
    let session: any RelationalSession
    let stop: TransferStopSignal
    var reporter: ProgressReporter
    var report = TransferReport()

    init(job: RelationalExportJob, session: any RelationalSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.job = job
        self.session = session
        self.stop = stop
        reporter = ProgressReporter(send: progress)
    }

    private var batchSize: Int { max(job.batchSize, 1) }
    private var dialect: any RelationalDialect { session.dialect }

    mutating func run() async throws -> TransferReport {
        if let problem = RelationalExportPlanning.problem(job) { throw TransferError(problem) }
        let clock = ContinuousClock()
        let start = clock.now
        let parts = RelationalExportPlanning.parts(job.source)
        let several = parts.count > 1
        reporter.progress.expectedDocuments = try await expectedTotal(parts)
        if several { reporter.progress.item = parts.first?.ref.map(RelationalTransferNames.display) }
        reporter.reportNow()
        if case .folder(let folder) = job.destination {
            try ExportFolders.make(folder)
            report.output = folder
        }
        let names = RelationalTransferNames.fileNames(parts.map { ($0.ref, $0.name) })
        for (index, part) in parts.enumerated() {
            if stop.isStopped {
                report.wasStopped = true
                break
            }
            let partName = part.ref.map(RelationalTransferNames.display) ?? names[index]
            if several {
                reporter.progress.item = partName
                reporter.report()
            }
            let sink: ExportSink
            switch job.destination {
            case .file(let url): sink = try ExportSink.file(url)
            case .folder(let folder):
                sink = try ExportSink.file(folder.appendingPathComponent(names[index] + job.fileNameSuffix + "." + job.format.fileExtension, isDirectory: false))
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
            if several { report.parts.append(TransferReport.Part(name: partName, documents: written)) }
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

    /// The rows expected in all, or nil when any count is unknown. A query isn’t counted, since counting would run it
    /// twice.
    private func expectedTotal(_ parts: [RelationalExportPart]) async throws -> Int? {
        var total = 0
        for part in parts {
            switch part.reading {
            case .rows(_, let rows):
                total += rows.count
            case .query:
                return nil
            case .object(let ref, let query):
                let count: Int?
                if let query, !query.whereClause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    count = try await RelationalRowCounts.count(dialect.countSQL(query), database: ref.database, session: session)
                } else {
                    count = try await RelationalRowCounts.rows(of: ref, session: session)
                }
                guard let count else { return nil }
                total += count
            }
        }
        return total
    }

    /// Writes one part. Nil when the export was stopped first.
    private mutating func write(_ part: RelationalExportPart, to sink: ExportSink) async throws -> Int? {
        let insertTable = RelationalExportPlanning.insertTable(format: job.format, fallback: part.insertTable)
        switch part.reading {
        case .rows(let columns, let rows):
            var encoder = try RelationalRowEncoder(format: job.format, columns: columns, insertTable: insertTable, dialect: dialect)
            encoder.start(into: &sink.buffer)
            for row in rows { encoder.encode(row, into: &sink.buffer) }
            encoder.finish(into: &sink.buffer)
            try sink.flushIfNeeded()
            reporter.progress.documents += rows.count
            reporter.report()
            return rows.count
        case .query(let sql, let database):
            return try await stream(sql, database: database.isEmpty ? session.defaultDatabase : database, insertTable: insertTable, identity: nil, into: sink)
        case .object(let ref, let query):
            var query = query ?? RelationalTableQuery(object: ref)
            query.object = ref
            var identity: RelationalObjectRef?
            if case .sqlInserts = job.format {
                let insertable = try await insertableColumns(of: ref, query: query)
                query.columns = insertable.columns
                // Statements into another table than the source know nothing of its identity column.
                if insertable.hasIdentity, insertTable == ref { identity = ref }
            }
            return try await stream(dialect.selectSQL(query), database: ref.database, insertTable: insertTable, identity: identity, into: sink)
        }
    }

    /// The columns INSERT statements of a table can write, quoted for the query (those it shows, when it chooses some),
    /// and whether one is an identity column. When the catalog can’t be read, the query’s own columns, as they are.
    private func insertableColumns(of ref: RelationalObjectRef, query: RelationalTableQuery) async throws -> (columns: [String], hasIdentity: Bool) {
        let columns: [RelationalColumnInfo]
        do {
            columns = try await dialect.catalog.columns(of: ref, session: session)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return (query.columns, false)
        }
        let shown = Set(query.columns)
        let insertable = columns.filter { $0.acceptsTransferValues && (shown.isEmpty || shown.contains(dialect.quoteIdentifier($0.name))) }
        guard !insertable.isEmpty else { return (query.columns, false) }
        return (insertable.map { dialect.quoteIdentifier($0.name) }, insertable.contains(where: \.isIdentity))
    }

    private struct StreamState {
        var encoder: RelationalRowEncoder?
        var written = 0
        var reporter: ProgressReporter
    }

    /// Writes a query’s rows as they arrive, a batch at a time. `identity` is the table whose identity values INSERT
    /// statements keep.
    private mutating func stream(_ sql: String, database: String, insertTable: RelationalObjectRef?, identity: RelationalObjectRef?,
                                 into sink: ExportSink) async throws -> Int? {
        let box = RelationalTransferBox(StreamState(reporter: reporter))
        let sinkBox = RelationalTransferBox(sink)
        let format = job.format
        let stop = stop
        let batchSize = batchSize
        let dialect = dialect
        defer { reporter = box.value.reporter }
        do {
            let options = RelationalExecuteOptions(exactNumbers: dialect.asksForExactNumbers())
            _ = try await RelationalConnections.with(session, database: database) { connection in
                try await connection.stream(sql, parameters: [], options: options, batchSize: batchSize, columns: { columns in
                    var encoder = try RelationalRowEncoder(format: format, columns: columns, insertTable: insertTable, dialect: dialect)
                    encoder.keepsIdentity(of: identity)
                    encoder.start(into: &sinkBox.value.buffer)
                    box.value.encoder = encoder
                }, rows: { rows in
                    for row in rows { box.value.encoder?.encode(row, into: &sinkBox.value.buffer) }
                    try sinkBox.value.flushIfNeeded()
                    box.value.written += rows.count
                    box.value.reporter.progress.documents += rows.count
                    box.value.reporter.report()
                    if stop.isStopped { throw RelationalTransferStopped() }
                })
            }
        } catch is RelationalTransferStopped {
            return nil
        }
        if box.value.encoder == nil {
            // A statement that returned no columns (an UPDATE, say) still makes a file: an empty one.
            box.value.encoder = try RelationalRowEncoder(format: format, columns: [], insertTable: insertTable, dialect: dialect)
            box.value.encoder?.start(into: &sink.buffer)
        }
        box.value.encoder?.finish(into: &sink.buffer)
        try sink.flushIfNeeded()
        return box.value.written
    }
}

// MARK: Encoding

/// Writes rows as an export’s text, a row at a time, as UTF-8 bytes appended to a buffer: CSV under its header, JSON (an
/// array, or a line per row), or INSERT statements the dialect writes, a statement per `rowsPerStatement` rows.
struct RelationalRowEncoder {
    private enum Kind {
        case csv(RelationalCSVRowWriter)
        case json(lines: Bool, pretty: Bool)
        case inserts(table: RelationalObjectRef, rowsPerStatement: Int)
    }

    private let kind: Kind
    private let columns: [RelationalColumn]
    private let valueKinds: [RelationalRowsText.ValueKind]
    private let dialect: any RelationalDialect
    private var written = 0
    /// Rows waiting for their INSERT statement.
    private var pending: [RelationalRow] = []
    /// The statements written before the first INSERT and after the last: an identity insert’s.
    private var identityStatements: (enable: [String], disable: [String]) = ([], [])

    /// Throws when a CSV export names a column the result doesn’t have.
    init(format: RelationalExportFormat, columns: [RelationalColumn], insertTable: RelationalObjectRef?, dialect: any RelationalDialect) throws {
        self.columns = columns
        self.dialect = dialect
        valueKinds = columns.map { RelationalRowsText.kind(of: $0.type.category) }
        switch format {
        case .csv(let options):
            kind = .csv(try RelationalCSVRowWriter(options: options, names: columns.map(\.name)))
        case .json(let lines, let pretty):
            kind = .json(lines: lines, pretty: pretty)
        case .sqlInserts(_, let rowsPerStatement):
            kind = .inserts(table: insertTable ?? RelationalObjectRef(database: "", schema: "", name: "my_table"), rowsPerStatement: max(rowsPerStatement, 1))
        }
    }

    /// Writes the kind’s identity insert around INSERT statements, so they keep `table`’s identity values (nil: none).
    mutating func keepsIdentity(of table: RelationalObjectRef?) {
        guard let table, case .inserts = kind else { return }
        identityStatements = RelationalTransferKind(dialect).identityInsertStatements(for: table)
    }

    /// What comes before the first row: a CSV header, a JSON array’s `[`.
    func start(into buffer: inout [UInt8]) {
        switch kind {
        case .csv(let writer): writer.writeHeader(into: &buffer)
        case .json(let lines, _): if !lines { buffer.append(UInt8(ascii: "[")) }
        case .inserts: break
        }
    }

    mutating func encode(_ row: RelationalRow, into buffer: inout [UInt8]) {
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
                if pretty { RelationalJSONWriter.newLine(1, into: &buffer) }
                writeObject(row, pretty: pretty, level: 1, into: &buffer)
            }
        case .inserts(let table, let rowsPerStatement):
            if written == 0 { writeStatements(identityStatements.enable, into: &buffer) }
            pending.append(row)
            if pending.count >= rowsPerStatement { writeInsert(into: table, rowsPerStatement: rowsPerStatement, into: &buffer) }
        }
    }

    /// What comes after the last row: a JSON array’s `]`, the last INSERT statement.
    mutating func finish(into buffer: inout [UInt8]) {
        switch kind {
        case .csv: break
        case .json(let lines, let pretty):
            guard !lines else { return }
            if pretty, written > 0 { buffer.append(UInt8(ascii: "\n")) }
            buffer += Array("]\n".utf8)
        case .inserts(let table, let rowsPerStatement):
            writeInsert(into: table, rowsPerStatement: rowsPerStatement, into: &buffer)
            if written > 0 { writeStatements(identityStatements.disable, into: &buffer) }
        }
    }

    private mutating func writeInsert(into table: RelationalObjectRef, rowsPerStatement: Int, into buffer: inout [UInt8]) {
        guard !pending.isEmpty else { return }
        writeStatements(dialect.insertStatements(into: table, columns: columns, rows: pending, rowsPerStatement: rowsPerStatement), into: &buffer)
        pending.removeAll(keepingCapacity: true)
    }

    /// Statements, each ending with a semicolon and a line break, and the kind’s batch line after each when it has one.
    private func writeStatements(_ statements: [String], into buffer: inout [UInt8]) {
        let separator = RelationalTransferKind(dialect).batchSeparator
        for statement in statements {
            var text = statement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if !text.hasSuffix(";") { text += ";" }
            buffer += Array((text + "\n").utf8)
            if let separator { buffer += Array((separator + "\n").utf8) }
        }
    }

    /// A row as a JSON object: numbers and booleans as such, JSON values as JSON, NULL as null, anything else as a
    /// string of its text.
    private func writeObject(_ row: RelationalRow, pretty: Bool, level: Int, into buffer: inout [UInt8]) {
        guard !columns.isEmpty else {
            buffer += Array("{}".utf8)
            return
        }
        buffer.append(UInt8(ascii: "{"))
        for (index, column) in columns.enumerated() {
            if index > 0 { buffer.append(UInt8(ascii: ",")) }
            if pretty { RelationalJSONWriter.newLine(level + 1, into: &buffer) }
            RelationalJSONWriter.string(column.name, into: &buffer)
            buffer.append(UInt8(ascii: ":"))
            if pretty { buffer.append(UInt8(ascii: " ")) }
            let value = index < row.count ? row[index] : nil
            writeValue(value, kind: valueKinds[index], pretty: pretty, level: level + 1, into: &buffer)
        }
        if pretty { RelationalJSONWriter.newLine(level, into: &buffer) }
        buffer.append(UInt8(ascii: "}"))
    }

    private func writeValue(_ text: String?, kind: RelationalRowsText.ValueKind, pretty: Bool, level: Int, into buffer: inout [UInt8]) {
        guard let text else {
            buffer += Array("null".utf8)
            return
        }
        switch kind {
        case .number where RelationalRowsText.isJSONNumber(text):
            buffer += Array(text.utf8)
        case .boolean where ["t", "true", "1"].contains(text.lowercased()):
            buffer += Array("true".utf8)
        case .boolean where ["f", "false", "0"].contains(text.lowercased()):
            buffer += Array("false".utf8)
        case .json:
            // Written again rather than as it is: a JSON value keeps the line breaks it was stored with.
            if let value = try? RelationalJSONParser.parse(text) {
                RelationalJSONWriter.write(value, pretty: pretty, level: level, into: &buffer)
            } else {
                RelationalJSONWriter.string(text, into: &buffer)
            }
        default:
            RelationalJSONWriter.string(text, into: &buffer)
        }
    }
}

/// CSV rows: each value’s text as a cell, quoted when it must be, NULL as the options say.
struct RelationalCSVRowWriter {
    private let options: CSVExportOptions
    /// The result’s column for each of the file’s columns.
    private let indexes: [Int]
    private let names: [String]
    private let delimiter: [UInt8]
    private let lineEnding: [UInt8]
    private let nullText: String

    init(options: CSVExportOptions, names columnNames: [String]) throws {
        self.options = options
        if options.fields.isEmpty {
            indexes = Array(columnNames.indices)
            names = columnNames
        } else {
            indexes = try options.fields.map { field in
                guard let index = columnNames.firstIndex(of: field) else {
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

    func writeRow(_ row: RelationalRow, into buffer: inout [UInt8]) {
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

    /// A value in quotes (its quotes doubled) when it holds the delimiter, a quote or a line break, starts or ends with
    /// a space, or reads as NULL would (the empty string, or "null"), so it reads back as itself.
    private func appendCell(_ cell: String, into buffer: inout [UInt8]) {
        let utf8 = Array(cell.utf8)
        let needsQuotes = cell == nullText || utf8.first == UInt8(ascii: " ") || utf8.last == UInt8(ascii: " ")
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

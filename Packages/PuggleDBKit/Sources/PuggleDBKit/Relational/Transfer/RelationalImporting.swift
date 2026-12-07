import Foundation

// MARK: Reading

/// Where a row of an import’s file is, as a person would look for it.
enum RelationalImportLocation: Hashable, Sendable {
    /// A CSV record, counted from 1 as a spreadsheet counts rows: the header counts.
    case row(Int)
    /// A JSON Lines value’s first line.
    case line(Int)
    /// An item of a JSON array.
    case item(Int)

    var description: String {
        switch self {
        case .row(let number): "row " + TransferText.number(number)
        case .line(let number): "line " + TransferText.number(number)
        case .item(let number): "item " + TransferText.number(number)
        }
    }
}

/// One thing read from an import’s file.
enum RelationalImportItem {
    /// A row’s values by the file’s columns, nil for NULL.
    case row([String?], location: RelationalImportLocation)
    case failure(TransferIssue)
}

/// Reads an import’s file a row at a time: CSV records (a quoted cell is never NULL; an unquoted one is when it’s the NULL
/// text), or JSON objects, an array’s items or one after another, by their keys. Text is UTF-8 unless a byte-order mark
/// says UTF-16.
struct RelationalImportReader {
    // One of the two, mutated where it’s kept: a copy would copy its buffer.
    private var csv: CSVRecordReader?
    private var json: JSONValueSplitter?
    private var nullText = ""
    private var hasHeader = false
    /// The file’s columns: a CSV header’s names (`column1`, `column2`… without one), a JSON file’s keys as they’re first
    /// found.
    private(set) var columns: [String]
    private var columnIndex: [String: Int]
    /// The CSV delimiter in use; empty for JSON.
    private(set) var delimiter = ""
    /// The last JSON object read, for typing its values and for JSON columns.
    private(set) var lastJSON: [RelationalJSONMember] = []

    /// Opens the file. `columns` are the file’s columns found by a scan; nil reads a CSV header’s, or for JSON finds them
    /// as they come.
    init(_ url: URL, format: RelationalImportFormat, columns: [String]?, chunkSize: Int) throws {
        let text = TextChunkSource(try FileChunkSource(url: url, chunkSize: chunkSize))
        switch format {
        case .csv(let delimiter, let hasHeader, let nullText):
            let found = delimiter.isEmpty
                ? try CSVDelimiterDetection.detect(in: .file(url), skippedLines: 0, qualifier: "\"", chunkSize: chunkSize)
                : delimiter
            var reader = CSVRecordReader(text, delimiter: found, qualifier: "\"")
            var names = columns ?? []
            if hasHeader, let header = try reader.next(), columns == nil {
                names = Self.columnNames(header.isBlank ? [] : header.cells)
            }
            csv = reader
            self.delimiter = found
            self.nullText = nullText
            self.hasHeader = hasHeader
            self.columns = names
        case .json:
            json = JSONValueSplitter(text)
            self.columns = columns ?? []
        }
        columnIndex = Dictionary(self.columns.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// A header’s names, trimmed: an empty one is `column<n>`, and one used before gets `_2`, `_3`…
    static func columnNames(_ header: [String]) -> [String] {
        var used = Set<String>()
        return header.enumerated().map { index, cell in
            let trimmed = cell.trimmingCharacters(in: .whitespacesAndNewlines)
            return CSVColumnNames.claim(trimmed.isEmpty ? placeholder(index) : trimmed, in: &used)
        }
    }

    static func placeholder(_ index: Int) -> String { "column\(index + 1)" }

    var consumed: Int64 { csv?.consumed ?? json?.consumed ?? 0 }
    var total: Int64? { csv?.total ?? json?.total }

    /// The next row, a failure, or nil at the end. With `growing`, a CSV file without a header gains a column for each
    /// cell past the ones it has, and a JSON file one for each new key; otherwise those are left out.
    mutating func next(growing: Bool = false) throws -> RelationalImportItem? {
        if csv != nil {
            while let record = try csv?.next() {
                if record.isBlank { continue }
                let location = RelationalImportLocation.row(record.row)
                if record.hasUnclosedQuote {
                    return .failure(TransferIssue(location: location.description, message: "A quoted cell never closes, so this row runs to the end of the file."))
                }
                if record.hasInvalidText {
                    return .failure(TransferIssue(location: location.description,
                                                  message: "This row isn’t UTF-8 text. Save the file as UTF-8 (or UTF-16 with a byte-order mark) and import it again."))
                }
                if hasHeader, record.cells.count > columns.count {
                    let message = "This row has \(record.cells.count) cells, more than the \(columns.count) columns."
                    return .failure(TransferIssue(location: location.description, message: message))
                }
                if growing, record.cells.count > columns.count {
                    for index in columns.count..<record.cells.count { add(Self.placeholder(index)) }
                }
                var values = [String?](repeating: nil, count: columns.count)
                for index in 0..<min(record.cells.count, columns.count) {
                    let quoted = index < record.quoted.count && record.quoted[index]
                    values[index] = !quoted && record.cells[index] == nullText ? nil : record.cells[index]
                }
                return .row(values, location: location)
            }
            return nil
        }
        guard let value = try json?.next() else { return nil }
        let location: RelationalImportLocation = value.isArrayItem ? .item(value.number) : .line(value.line)
        let parsed: RelationalJSONValue
        do {
            parsed = try RelationalJSONParser.parse(value.bytes)
        } catch {
            let line = value.line + error.line - 1
            let column = error.line == 1 ? value.column + error.column - 1 : error.column
            let message = value.isArrayItem ? "Line \(TransferText.number(line)), column \(column): \(error.message)." : "Column \(column): \(error.message)."
            return .failure(TransferIssue(location: (value.isArrayItem ? location : .line(line)).description, message: message))
        }
        guard case .object(let members) = parsed else {
            let shown = String(decoding: value.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(TransferIssue(location: location.description, message: "Found \(TransferText.quoted(shown)) where an object should be."))
        }
        var values = [String?](repeating: nil, count: columns.count)
        for member in members {
            if columnIndex[member.key] == nil, growing {
                add(member.key)
                values.append(nil)
            }
            guard let index = columnIndex[member.key] else { continue }
            values[index] = member.value.columnText
        }
        lastJSON = members
        return .row(values, location: location)
    }

    private mutating func add(_ column: String) {
        columnIndex[column] = columns.count
        columns.append(column)
    }
}

/// The start of an import’s file: its columns, its first rows, and what each column’s values were found to be.
struct RelationalImportScan {
    var columns: [String]
    var rows: [RelationalRow]
    var guessers: [RelationalTypeGuesser]
    var delimiter: String

    /// Reads up to `limit` rows, keeping the first `keeping` of them.
    static func read(_ url: URL, format: RelationalImportFormat, limit: Int, keeping: Int, maxFractionDigits: Int, chunkSize: Int) throws -> RelationalImportScan {
        var reader = try RelationalImportReader(url, format: format, columns: nil, chunkSize: chunkSize)
        var rows: [RelationalRow] = []
        var guessers: [RelationalTypeGuesser] = []
        var read = 0
        var isJSON = false
        if case .json = format { isJSON = true }
        while read < limit, let item = try reader.next(growing: true) {
            read += 1
            guard case .row(let values, _) = item else { continue }
            while guessers.count < reader.columns.count { guessers.append(RelationalTypeGuesser(maxFractionDigits: maxFractionDigits)) }
            if isJSON {
                for member in reader.lastJSON {
                    if let index = reader.columns.firstIndex(of: member.key) { guessers[index].add(json: member.value) }
                }
            } else {
                for (index, value) in values.enumerated() {
                    if let value { guessers[index].add(value) }
                }
            }
            if rows.count < keeping { rows.append(values) }
        }
        while guessers.count < reader.columns.count { guessers.append(RelationalTypeGuesser(maxFractionDigits: maxFractionDigits)) }
        let width = reader.columns.count
        return RelationalImportScan(columns: reader.columns, rows: rows.map { $0 + [String?](repeating: nil, count: max(width - $0.count, 0)) },
                                    guessers: guessers, delimiter: reader.delimiter)
    }

    static func preview(of url: URL, format: RelationalImportFormat, rows: Int, kind: RelationalTransferKind, chunkSize: Int) throws -> RelationalImportPreview {
        let scan = try read(url, format: format, limit: max(rows, RelationalImportJob.scanLimit), keeping: max(rows, 0), maxFractionDigits: kind.maxFractionDigits,
                            chunkSize: chunkSize)
        let columns = scan.columns.indices.map { index in
            let guess = scan.guessers[index].guess
            return RelationalImportPreview.Column(name: scan.columns[index], guessedType: kind.typeName(for: guess), category: guess.category)
        }
        return RelationalImportPreview(columns: columns, rows: scan.rows, delimiter: scan.delimiter)
    }
}

// MARK: Columns

/// Which of the file’s columns go into which of the table’s, in the order the table’s columns are written.
struct RelationalImportPlan {
    struct Column {
        var fileIndex: Int
        var info: RelationalColumnInfo
    }

    var columns: [Column]

    /// - Parameters:
    ///   - table: the table’s columns, in order.
    ///   - mapping: the job’s mapping: by position, nil to skip; empty for by name, then by position.
    static func make(fileColumns: [String], table: [RelationalColumnInfo], mapping: [String?], target: RelationalObjectRef) throws -> RelationalImportPlan {
        let writable = table.filter(\.acceptsTransferValues)
        let byName = Dictionary(table.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let name = RelationalTransferNames.display(target)
        var pairs: [(Int, RelationalColumnInfo)] = []
        if !mapping.isEmpty {
            for (index, columnName) in mapping.enumerated() {
                guard let columnName else { continue }
                guard let column = byName[columnName] else {
                    throw TransferError("\(TransferText.quoted(columnName)) isn’t a column of \(name).")
                }
                guard column.acceptsTransferValues else {
                    throw TransferError("\(TransferText.quoted(columnName)) is \(column.unwritableKind) of \(name), so it can’t be written.")
                }
                pairs.append((index, column))
            }
        } else {
            for (index, fileColumn) in fileColumns.enumerated() {
                if let column = writable.first(where: { $0.name == fileColumn }) {
                    pairs.append((index, column))
                    continue
                }
                let matches = writable.filter { $0.name.lowercased() == fileColumn.lowercased() }
                if matches.count == 1 { pairs.append((index, matches[0])) }
            }
            if pairs.isEmpty {
                // By position, among the columns that take values and aren’t numbered by the server.
                let positional = writable.filter { !$0.isIdentity }
                pairs = (0..<min(fileColumns.count, positional.count)).map { ($0, positional[$0]) }
            }
        }
        var seen = Set<String>()
        for (_, column) in pairs where !seen.insert(column.name).inserted {
            throw TransferError("Two of the file’s columns go into \(TransferText.quoted(column.name)). Choose one of them.")
        }
        guard !pairs.isEmpty else {
            throw TransferError("None of the file’s columns go into a column of \(name).")
        }
        return RelationalImportPlan(columns: pairs.map { Column(fileIndex: $0.0, info: $0.1) })
    }

    /// A row’s values in the plan’s order: NULL for a column the row doesn’t have. From a JSON file, a value going into a
    /// JSON column is its JSON text (a string in its quotes).
    func values(_ row: [String?], json: [RelationalJSONMember]?, fileColumns: [String]) -> [String?] {
        columns.map { column in
            guard column.fileIndex < row.count, let value = row[column.fileIndex] else { return nil }
            guard let json, column.info.type.category == .json,
                  let member = json.last(where: { $0.key == fileColumns[column.fileIndex] })?.value else { return value }
            return String(decoding: RelationalJSONWriter.bytes(member, pretty: false), as: UTF8.self)
        }
    }

    /// The columns as a result’s columns, for the dialect’s INSERT statements.
    var resultColumns: [RelationalColumn] {
        columns.map { RelationalColumn(name: $0.info.name, type: $0.info.type) }
    }

    var infos: [RelationalColumnInfo] { columns.map(\.info) }
}

// MARK: Running

/// Runs one import.
struct RelationalImportRunner {
    let job: RelationalImportJob
    let session: any RelationalSession
    let stop: TransferStopSignal
    let chunkSize: Int
    var reporter: ProgressReporter
    var report = TransferReport()
    /// How the rows go in, once the table is there.
    private var sending = RelationalImportSending()
    /// The current batch’s issues, each with its place in the file, so the report lists them in the file’s order however
    /// they were found (a value checked before its batch is sent, a row the server refused).
    private var batchIssues: [(place: Int, issue: TransferIssue)] = []

    /// The most rows one INSERT statement holds (T-SQL’s table value constructors stop at 1,000).
    static let maxRowsPerStatement = 1000
    /// About the most bytes of values one INSERT statement holds.
    static let maxStatementBytes = 4 << 20

    private var dialect: any RelationalDialect { session.dialect }
    private var kind: RelationalTransferKind { RelationalTransferKind(session.dialect) }

    init(job: RelationalImportJob, session: any RelationalSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
         chunkSize: Int) {
        self.job = job
        self.session = session
        self.stop = stop
        self.chunkSize = chunkSize
        reporter = ProgressReporter(send: progress)
    }

    /// A row on its way in.
    private struct PendingRow {
        var values: [String?]
        var location: RelationalImportLocation
        /// Its place in the file, counted from the first.
        var place: Int
        /// Bytes of its values, for keeping statements small.
        var size: Int
    }

    /// A new table’s column whose type the import guessed, and may widen.
    private struct Widening {
        var guesser: RelationalTypeGuesser
        var typeName: String
    }

    /// A guessed column a batch needs wider: as it is in the table, the type it needs, and the first value that didn’t
    /// fit, with its place in the file.
    private struct ColumnChange {
        var old: RelationalColumnInfo
        var typeName: String
        var category: RelationalValueCategory
        var value: String
        var location: RelationalImportLocation
    }

    /// The table this import made: its columns in order, with the types the import wrote and has widened them to since.
    /// Empty when it imports into a table that was there.
    private var madeColumns: [RelationalColumnDraft] = []

    /// The prefix of the table an import makes when it makes its new table again to widen a column.
    static let remakePrefix = "puggledb_rebuild_"

    mutating func run() async throws -> TransferReport {
        if session.isReadOnly { throw DatabaseError.readOnly }
        let needsSchema = dialect.capabilities.contains(.schemas)
        guard !job.target.name.isEmpty, !job.target.database.isEmpty, !needsSchema || !job.target.schema.isEmpty else {
            throw TransferError("Choose a table to import into.")
        }
        let clock = ContinuousClock()
        let start = clock.now
        // The file is read before anything changes, so a file that can’t be read changes nothing.
        let scan = try RelationalImportScan.read(job.file, format: job.format, limit: RelationalImportJob.scanLimit, keeping: 0,
                                                 maxFractionDigits: kind.maxFractionDigits, chunkSize: chunkSize)
        var reader = try RelationalImportReader(job.file, format: job.format, columns: scan.columns, chunkSize: chunkSize)
        var table: [RelationalColumnInfo]
        var createColumns: [RelationalImportJob.Column] = []
        var widenings: [String: Widening] = [:]
        if job.createsTable {
            (createColumns, widenings) = try newTableColumns(scan)
            if try await tableExists() {
                throw TransferError("\(RelationalTransferNames.display(job.target)) is already there. Import into it, or choose another name for the new table.")
            }
            table = createColumns.enumerated().map { index, column in
                let category = widenings[column.name]?.guesser.guess.category ?? .other
                return RelationalColumnInfo(name: column.name, position: index + 1, type: RelationalColumnType(name: column.type, category: category))
            }
        } else {
            table = try await existingColumns()
        }
        var plan = try RelationalImportPlan.make(fileColumns: scan.columns, table: table, mapping: job.mapping, target: job.target)
        reporter.progress.expectedBytes = reader.total
        reporter.reportNow()

        let transactionalDDL = dialect.capabilities.contains(.transactionalDDL)
        var created = false
        do {
            try await RelationalConnections.with(session, database: job.target.database) { connection in
                do {
                    if transactionalDDL { _ = try await connection.execute(dialect.transactionVerbs.begin) }
                    if job.createsTable {
                        let drafts = createColumns.map { RelationalColumnDraft(name: $0.name, type: $0.type, isNullable: true) }
                        try await RelationalConnections.run(dialect.createTable(job.target, columns: drafts, comment: ""), on: connection)
                        created = true
                        madeColumns = drafts
                        table = try await createdColumns(table, on: connection)
                        plan = try RelationalImportPlan.make(fileColumns: scan.columns, table: table, mapping: job.mapping, target: job.target)
                    }
                    if transactionalDDL {
                        if job.truncatesFirst { try await empty(on: connection) }
                    } else {
                        _ = try await connection.execute(dialect.transactionVerbs.begin)
                        // A TRUNCATE would commit, as a structure change does (MySQL): the rows are deleted in the import’s
                        // transaction instead, so an import that fails leaves them.
                        if job.truncatesFirst {
                            let tables = job.emptiesTogether.isEmpty ? [job.target] : job.emptiesTogether
                            if let kind = dialect as? any RelationalKindImporting {
                                try await kind.importEmptying(tables, on: connection)
                            } else {
                                try await RelationalConnections.run(tables.map { "DELETE FROM " + dialect.qualifiedName($0) }, on: connection)
                            }
                        }
                    }
                    try await load(&reader, plan: &plan, widenings: &widenings, fileColumns: scan.columns, on: connection)
                    _ = try await connection.execute(dialect.transactionVerbs.commit)
                } catch {
                    await RelationalConnections.rollBack(connection, dialect: dialect)
                    throw staying(error)
                }
            }
        } catch {
            if created, !transactionalDDL { await dropCreatedTable() }
            throw error
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.bytes = reader.consumed
        reporter.reportNow()
        return report
    }

    // MARK: The table

    /// A new table’s columns: the job’s, or the file’s with their guessed types; and the ones whose type is the guess,
    /// which may widen.
    private func newTableColumns(_ scan: RelationalImportScan) throws -> ([RelationalImportJob.Column], [String: Widening]) {
        let guessed = scan.columns.indices.map { RelationalImportJob.Column(name: scan.columns[$0], type: kind.typeName(for: scan.guessers[$0].guess)) }
        let columns = job.createColumns.isEmpty ? guessed : job.createColumns
        guard !columns.isEmpty else { throw TransferError("The file has no columns to make the new table from.") }
        var seen = Set<String>()
        for column in columns {
            if column.name.trimmingCharacters(in: .whitespaces).isEmpty { throw TransferError("Each of the new table’s columns needs a name.") }
            if column.type.trimmingCharacters(in: .whitespaces).isEmpty { throw TransferError("Choose a type for \(TransferText.quoted(column.name)).") }
            if !seen.insert(column.name.lowercased()).inserted {
                throw TransferError("Two of the new table’s columns are named \(TransferText.quoted(column.name)). Give one of them another name.")
            }
        }
        // The job’s columns are the file’s in order when there are as many; otherwise they match by name.
        var widenings: [String: Widening] = [:]
        let byPosition = columns.count == scan.columns.count
        for (index, name) in scan.columns.enumerated() {
            let column = byPosition ? columns[index] : columns.first(where: { $0.name == name })
            guard let column, guessed[index].type.lowercased() == column.type.lowercased() else { continue }
            widenings[column.name] = Widening(guesser: scan.guessers[index], typeName: column.type)
        }
        return (columns, widenings)
    }

    private func tableExists() async throws -> Bool {
        do {
            return !(try await dialect.catalog.columns(of: job.target, session: session)).isEmpty
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return false
        }
    }

    private func existingColumns() async throws -> [RelationalColumnInfo] {
        let missing = TransferError("\(RelationalTransferNames.display(job.target)) isn’t there. Choose a table that is, or create it from the file.")
        let columns: [RelationalColumnInfo]
        do {
            columns = try await dialect.catalog.columns(of: job.target, session: session)
        } catch let error where RelationalTransferErrors.isServerRefusal(error) {
            throw missing
        }
        guard !columns.isEmpty else { throw missing }
        return columns
    }

    /// The new table’s columns as the server describes them, read on the import’s own connection (the table isn’t
    /// committed yet, so another connection would wait for it).
    private func createdColumns(_ planned: [RelationalColumnInfo], on connection: any RelationalConnection) async throws -> [RelationalColumnInfo] {
        let sql = "SELECT " + planned.map { dialect.quoteIdentifier($0.name) }.joined(separator: ", ") + " FROM " + dialect.qualifiedName(job.target) + " WHERE 1 = 0"
        let described = try await connection.execute(sql).first(where: \.hasResultSet)?.columns ?? []
        return planned.map { column in
            guard let found = described.first(where: { $0.name == column.name }) else { return column }
            var column = column
            // The guessed category stays when the server says less.
            column.type = RelationalColumnType(name: found.type.name.isEmpty ? column.type.name : found.type.name,
                                               category: found.type.category == .other ? column.type.category : found.type.category,
                                               enumLabels: found.type.enumLabels, elementName: found.type.elementName, nativeID: found.type.nativeID)
            return column
        }
    }

    /// Empties the table in the import’s transaction: the kind’s own way when it has one (Amazon Redshift’s TRUNCATE
    /// would commit the transaction, so it deletes the rows), else TRUNCATE, or DELETE where a foreign key keeps TRUNCATE
    /// from it.
    private func empty(on connection: any RelationalConnection) async throws {
        if let kind = dialect as? any RelationalKindImporting {
            try await kind.importEmptying(job.emptiesTogether.isEmpty ? [job.target] : job.emptiesTogether, on: connection)
            return
        }
        do {
            try await RelationalConnections.run(dialect.truncate([job.target], options: []), on: connection)
        } catch let error where RelationalTransferErrors.isServerRefusal(error) {
            try await checkTransaction(on: connection, after: error)
            _ = try await connection.execute("DELETE FROM " + dialect.qualifiedName(job.target))
        }
    }

    private func dropCreatedTable() async {
        _ = try? await session.withConnection(to: job.target.database) { connection in
            try await RelationalConnections.run(dialect.drop(.object(job.target, .table), cascade: false), on: connection)
        }
    }

    // MARK: Rows

    /// Reads the rest of the file a batch at a time, checking each value, widening guessed columns that need it, and
    /// sends each batch the way the job says.
    private mutating func load(_ reader: inout RelationalImportReader, plan: inout RelationalImportPlan, widenings: inout [String: Widening],
                               fileColumns: [String], on connection: any RelationalConnection) async throws {
        if let kind = dialect as? any RelationalKindImporting {
            sending = try await kind.importSending(job, columns: plan.infos, session: session, on: connection)
        } else if job.method == .bulkLoad, let found = RelationalTransferKind.bulkLoader(for: session), found.transferRefusal(for: plan.infos) == nil {
            sending.loader = found
        }
        let loader = sending.loader
        let identity = plan.columns.contains { $0.info.isIdentity } && loader == nil
        let identityStatements: (enable: [String], disable: [String]) = identity ? kind.identityInsertStatements(for: job.target) : ([], [])
        try await RelationalConnections.run(identityStatements.enable, on: connection)
        var isJSON = false
        if case .json = job.format { isJSON = true }
        let batchSize = max(job.batchSize, 1)
        var finished = false
        var place = 0
        while !finished {
            var batch: [PendingRow] = []
            var changed: [Int: ColumnChange] = [:]
            while batch.count < batchSize {
                guard let item = try reader.next() else {
                    finished = true
                    break
                }
                place += 1
                switch item {
                case .row(let row, let location):
                    let values = plan.values(row, json: isJSON ? reader.lastJSON : nil, fileColumns: fileColumns)
                    if let problem = check(values, at: location, plan: plan, widenings: &widenings, changed: &changed, json: isJSON ? reader.lastJSON : nil,
                                           fileColumns: fileColumns) {
                        fail(place, TransferIssue(location: location.description, message: problem))
                        continue
                    }
                    batch.append(PendingRow(values: values, location: location, place: place, size: values.reduce(0) { $0 + ($1?.utf8.count ?? 4) }))
                case .failure(let issue):
                    fail(place, issue)
                }
            }
            if !changed.isEmpty { try await widen(changed, plan: &plan, on: connection) }
            if !batch.isEmpty {
                if let loader {
                    try await bulkLoad(batch[...], loader: loader, plan: plan, on: connection)
                } else {
                    try await insert(batch, plan: plan, on: connection)
                }
            }
            for found in batchIssues.sorted(by: { $0.place < $1.place }) { report.record(found.issue) }
            batchIssues = []
            try Task.checkCancellation()
            reporter.progress.bytes = reader.consumed
            reporter.progress.documents = report.documents + report.failed
            reporter.report()
            if !finished, stop.isStopped {
                report.wasStopped = true
                break
            }
        }
        try await RelationalConnections.run(identityStatements.disable, on: connection)
    }

    /// Why a row can’t go in, checked before it’s sent: a value a column’s type can’t hold. A guessed column is widened
    /// instead (noted in `changed` with the first value that needed it, made before the batch is sent).
    private func check(_ values: [String?], at location: RelationalImportLocation, plan: RelationalImportPlan, widenings: inout [String: Widening],
                       changed: inout [Int: ColumnChange], json: [RelationalJSONMember]?, fileColumns: [String]) -> String? {
        var problems: [String] = []
        for (index, column) in plan.columns.enumerated() {
            guard let value = values[index] else { continue }
            if var widening = widenings[column.info.name] {
                let before = widening.guesser.guess
                if let json, let member = json.last(where: { $0.key == fileColumns[column.fileIndex] })?.value {
                    widening.guesser.add(json: member)
                } else {
                    widening.guesser.add(value)
                }
                let after = widening.guesser.guess
                if after != before {
                    let name = kind.typeName(for: after)
                    if name.lowercased() != widening.typeName.lowercased() {
                        if var change = changed[index] {
                            change.typeName = name
                            change.category = after.category
                            changed[index] = change
                        } else {
                            changed[index] = ColumnChange(old: column.info, typeName: name, category: after.category, value: value, location: location)
                        }
                        widening.typeName = name
                    }
                }
                widenings[column.info.name] = widening
                continue
            }
            if let problem = dialect.values.problem(with: value, for: column.info.type) {
                problems.append(TransferText.quoted(column.info.name) + ": " + problem)
            }
        }
        return problems.isEmpty ? nil : problems.joined(separator: " ")
    }

    /// Widens guessed columns before the rows that need it are sent, one at a time, each change given the table as the
    /// ones before it left it: a kind that makes the table again to change a column's type (Amazon Redshift, where ALTER
    /// COLUMN can't) makes it with the columns already widened, not as they were. A kind that writes nothing for the
    /// change (SQLite changes a type only by making the table again) gets the import's own remake (`remaking`). A column
    /// counts as widened only once statements for it have run: with none to run, the import stops, as its rows would go
    /// in changed (SQLite would keep "007" as 7 in an INTEGER column). Where structure changes aren’t transactional (MySQL
    /// commits what came before an ALTER TABLE), the import’s transaction starts again after them, so the rows after it
    /// still go in together.
    private mutating func widen(_ changed: [Int: ColumnChange], plan: inout RelationalImportPlan, on connection: any RelationalConnection) async throws {
        for (index, change) in changed.sorted(by: { $0.key < $1.key }) {
            let name = change.old.name
            let draft = RelationalColumnDraft(name: name, type: change.typeName, isNullable: true)
            var statements = dialect.alterColumn(change.old, to: draft, in: madeDetails(plan))
            if statements.isEmpty { statements = remaking(name, as: change.typeName) }
            guard !statements.isEmpty else { throw TransferError(cantWiden(change)) }
            try await RelationalConnections.run(statements, on: connection)
            plan.columns[index].info.type = RelationalColumnType(name: change.typeName, category: change.category)
            if let made = madeColumns.firstIndex(where: { $0.name == name }) { madeColumns[made].type = change.typeName }
        }
        if !dialect.capabilities.contains(.transactionalDDL), await connection.transactionStatus == .idle {
            _ = try await connection.execute(dialect.transactionVerbs.begin)
        }
    }

    /// The table the import made, for a change to one of its columns: every column in order with the type the import
    /// wrote or has widened it to, nullable as the import makes them all.
    private func madeDetails(_ plan: RelationalImportPlan) -> RelationalTableDetails {
        let columns = madeColumns.isEmpty ? plan.infos : madeColumns.enumerated().map { offset, made in
            let category = plan.infos.first { $0.name == made.name }?.type.category ?? .other
            return RelationalColumnInfo(name: made.name, position: offset + 1, type: RelationalColumnType(name: made.type, category: category))
        }
        return RelationalTableDetails(object: RelationalObject(ref: job.target, kind: .table), columns: columns)
    }

    /// The import's own way to widen `column` to `type`, for a kind whose `alterColumn` writes nothing for it: its new table
    /// made again inside the import's transaction, in the kind's own words. A copy with every column in order as the
    /// import made them, `column` as `type`; the rows copied into it by name; the table dropped; the copy given its name.
    /// Only for a table this import made in its transaction, which has no keys, indexes, triggers or views on it yet, from
    /// the import's own list of its columns. None when the kind's structure changes aren't transactional, or it can't write
    /// one of the steps.
    private func remaking(_ column: String, as type: String) -> [String] {
        guard job.createsTable, !madeColumns.isEmpty, dialect.capabilities.contains(.transactionalDDL) else { return [] }
        let copy = RelationalObjectRef(database: job.target.database, schema: job.target.schema,
                                       name: Self.remakeName(job.target.name, maxBytes: dialect.ddlOptions.maxIdentifierLength))
        let columns = madeColumns.map { made in
            guard made.name == column else { return made }
            var widened = made
            widened.type = type
            return widened
        }
        let create = dialect.createTable(copy, columns: columns, comment: "")
        let drop = dialect.drop(.object(job.target, .table), cascade: false)
        let rename = dialect.rename(copy, kind: .table, to: job.target.name)
        guard !create.isEmpty, !drop.isEmpty, !rename.isEmpty else { return [] }
        let names = columns.map { dialect.quoteIdentifier($0.name) }.joined(separator: ", ")
        return create + ["INSERT INTO " + dialect.qualifiedName(copy) + " (" + names + ") SELECT " + names + " FROM " + dialect.qualifiedName(job.target)]
            + drop + rename
    }

    /// The name of the copy a remake makes: `puggledb_rebuild_` and the table's name, cut to `maxBytes` bytes of UTF-8
    /// at a character's end.
    static func remakeName(_ name: String, maxBytes: Int) -> String {
        var result = remakePrefix
        for character in name {
            guard result.utf8.count + String(character).utf8.count <= max(maxBytes, remakePrefix.utf8.count + 1) else { break }
            result.append(character)
        }
        return result
    }

    /// Why the import stopped when nothing could widen a column: the column, its type, the value that didn't fit and
    /// where, and the type it needed.
    private func cantWiden(_ change: ColumnChange) -> String {
        let type = madeColumns.first { $0.name == change.old.name }?.type ?? change.old.type.name
        return TransferText.quoted(change.old.name) + " is " + type + ", which can’t hold " + TransferText.quoted(change.value) + " (" + change.location.description
            + "), and the column couldn’t be changed to " + change.typeName + " inside the import, so it stopped"
            + (sending.rowsStayBecause == nil ? " and nothing was imported." : ".")
    }

    /// Sends rows as INSERT statements of many rows each. When one fails, its rows go in one at a time, so only the rows
    /// the server refuses are left out, each an issue.
    private mutating func insert(_ batch: [PendingRow], plan: RelationalImportPlan, on connection: any RelationalConnection) async throws {
        let perStatement = min(max(job.batchSize, 1), max(sending.rowsPerStatement, 1))
        var start = 0
        while start < batch.count {
            var end = start
            var bytes = 0
            while end < batch.count, end - start < perStatement, end == start || bytes + batch[end].size <= Self.maxStatementBytes {
                bytes += batch[end].size
                end += 1
            }
            let chunk = batch[start..<end]
            start = end
            do {
                try await execute(chunk.map(\.values), plan: plan, on: connection)
            } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                try await checkTransaction(on: connection, after: error)
                guard chunk.count > 1 else {
                    fail(chunk[chunk.startIndex], error)
                    continue
                }
                for index in chunk.indices {
                    do {
                        try await execute([chunk[index].values], plan: plan, on: connection)
                    } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                        try await checkTransaction(on: connection, after: error)
                        fail(chunk[index], error)
                        continue
                    }
                    report.documents += 1
                    try await checkTransaction(on: connection, sent: chunk[index...index])
                }
                continue
            }
            report.documents += chunk.count
            try await checkTransaction(on: connection, sent: chunk)
        }
    }

    private func execute(_ rows: [RelationalRow], plan: RelationalImportPlan, on connection: any RelationalConnection) async throws {
        let statements = dialect.insertStatements(into: job.target, columns: plan.resultColumns, rows: rows, rowsPerStatement: rows.count)
        try await RelationalConnections.run(statements, on: connection)
    }

    /// Sends rows with the bulk loader. When a load fails, its rows are loaded again in halves, down to single rows, so
    /// only the rows the server refuses are left out, each an issue.
    private mutating func bulkLoad(_ rows: ArraySlice<PendingRow>, loader: any RelationalBulkLoading, plan: RelationalImportPlan,
                                   on connection: any RelationalConnection) async throws {
        do {
            let stream = RelationalRowChannel.stream(of: rows.map(\.values), batchSize: rows.count)
            let loaded = try await loader.load(stream, into: job.target, columns: plan.infos, on: connection)
            report.documents += loaded
        } catch let error where RelationalTransferErrors.isServerRefusal(error) {
            try await checkTransaction(on: connection, after: error)
            guard rows.count > 1 else {
                if let row = rows.first { fail(row, error) }
                return
            }
            let middle = rows.startIndex + rows.count / 2
            try await bulkLoad(rows[rows.startIndex..<middle], loader: loader, plan: plan, on: connection)
            try await bulkLoad(rows[middle..<rows.endIndex], loader: loader, plan: plan, on: connection)
            return
        }
        try await checkTransaction(on: connection, sent: rows)
    }

    private mutating func fail(_ row: PendingRow, _ error: any Error) {
        fail(row.place, TransferIssue(location: row.location.description, message: sending.message(RelationalTransferErrors.message(error))))
    }

    private mutating func fail(_ place: Int, _ issue: TransferIssue) {
        report.failed += 1
        batchIssues.append((place, issue))
    }

    /// Throws when the server ended the import’s transaction with a failure, as nothing can be kept then, or when the
    /// rows waited too long for another session’s lock, as sent again in parts they would only wait as long again.
    private func checkTransaction(on connection: any RelationalConnection, after error: any Error) async throws {
        if kind.isLockWait(error) { throw TransferError(TransferText.lockWait(RelationalTransferErrors.message(error))) }
        let status = await connection.transactionStatus
        guard status != .inTransaction || sending.endsTransaction(error) else { return }
        throw TransferError("The server ended the import’s transaction when a row failed, so nothing was imported: " + RelationalTransferErrors.message(error))
    }

    /// A failure that ends the import, saying how many rows stay in a table whose rows can’t be undone.
    private func staying(_ error: any Error) -> any Error {
        guard let why = sending.rowsStayBecause, report.documents > 0 || job.truncatesFirst, !(error is CancellationError) else { return error }
        let rows = report.documents == 1 ? "The row" : "The \(TransferText.number(report.documents)) rows"
        let stay = report.documents == 0 ? "" : " \(rows) that went in before it \(report.documents == 1 ? "stays" : "stay") in the table, as \(why)."
        let gone = job.truncatesFirst ? " What the table held before the import is gone\(report.documents == 0 ? ", as \(why)" : "")." : ""
        return TransferError(RelationalTransferErrors.message(error) + stay + gone)
    }

    /// Throws when rows that have just gone in aren’t in the import’s transaction: the server ended it earlier (undoing
    /// what came before), as the connection learned only now, so they went in on their own. A table the import made is
    /// dropped with them, unless its making was part of the transaction.
    private func checkTransaction(on connection: any RelationalConnection, sent rows: ArraySlice<PendingRow>) async throws {
        guard await connection.transactionStatus != .inTransaction, let first = rows.first?.location.description, let last = rows.last?.location.description
        else { return }
        // What can’t be undone stays, which `staying` says.
        guard sending.rowsStayBecause == nil else { throw TransferError("The server ended the import’s transaction part way.") }
        guard !job.createsTable || dialect.capabilities.contains(.transactionalDDL) else {
            throw TransferError("The server ended the import’s transaction part way, so nothing was imported.")
        }
        let stayed = rows.count == 1 ? "\(first) went in on its own and stays"
            : "the \(TransferText.number(rows.count)) rows from \(first) to \(last) went in on their own and stay"
        throw TransferError("The server ended the import’s transaction part way: nothing before \(first) was kept, and \(stayed).")
    }
}

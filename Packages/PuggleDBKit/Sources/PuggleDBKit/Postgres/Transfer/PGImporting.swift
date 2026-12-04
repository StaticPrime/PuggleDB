import Foundation

extension PGImportJob {
    /// How many rows are read to find the columns and guess their types.
    static let scanLimit = 1000

    static func preview(of file: URL, format: PGImportFormat, rows: Int, chunkSize: Int) throws -> (columns: [(name: String, guessedType: String)], rows: [PGRow]) {
        let scan = try PGImportScan.read(file, format: format, limit: max(rows, scanLimit), chunkSize: chunkSize)
        let columns = scan.columns.indices.map { (name: scan.columns[$0], guessedType: scan.guessedTypes[$0]) }
        return (columns, Array(scan.rows.prefix(max(rows, 0))))
    }

    /// Runs the import with `services` standing in for the catalog, reading the file `chunkSize` bytes at a time.
    func run(session: any PostgresSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
             services: PGTransferServices, chunkSize: Int = ChunkSize.standard) async throws -> TransferReport {
        var runner = PGImportRunner(job: self, session: session, stop: stop, progress: progress, services: services, chunkSize: chunkSize)
        return try await runner.run()
    }
}

// MARK: Reading

/// Where a row of an import's file is, as a person would look for it.
enum PGImportLocation: Hashable, Sendable {
    /// A CSV record, counted from 1 as a spreadsheet counts rows: the header counts.
    case row(Int)
    /// A JSON Lines value's first line.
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

    func advanced(by count: Int) -> PGImportLocation {
        switch self {
        case .row(let number): .row(number + count)
        case .line(let number): .line(number + count)
        case .item(let number): .item(number + count)
        }
    }
}

/// The locations of the rows sent in one copy, kept as the places where they stop following one another, so a copy of
/// millions of rows keeps a handful of numbers: the server names a failing row by its place in the copy.
struct PGRowLocations {
    private var breaks: [(row: Int, location: PGImportLocation)] = []
    private var last: PGImportLocation?
    private(set) var count = 0

    mutating func append(_ location: PGImportLocation) {
        if let last, last.advanced(by: 1) == location {
            self.last = location
        } else {
            breaks.append((count, location))
            last = location
        }
        count += 1
    }

    /// The location of the row at `index`, from 0.
    func location(of index: Int) -> PGImportLocation? {
        guard index >= 0, index < count, let found = breaks.last(where: { $0.row <= index }) else { return nil }
        return found.location.advanced(by: index - found.row)
    }
}

/// One thing read from an import's file.
enum PGImportItem {
    /// A row's values by the file's columns, nil for NULL.
    case row([String?], location: PGImportLocation)
    case failure(TransferIssue)
}

/// Reads an import's file a row at a time: CSV records (a quoted cell is never NULL; an unquoted one is when it's the
/// NULL text), or JSON objects, an array's items or one after another, by their keys.
struct PGImportReader {
    // One of the two, mutated where it's kept: a copy would copy its buffer.
    private var csv: CSVRecordReader?
    private var json: JSONValueSplitter?
    private var nullText = ""
    private var hasHeader = false
    /// The file's columns: a CSV header's names (`column1`, `column2`… without one), a JSON file's keys as they're
    /// first found.
    private(set) var columns: [String]
    /// Each column's place, by its name's scalars: a JSON object's keys `é` and `e` with U+0301 are two columns.
    private var columnIndex: [ScalarName: Int]

    /// Opens the file. `columns` are the file's columns found by a scan; nil reads a CSV header's, or for JSON finds
    /// them as they come.
    init(_ url: URL, format: PGImportFormat, columns: [String]?, chunkSize: Int) throws {
        let text = TextChunkSource(try FileChunkSource(url: url, chunkSize: chunkSize))
        switch format {
        case .csv(let delimiter, let hasHeader, let nullText):
            let found = try PGImportReader.delimiter(delimiter, url: url, chunkSize: chunkSize)
            var reader = CSVRecordReader(text, delimiter: found, qualifier: "\"")
            var names = columns ?? []
            if hasHeader, let header = try reader.next() {
                if columns == nil { names = PGImportReader.columnNames(header.isBlank ? [] : header.cells) }
            }
            csv = reader
            self.nullText = nullText
            self.hasHeader = hasHeader
            self.columns = names
        case .json:
            json = JSONValueSplitter(text)
            self.columns = columns ?? []
        }
        columnIndex = Dictionary(self.columns.enumerated().map { (ScalarName($1), $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The delimiter given, or for none, the one the file's first lines use.
    static func delimiter(_ given: String, url: URL, chunkSize: Int) throws -> String {
        guard given.isEmpty else { return given }
        return try CSVDelimiterDetection.detect(in: .file(url), skippedLines: 0, qualifier: "\"", chunkSize: chunkSize)
    }

    /// A header's names, trimmed: an empty one is `column<n>`, and one used before (scalar by scalar) gets `_2`, `_3`…
    static func columnNames(_ header: [String]) -> [String] {
        var used = Set<ScalarName>()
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
    mutating func next(growing: Bool = false) throws -> PGImportItem? {
        if csv != nil {
            while let record = try csv?.next() {
                if record.isBlank { continue }
                let location = PGImportLocation.row(record.row)
                if record.hasUnclosedQuote {
                    return .failure(TransferIssue(location: location.description, message: "A quoted cell never closes, so this row runs to the end of the file."))
                }
                if record.hasInvalidText {
                    return .failure(TransferIssue(location: location.description, message: "This row isn’t UTF-8 text."))
                }
                if hasHeader, record.cells.count > columns.count {
                    let message = "This row has \(record.cells.count) cells, more than the \(columns.count) columns."
                    return .failure(TransferIssue(location: location.description, message: message))
                }
                if growing, record.cells.count > columns.count {
                    for index in columns.count..<record.cells.count { add(PGImportReader.placeholder(index)) }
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
        let location: PGImportLocation = value.isArrayItem ? .item(value.number) : .line(value.line)
        let parsed: PGJSONValue
        do {
            parsed = try PGJSONParser.parse(value.bytes)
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
            if columnIndex[ScalarName(member.key)] == nil, growing {
                add(member.key)
                values.append(nil)
            }
            guard let index = columnIndex[ScalarName(member.key)] else { continue }
            values[index] = member.value.columnText
        }
        lastJSON = members
        return .row(values, location: location)
    }

    /// The last JSON object read, for typing its values and turning arrays into a PostgreSQL array's text.
    private(set) var lastJSON: [PGJSONMember] = []

    private mutating func add(_ column: String) {
        columnIndex[ScalarName(column)] = columns.count
        columns.append(column)
    }
}

/// The start of an import's file: its columns, its first rows, and each column's type guessed from them.
struct PGImportScan {
    var columns: [String]
    var rows: [PGRow]
    var guessedTypes: [String]

    static func read(_ url: URL, format: PGImportFormat, limit: Int, chunkSize: Int) throws -> PGImportScan {
        var reader = try PGImportReader(url, format: format, columns: nil, chunkSize: chunkSize)
        var rows: [PGRow] = []
        var guessers: [PGTypeGuesser] = []
        var read = 0
        while read < limit, let item = try reader.next(growing: true) {
            read += 1
            guard case .row(let values, _) = item else { continue }
            while guessers.count < reader.columns.count { guessers.append(PGTypeGuesser()) }
            if case .json = format {
                for member in reader.lastJSON {
                    if let index = reader.columns.firstIndex(of: member.key) { guessers[index].add(member.value) }
                }
            } else {
                for (index, value) in values.enumerated() {
                    if let value { guessers[index].add(value) }
                }
            }
            rows.append(values)
        }
        while guessers.count < reader.columns.count { guessers.append(PGTypeGuesser()) }
        let width = reader.columns.count
        return PGImportScan(columns: reader.columns, rows: rows.map { $0 + [String?](repeating: nil, count: max(width - $0.count, 0)) },
                            guessedTypes: guessers.map(\.type))
    }
}

/// Guesses a column's type from its values: the first of integer, bigint, numeric, boolean, date, timestamp with
/// time zone, uuid and jsonb that reads every value, else text. Integers keep no leading zeros ("007" is a code), and
/// a JSON string is never a number, a boolean or JSON.
struct PGTypeGuesser {
    static let candidates = ["integer", "bigint", "numeric", "boolean", "date", "timestamp with time zone", "uuid", "jsonb"]

    private var remaining = Array(repeating: true, count: candidates.count)
    private var sawValue = false

    mutating func add(_ text: String) {
        sawValue = true
        for index in remaining.indices where remaining[index] {
            remaining[index] = Self.reads(text, as: index)
        }
    }

    mutating func add(_ value: PGJSONValue) {
        switch value {
        case .null:
            return
        case .string(let text):
            add(text)
            // A string in quotes was meant as text: never a number, a boolean or JSON.
            for index in [0, 1, 2, 3, 7] { remaining[index] = false }
        case .number(let text):
            add(text)
        case .bool(let bool):
            add(bool ? "true" : "false")
        case .array, .object:
            add(value.columnText ?? "")
        }
    }

    var type: String {
        guard sawValue, let index = remaining.firstIndex(of: true) else { return "text" }
        return Self.candidates[index]
    }

    private static func reads(_ text: String, as candidate: Int) -> Bool {
        switch candidate {
        case 0: return plainInteger(text).flatMap(Int32.init(exactly:)) != nil
        case 1: return plainInteger(text) != nil
        case 2: return PGTypeTraits.isJSONNumber(text) && !hasLeadingZero(text)
        case 3: return ["true", "false", "t", "f"].contains(text.lowercased())
        case 4: return PGDateText.isDate(text)
        case 5: return PGDateText.isTimestamp(text)
        case 6: return isUUID(text)
        case 7:
            guard let first = text.first(where: { !$0.isWhitespace }), first == "{" || first == "[" else { return false }
            return (try? PGJSONParser.parse(text)) != nil
        default: return false
        }
    }

    /// "-?(0|[1-9][0-9]*)", not "-0", in an Int64.
    private static func plainInteger(_ text: String) -> Int64? {
        let digits = text.hasPrefix("-") ? text.utf8.dropFirst() : text.utf8[...]
        guard !digits.isEmpty, digits.allSatisfy(PGTypeTraits.isDigit), digits.first != UInt8(ascii: "0") || digits.count == 1, text != "-0" else { return nil }
        return Int64(text)
    }

    private static func hasLeadingZero(_ text: String) -> Bool {
        let digits = text.hasPrefix("-") ? text.utf8.dropFirst() : text.utf8[...]
        return digits.count > 1 && digits.first == UInt8(ascii: "0") && digits.dropFirst().first != UInt8(ascii: ".")
    }

    private static func isUUID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                guard byte == UInt8(ascii: "-") else { return false }
            } else if !(PGTypeTraits.isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte | 0x20)) {
                return false
            }
        }
        return true
    }
}

/// Dates and times as PostgreSQL writes them: `2024-03-01`, `2024-03-01 14:05:09.123+01`.
enum PGDateText {
    static func isDate(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.count == 10 && dateEnd(bytes) == 10
    }

    /// A date, then a time after a space or `T`, with seconds and a fraction when given, then `Z` or an offset.
    static func isTimestamp(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard var index = dateEnd(bytes) else { return false }
        if index == bytes.count { return true }
        guard bytes[index] == UInt8(ascii: " ") || bytes[index] == UInt8(ascii: "T") else { return false }
        index += 1
        func number(_ count: Int, max: Int) -> Bool {
            guard index + count <= bytes.count, bytes[index..<index + count].allSatisfy(PGTypeTraits.isDigit),
                  let value = Int(String(decoding: bytes[index..<index + count], as: UTF8.self)), value <= max else { return false }
            index += count
            return true
        }
        guard number(2, max: 24), index < bytes.count, bytes[index] == UInt8(ascii: ":"), { index += 1; return true }(), number(2, max: 59) else { return false }
        if index < bytes.count, bytes[index] == UInt8(ascii: ":") {
            index += 1
            guard number(2, max: 60) else { return false }
            if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
                index += 1
                let digits = bytes[index...].prefix(while: PGTypeTraits.isDigit).count
                guard digits > 0 else { return false }
                index += digits
            }
        }
        if index == bytes.count { return true }
        if bytes[index] == UInt8(ascii: "Z"), index + 1 == bytes.count { return true }
        guard bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") else { return false }
        index += 1
        guard number(2, max: 15) else { return false }
        if index == bytes.count { return true }
        if bytes[index] == UInt8(ascii: ":") { index += 1 }
        return number(2, max: 59) && index == bytes.count
    }

    /// Where a `YYYY-MM-DD` date at the start ends, when it's a real day.
    private static func dateEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
              [0, 1, 2, 3, 5, 6, 8, 9].allSatisfy({ PGTypeTraits.isDigit(bytes[$0]) }) else { return nil }
        func value(_ range: Range<Int>) -> Int { Int(String(decoding: bytes[range], as: UTF8.self)) ?? 0 }
        let (year, month, day) = (value(0..<4), value(5..<7), value(8..<10))
        guard (1...12).contains(month), day >= 1 else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        return day <= days ? 10 : nil
    }
}

// MARK: Columns

/// Which of the file's columns go into which of the table's, in the order the table's columns are written.
struct PGImportPlan {
    struct Column {
        var fileIndex: Int
        var name: String
        /// Its type's name (`integer[]`, `public.mood`), empty when unknown.
        var type: String
    }

    var columns: [Column]

    /// - Parameters:
    ///   - table: the table's columns that can be written (not generated), in order, with their types.
    ///   - mapping: the job's mapping: by position, nil to skip; empty for by name, then by position.
    static func make(fileColumns: [String], table: [(name: String, type: String)], mapping: [String?], target: PGRelationRef) throws -> PGImportPlan {
        // By the names' scalars, as PostgreSQL tells columns apart; a file's name in another case finds a column only
        // when one alone matches.
        let types = Dictionary(table.map { (ScalarName($0.name), $0.type) }, uniquingKeysWith: { first, _ in first })
        var pairs: [(Int, String)] = []
        if !mapping.isEmpty {
            for (index, name) in mapping.enumerated() {
                guard let name else { continue }
                guard types[ScalarName(name)] != nil else {
                    throw TransferError("\(TransferText.quoted(name)) isn’t a column of \(target.qualifiedName) that can be written.")
                }
                pairs.append((index, name))
            }
        } else {
            for (index, name) in fileColumns.enumerated() {
                if types[ScalarName(name)] != nil {
                    pairs.append((index, name))
                    continue
                }
                let matches = table.filter { $0.name.lowercased() == name.lowercased() }
                if matches.count == 1 { pairs.append((index, matches[0].name)) }
            }
            if pairs.isEmpty {
                pairs = (0..<min(fileColumns.count, table.count)).map { ($0, table[$0].name) }
            }
        }
        var seen = Set<ScalarName>()
        for (_, name) in pairs where !seen.insert(ScalarName(name)).inserted {
            throw TransferError("Two of the file’s columns go into \(TransferText.quoted(name)). Choose one of them.")
        }
        guard !pairs.isEmpty else {
            throw TransferError("None of the file’s columns go into a column of \(target.qualifiedName).")
        }
        return PGImportPlan(columns: pairs.map { Column(fileIndex: $0.0, name: $0.1, type: types[ScalarName($0.1)] ?? "") })
    }

    /// A row's values in the plan's order: NULL for a column the row doesn't have. From a JSON file, a value going into
    /// a json or jsonb column is its JSON text (a string in its quotes), and an array going into an array column is a
    /// PostgreSQL array's text.
    func values(_ row: [String?], json: [PGJSONMember]?, fileColumns: [String]) -> [String?] {
        columns.map { column in
            guard column.fileIndex < row.count, let value = row[column.fileIndex] else { return nil }
            guard let json, let member = json.last(where: { $0.key == fileColumns[column.fileIndex] })?.value else { return value }
            let type = column.type.lowercased()
            if type == "json" || type == "jsonb" { return String(decoding: PGJSONWriter.bytes(member, pretty: false), as: UTF8.self) }
            if type.hasSuffix("[]"), case .array(let items) = member { return PGImportArrayText.text(items) }
            return value
        }
    }
}

/// A JSON array as a PostgreSQL array's text: `{1,"two words",NULL,{3,4}}`.
enum PGImportArrayText {
    static func text(_ items: [PGJSONValue]) -> String {
        "{" + items.map(element).joined(separator: ",") + "}"
    }

    private static func element(_ value: PGJSONValue) -> String {
        switch value {
        case .null: return "NULL"
        case .array(let items): return text(items)
        default: return PGArrayText.quoted(value.columnText ?? "")
        }
    }
}

/// Rows in `COPY`'s text format: values between tabs, `\N` for NULL, a backslash, tab or line break escaped.
enum PGCopyText {
    static func append(_ values: [String?], to buffer: inout [UInt8]) {
        for (index, value) in values.enumerated() {
            if index > 0 { buffer.append(UInt8(ascii: "\t")) }
            guard let value else {
                buffer += [UInt8(ascii: "\\"), UInt8(ascii: "N")]
                continue
            }
            for byte in value.utf8 {
                switch byte {
                case UInt8(ascii: "\\"): buffer += [UInt8(ascii: "\\"), UInt8(ascii: "\\")]
                case UInt8(ascii: "\t"): buffer += [UInt8(ascii: "\\"), UInt8(ascii: "t")]
                case UInt8(ascii: "\n"): buffer += [UInt8(ascii: "\\"), UInt8(ascii: "n")]
                case UInt8(ascii: "\r"): buffer += [UInt8(ascii: "\\"), UInt8(ascii: "r")]
                case 0x08: buffer += [UInt8(ascii: "\\"), UInt8(ascii: "b")]
                case 0x0B: buffer += [UInt8(ascii: "\\"), UInt8(ascii: "v")]
                case 0x0C: buffer += [UInt8(ascii: "\\"), UInt8(ascii: "f")]
                default: buffer.append(byte)
                }
            }
        }
        buffer.append(UInt8(ascii: "\n"))
    }
}

// MARK: Running

/// Runs one import.
struct PGImportRunner {
    let job: PGImportJob
    let session: any PostgresSession
    let stop: TransferStopSignal
    let services: PGTransferServices
    let chunkSize: Int
    var reporter: ProgressReporter
    var report = TransferReport()

    /// The most parameters one statement may carry.
    static let maxParameters = 65_535
    /// What a copy sends at a time.
    static let copyChunk = 1 << 20

    init(job: PGImportJob, session: any PostgresSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
         services: PGTransferServices, chunkSize: Int) {
        self.job = job
        self.session = session
        self.stop = stop
        self.services = services
        self.chunkSize = chunkSize
        reporter = ProgressReporter(send: progress)
    }

    mutating func run() async throws -> TransferReport {
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
        guard !job.target.database.isEmpty, !job.target.schema.isEmpty, !job.target.name.isEmpty else {
            throw TransferError("Choose a table to import into.")
        }
        let clock = ContinuousClock()
        let start = clock.now
        // The file is read before anything changes, so a file that can't be read changes nothing.
        let scan = try PGImportScan.read(job.file, format: job.format, limit: PGImportJob.scanLimit, chunkSize: chunkSize)
        var reader = try PGImportReader(job.file, format: job.format, columns: scan.columns, chunkSize: chunkSize)
        let table: [(name: String, type: String)]
        var createColumns: [(name: String, type: String)] = []
        var alwaysIdentity = Set<ScalarName>()
        if job.createsTable {
            createColumns = job.createColumns.isEmpty ? scan.columns.indices.map { (name: scan.columns[$0], type: scan.guessedTypes[$0]) } : job.createColumns
            if let empty = createColumns.first(where: { $0.name.isEmpty || $0.type.trimmingCharacters(in: .whitespaces).isEmpty }) {
                throw TransferError(empty.name.isEmpty ? "Each of the new table’s columns needs a name." : "Choose a type for \(TransferText.quoted(empty.name)).")
            }
            guard !createColumns.isEmpty else { throw TransferError("The file has no columns to make the new table from.") }
            table = createColumns
        } else {
            let columns = try await services.columns(job.target, session)
            guard !columns.isEmpty else {
                throw TransferError("\(job.target.qualifiedName) isn’t there. Choose a table that is, or create it from the file.")
            }
            table = columns.filter { $0.generatedExpression == nil }.map { (name: $0.name, type: $0.type.name) }
            alwaysIdentity = Set(columns.filter { $0.identity == .always }.map { ScalarName($0.name) })
        }
        let plan = try PGImportPlan.make(fileColumns: scan.columns, table: table, mapping: job.mapping, target: job.target)
        reporter.progress.expectedBytes = reader.total
        reporter.reportNow()

        try await PGConnections.with(session, database: job.target.database) { connection in
            do {
                _ = try await connection.execute("BEGIN", parameters: [])
                if job.createsTable {
                    let definitions = createColumns.map { PostgresSQL.quoteIdentifier($0.name) + " " + $0.type }
                    _ = try await connection.execute("CREATE TABLE " + job.target.qualifiedName + " (" + definitions.joined(separator: ", ") + ")", parameters: [])
                }
                if job.truncatesFirst {
                    _ = try await connection.execute("TRUNCATE " + job.target.qualifiedName, parameters: [])
                }
                let committed: Bool
                switch job.method {
                case .copy: committed = try await copy(&reader, plan: plan, fileColumns: scan.columns, on: connection)
                case .insert:
                    let overrides = plan.columns.contains { alwaysIdentity.contains(ScalarName($0.name)) }
                    committed = try await insert(&reader, plan: plan, fileColumns: scan.columns, overridesIdentity: overrides, on: connection)
                }
                if committed {
                    _ = try await connection.execute("COMMIT", parameters: [])
                } else {
                    await PGConnections.rollBack(connection)
                }
            } catch {
                await PGConnections.rollBack(connection)
                throw error
            }
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.bytes = reader.consumed
        reporter.reportNow()
        return report
    }

    private final class CopyFeed: @unchecked Sendable {
        var reader: PGImportReader
        let plan: PGImportPlan
        let fileColumns: [String]
        let isJSON: Bool
        var locations = PGRowLocations()
        var failure: TransferIssue?
        var stopped = false
        var finished = false
        var reporter: ProgressReporter

        init(reader: PGImportReader, plan: PGImportPlan, fileColumns: [String], isJSON: Bool, reporter: ProgressReporter) {
            self.reader = reader
            self.plan = plan
            self.fileColumns = fileColumns
            self.isJSON = isJSON
            self.reporter = reporter
        }
    }

    private struct FeedAborted: Error {}

    /// Sends every row in one `COPY … FROM STDIN`: all or nothing. A row that doesn't read, or that the server
    /// refuses, is the import's one failure, and nothing is written. False when nothing should be committed.
    private mutating func copy(_ reader: inout PGImportReader, plan: PGImportPlan, fileColumns: [String], on connection: any PostgresConnection) async throws -> Bool {
        var isJSON = false
        if case .json = job.format { isJSON = true }
        let feed = CopyFeed(reader: reader, plan: plan, fileColumns: fileColumns, isJSON: isJSON, reporter: reporter)
        let stop = stop
        defer {
            reader = feed.reader
            reporter = feed.reporter
        }
        let sql = "COPY " + job.target.qualifiedName + " " + PGTransferNames.columnList(plan.columns.map(\.name)) + " FROM STDIN"
        let tag: String
        do {
            tag = try await connection.copyIn(sql) {
                guard !feed.finished, !feed.stopped else { return nil }
                var buffer: [UInt8] = []
                while buffer.count < Self.copyChunk {
                    if stop.isStopped {
                        feed.stopped = true
                        break
                    }
                    guard let item = try feed.reader.next() else {
                        feed.finished = true
                        break
                    }
                    switch item {
                    case .row(let row, let location):
                        let values = feed.plan.values(row, json: feed.isJSON ? feed.reader.lastJSON : nil, fileColumns: feed.fileColumns)
                        PGCopyText.append(values, to: &buffer)
                        feed.locations.append(location)
                    case .failure(let issue):
                        feed.failure = issue
                        throw FeedAborted()
                    }
                }
                try Task.checkCancellation()
                feed.reporter.progress.bytes = feed.reader.consumed
                feed.reporter.progress.documents = feed.locations.count
                feed.reporter.report()
                return buffer.isEmpty ? nil : Data(buffer)
            }
        } catch {
            if let issue = feed.failure {
                fail(issue)
                return false
            }
            if let error = error as? PGError, let line = PGTransferErrors.copyLine(error) {
                let location = feed.locations.location(of: line - 1)?.description ?? "row \(TransferText.number(line)) of the copy"
                fail(TransferIssue(location: location, message: PGTransferErrors.message(error)))
                return false
            }
            throw error
        }
        report.documents = PGResult(commandTag: tag).rowCount ?? feed.locations.count
        report.wasStopped = feed.stopped
        feed.reporter.progress.documents = report.documents
        return true
    }

    /// A failure that ends an all-or-nothing copy: nothing was written.
    private mutating func fail(_ issue: TransferIssue) {
        report.documents = 0
        report.failed += 1
        report.record(TransferIssue(location: issue.location, message: issue.message + " Nothing was imported: a copy writes every row or none."))
    }

    /// Sends the rows as INSERT statements of many rows each, each batch behind a savepoint: when one fails, its rows
    /// go in one at a time, so only the rows the server refuses are left out, each an issue. Always commits what went
    /// in.
    private mutating func insert(_ reader: inout PGImportReader, plan: PGImportPlan, fileColumns: [String], overridesIdentity: Bool,
                                 on connection: any PostgresConnection) async throws -> Bool {
        let perStatement = max(1, min(max(job.batchSize, 1), Self.maxParameters / max(plan.columns.count, 1)))
        // A value for an identity column that's always generated is written only when the statement says so.
        let prefix = "INSERT INTO " + job.target.qualifiedName + " " + PGTransferNames.columnList(plan.columns.map(\.name))
            + (overridesIdentity ? " OVERRIDING SYSTEM VALUE" : "") + " VALUES "
        var isJSON = false
        if case .json = job.format { isJSON = true }
        var finished = false
        while !finished {
            var batch: [(values: [String?], location: PGImportLocation)] = []
            while batch.count < perStatement {
                guard let item = try reader.next() else {
                    finished = true
                    break
                }
                switch item {
                case .row(let row, let location):
                    batch.append((plan.values(row, json: isJSON ? reader.lastJSON : nil, fileColumns: fileColumns), location))
                case .failure(let issue):
                    report.failed += 1
                    report.record(issue)
                }
            }
            if !batch.isEmpty {
                try await insert(batch, prefix: prefix, width: plan.columns.count, on: connection)
            }
            try Task.checkCancellation()
            reporter.progress.bytes = reader.consumed
            reporter.progress.documents = report.documents + report.failed
            reporter.report()
            if !finished, stop.isStopped {
                report.wasStopped = true
                break
            }
        }
        return true
    }

    private mutating func insert(_ batch: [(values: [String?], location: PGImportLocation)], prefix: String, width: Int, on connection: any PostgresConnection) async throws {
        func statement(_ rows: [[String?]]) -> (String, [String?]) {
            var number = 0
            let groups = rows.map { _ in
                "(" + (0..<width).map { _ in
                    number += 1
                    return "$\(number)"
                }.joined(separator: ", ") + ")"
            }
            return (prefix + groups.joined(separator: ", "), rows.flatMap { $0 })
        }
        _ = try await connection.execute("SAVEPOINT puggledb_batch", parameters: [])
        do {
            let (sql, parameters) = statement(batch.map(\.values))
            _ = try await connection.execute(sql, parameters: parameters)
            _ = try await connection.execute("RELEASE SAVEPOINT puggledb_batch", parameters: [])
            report.documents += batch.count
            return
        } catch let error as PGError {
            try Self.stopOnLockWait(error)
            _ = try await connection.execute("ROLLBACK TO SAVEPOINT puggledb_batch", parameters: [])
        }
        // One row at a time, to find the ones the server refuses.
        for row in batch {
            _ = try await connection.execute("SAVEPOINT puggledb_row", parameters: [])
            do {
                let (sql, parameters) = statement([row.values])
                _ = try await connection.execute(sql, parameters: parameters)
                _ = try await connection.execute("RELEASE SAVEPOINT puggledb_row", parameters: [])
                report.documents += 1
            } catch let error as PGError {
                try Self.stopOnLockWait(error)
                _ = try await connection.execute("ROLLBACK TO SAVEPOINT puggledb_row", parameters: [])
                report.failed += 1
                report.record(TransferIssue(location: row.location.description, message: PGTransferErrors.message(error)))
            }
        }
        _ = try await connection.execute("RELEASE SAVEPOINT puggledb_batch", parameters: [])
    }

    /// Throws when the server stopped a statement for waiting longer than `lock_timeout` for another session’s lock
    /// (55P03): sent again a row at a time, the rows would only wait as long again.
    private static func stopOnLockWait(_ error: PGError) throws {
        if error.code == "55P03" { throw TransferError(TransferText.lockWait(PGTransferErrors.message(error))) }
    }
}

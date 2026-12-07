import Foundation

/// The table a COPY loads, as the server's catalog describes it to the session's user.
struct RedshiftStandInCopyTable: Sendable, Equatable {
    var oid: Int64
    var schema: String
    var name: String
    /// The columns the files' fields load, in order: the column list, or every column but Redshift IDENTITY ones
    /// (unless EXPLICIT_IDS).
    var columns: [RedshiftStandInCopyColumn]
    /// Whether an IDENTITY column takes the files' values (EXPLICIT_IDS), so the INSERT overrides it.
    var overridesIdentity = false
    /// The server's name for the session's user, which the load history is kept under.
    var user: String

    /// The table's name for the server.
    var qualifiedName: String {
        RedshiftStandInSQLText.quotedName(schema) + "." + RedshiftStandInSQLText.quotedName(name)
    }
}

/// A file COPY read: where it is, its bytes once decompressed, and its size in Amazon S3.
struct RedshiftStandInCopyFile: Sendable, Equatable {
    var url: String
    var bytes: [UInt8]
    var size: Int
}

/// One row COPY couldn't load, as STL_LOAD_ERRORS and SYS_LOAD_ERROR_DETAIL show it (dg/r_STL_LOAD_ERRORS.html).
struct RedshiftStandInLoadError: Sendable, Equatable {
    /// The file it's in, by its place in the COPY's files.
    var file: Int
    var line: Int
    /// The column it's reported against, by its place in the table's columns.
    var column: Int
    var position: Int
    var rawLine: [UInt8]
    var rawField: [UInt8]
    var code: Int
    var reason: String
}

/// A COPY's rows as it reads its files: the rows it loads, and the errors of those it can't.
struct RedshiftStandInCopyRun: Sendable {
    /// A row to load.
    struct Row: Sendable, Equatable {
        var cells: [RedshiftStandInCopyConverter.Cell]
        var file: Int
        var line: Int
        /// The row as written and its fields, kept while a value waits for the server's check.
        var raw: [UInt8]?
        var fields: [RedshiftStandInCopyField?]?
    }

    let columns: [RedshiftStandInCopyColumn]
    let options: RedshiftStandInCopyOptions
    private(set) var rows: [Row] = []
    private(set) var errors: [RedshiftStandInLoadError] = []
    /// How many rows each file held, by its place in the COPY's files.
    private(set) var linesScanned: [Int: Int] = [:]
    /// Rows ACCEPTINVCHARS changed.
    private(set) var replacedRows = 0

    init(columns: [RedshiftStandInCopyColumn], options: RedshiftStandInCopyOptions) {
        self.columns = columns
        self.options = options
    }

    /// Reads a file's rows. Throws the stand-in's gap for a value it can't load.
    mutating func read(_ bytes: [UInt8], file: Int) throws {
        let reader = RedshiftStandInCopyReader(options: options)
        let converter = RedshiftStandInCopyConverter(options: options)
        let records = reader.records(in: bytes)
        linesScanned[file, default: 0] += records.count
        for record in records {
            if let problem = record.problem {
                errors.append(RedshiftStandInLoadError(file: file, line: record.line, column: min(problem.field, columns.count - 1), position: problem.position,
                                                       rawLine: record.raw, rawField: [], code: problem.code, reason: problem.reason))
                continue
            }
            let fields: [RedshiftStandInCopyField?]
            if case .json(let ignoresCase) = options.format {
                fields = columns.map { column in
                    record.members.first { ignoresCase ? $0.name.lowercased() == column.name.lowercased() : $0.name == column.name }?.field
                }
            } else {
                if record.fields.count > columns.count {
                    let extra = record.fields[columns.count]
                    let before = record.fields[..<columns.count].reduce(0) { $0 + RedshiftStandInCopyReader.characters($1.raw[...]) + 1 }
                    errors.append(RedshiftStandInLoadError(file: file, line: record.line, column: columns.count - 1, position: before, rawLine: record.raw,
                                                           rawField: extra.raw, code: 1202, reason: RedshiftStandInLoadSentences.extraColumns))
                    continue
                }
                if record.fields.count < columns.count, !options.fillRecord {
                    errors.append(RedshiftStandInLoadError(file: file, line: record.line, column: record.fields.count,
                                                           position: RedshiftStandInCopyReader.characters(record.raw[...]), rawLine: record.raw,
                                                           rawField: [], code: 1214, reason: RedshiftStandInLoadSentences.delimiterNotFound))
                    continue
                }
                fields = columns.indices.map { $0 < record.fields.count ? record.fields[$0] : nil }
            }
            var cells: [RedshiftStandInCopyConverter.Cell] = []
            var failure: RedshiftStandInLoadError?
            for (index, column) in columns.enumerated() {
                let result = options.format.isJSON && fields[index] == nil ? converter.missing(for: column) : converter.cell(fields[index], for: column)
                switch result {
                case .success(let cell):
                    cells.append(cell)
                case .failure(let problem):
                    if let gap = problem.gap { throw RedshiftStandInLoadProblem.gap(gap) }
                    failure = RedshiftStandInLoadError(file: file, line: record.line, column: index, position: problem.position, rawLine: record.raw,
                                                       rawField: fields[index]?.raw ?? [], code: problem.code, reason: problem.reason)
                }
                if failure != nil { break }
            }
            if let failure {
                errors.append(failure)
                continue
            }
            if options.invalidCharacterReplacement != nil, RedshiftStandInCopyConverter.hasInvalidUTF8(fields, columns: columns) { replacedRows += 1 }
            let waits = cells.contains { if case .check = $0 { true } else { false } }
            rows.append(Row(cells: cells, file: file, line: record.line, raw: waits ? record.raw : nil, fields: waits ? fields : nil))
        }
    }

    /// Has the server check the values the stand-in doesn't read itself (`pg_input_is_valid`), on the session's
    /// connection, and turns the rows with one it refuses into load errors: NULL instead with ACCEPTANYDATE for dates
    /// and times.
    mutating func checkOnServer(_ connection: @Sendable (String) async throws -> [RedshiftStandInRows]) async throws {
        var items: [(row: Int, column: Int, text: String, type: String)] = []
        for (rowIndex, row) in rows.enumerated() {
            for (columnIndex, cell) in row.cells.enumerated() {
                if case .check(let text, let type) = cell { items.append((rowIndex, columnIndex, text, type)) }
            }
        }
        guard !items.isEmpty else { return }
        var refused: Set<Int> = []
        for start in stride(from: 0, to: items.count, by: 2000) {
            let chunk = items[start..<min(start + 2000, items.count)]
            let values = chunk.map { RedshiftStandInLoadSQL.literal($0.text) }.joined(separator: ", ")
            let types = chunk.map { RedshiftStandInLoadSQL.literal($0.type) }.joined(separator: ", ")
            let sql = "SELECT c.n FROM ROWS FROM (pg_catalog.unnest(ARRAY[\(values)]::text[]), pg_catalog.unnest(ARRAY[\(types)]::text[])) "
                + "WITH ORDINALITY AS c(v, t, n) WHERE NOT pg_catalog.pg_input_is_valid(c.v, c.t)"
            for row in try await connection(sql).last?.rows ?? [] {
                if let number = row.first.flatMap({ $0 }).flatMap(Int.init) { refused.insert(start + number - 1) }
            }
        }
        let converter = RedshiftStandInCopyConverter(options: options)
        var failed: [Int: RedshiftStandInLoadError] = [:]
        for (number, item) in items.enumerated() where refused.contains(number) && failed[item.row] == nil {
            let column = columns[item.column]
            let row = rows[item.row]
            if options.acceptAnyDate, column.isDateOrTime, case .success(let cell) = converter.null(for: column) {
                rows[item.row].cells[item.column] = cell
                continue
            }
            let problem: (code: Int, reason: String) = switch column.kind {
            case .date: (1205, RedshiftStandInLoadSentences.dateError("auto"))
            case .timestamp, .timestamptz: (1206, RedshiftStandInLoadSentences.timestampError("auto"))
            case .time, .timetz: (1206, RedshiftStandInLoadSentences.timeError)
            case .decimal, .real, .double, .smallint, .integer, .bigint, .boolean, .char, .varchar, .semistructured, .varbyte, .unsupported, .other:
                (1200, RedshiftStandInLoadSentences.invalidValue(column.formattedType))
            }
            failed[item.row] = RedshiftStandInLoadError(file: row.file, line: row.line, column: item.column, position: 0, rawLine: row.raw ?? [],
                                                        rawField: (row.fields?[item.column] ?? nil)?.raw ?? [], code: problem.code, reason: problem.reason)
        }
        guard !failed.isEmpty else { return }
        errors += failed.values
        errors.sort { ($0.file, $0.line) < ($1.file, $1.line) }
        rows = rows.enumerated().filter { failed[$0.offset] == nil }.map(\.element)
    }
}

extension RedshiftStandInCopyOptions.Format {
    var isJSON: Bool {
        if case .json = self { true } else { false }
    }
}

// MARK: - COPY

extension RedshiftStandInLoader {
    /// Runs a COPY from Amazon S3 (dg/r_COPY.html): checks its options and the table, takes on its IAM role, reads the
    /// objects at its prefix or in its manifest, loads the rows it can on the session's connection, and records the
    /// load and the rows it couldn't load. MAXERROR or more of those fail it in Redshift's words.
    func copy(_ statement: RedshiftStandInLoadStatement, in context: Context) async throws -> RedshiftStandInLoadResult {
        let started = now()
        let options = try RedshiftStandInCopyOptions.read(statement.options)
        let table = try await copyTable(statement, options: options, in: context)
        let access = try await access(for: statement, in: context)
        let files = try copyFiles(statement.location, options: options, access: access, in: context)
        var run = RedshiftStandInCopyRun(columns: table.columns, options: options)
        for (number, file) in files.enumerated() {
            try run.read(file.bytes, file: number)
        }
        try await run.checkOnServer(context.connection)
        let deployment = context.session.deployment
        let history = { (status: String, loaded: Int, errors: [RedshiftStandInLoadError]) -> [String] in
            RedshiftStandInLoadSQL.loadHistory(queryID: context.queryID, session: context.session, table: table, source: statement.location,
                                               format: options.format.historyName, status: status, loadedRows: loaded, files: files, run: run,
                                               errors: errors, started: started, ended: self.now())
        }
        if run.errors.count >= options.failingErrorCount {
            let kept = Array(run.errors.prefix(options.failingErrorCount))
            await record(history("aborted", 0, kept), in: context)
            throw RedshiftStandInLoadProblem(code: "XX000", message: RedshiftStandInLoadSentences.loadFailed(table.name, deployment: deployment))
        }
        let loaded = options.noLoad ? 0 : run.rows.count
        if loaded > 0 {
            do {
                try await insert(run.rows, into: table, in: context)
            } catch {
                await record(history("aborted", 0, run.errors), in: context)
                throw error
            }
        }
        await record(history("completed", loaded, run.errors), in: context)
        var notices = [RedshiftStandInNotice(message: RedshiftStandInLoadSentences.loaded(table.name, rows: loaded))]
        if !run.errors.isEmpty {
            notices.append(RedshiftStandInNotice(message: RedshiftStandInLoadSentences.notLoaded(table.name, rows: run.errors.count, deployment: deployment)))
        }
        if run.replacedRows > 0, loaded > 0 {
            notices.append(RedshiftStandInNotice(message: RedshiftStandInLoadSentences.replaced(table.name, rows: run.replacedRows)))
        }
        return RedshiftStandInLoadResult(commandTag: "COPY", notices: notices, rowCount: Int64(loaded))
    }

    /// The table a COPY loads and the columns its fields go to, read from the server's catalog on the session's
    /// connection, so the user sees what the user may see.
    func copyTable(_ statement: RedshiftStandInLoadStatement, options: RedshiftStandInCopyOptions, in context: Context) async throws -> RedshiftStandInCopyTable {
        guard let tableName = statement.table else { throw RedshiftStandInLoadProblem.gap("COPY without a table") }
        if let database = statement.database, database != context.session.database {
            throw RedshiftStandInLoadSentences.crossDatabase([database, statement.schema, tableName].compactMap { $0 }.joined(separator: "."))
        }
        let name = [statement.schema, tableName].compactMap { $0 }.map(RedshiftStandInSQLText.quotedName).joined(separator: ".")
        let sql = """
            SELECT c.oid::bigint, n.nspname, c.relname, c.relkind::text, pg_catalog.has_table_privilege(c.oid, 'INSERT'), current_user::text,
                   a.attname, t.typname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.atttypmod, a.attnotnull, a.atthasdef, a.attidentity::text
              FROM pg_catalog.pg_class c
              JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
              LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
              LEFT JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
             WHERE c.oid = pg_catalog.to_regclass(\(RedshiftStandInLoadSQL.literal(name)))
             ORDER BY a.attnum
            """
        let rows = try await context.connection(sql).last?.rows ?? []
        guard let first = rows.first, let oid = first[0].flatMap({ Int64($0) }) else { throw RedshiftStandInLoadSentences.noTable(tableName) }
        guard ["r", "p"].contains(first[3] ?? "") else { throw RedshiftStandInLoadSentences.notATable(tableName) }
        guard first[4] == "t" else { throw RedshiftStandInLoadSentences.noInsert(tableName) }
        let all = rows.compactMap { row -> RedshiftStandInCopyColumn? in
            guard let name = row[6], let typeName = row[7] else { return nil }
            let identity: RedshiftStandInCopyColumn.Identity? = switch row[12] ?? "" {
            case "a": .always
            case "d": .byDefault
            default: nil
            }
            return RedshiftStandInCopyColumn(name: name, typeName: typeName, formattedType: row[8] ?? typeName, typeModifier: Int(row[9] ?? "") ?? -1,
                                             notNull: row[10] == "t", hasDefault: row[11] == "t", identity: identity)
        }
        var columns: [RedshiftStandInCopyColumn]
        if let names = statement.columns {
            columns = []
            for name in names {
                guard !columns.contains(where: { $0.name == name }) else { throw RedshiftStandInLoadSentences.duplicateColumn(name) }
                guard let column = all.first(where: { $0.name == name }) else { throw RedshiftStandInLoadSentences.noColumn(name, table: tableName) }
                if column.identity == .always, !options.explicitIDs { throw RedshiftStandInLoadSentences.identityColumn(name) }
                columns.append(column)
            }
            if options.explicitIDs, let identity = all.first(where: { $0.identity == .always }), !columns.contains(identity) {
                throw RedshiftStandInLoadSentences.explicitIDsNeedColumn(identity.name)
            }
        } else {
            columns = all.filter { $0.identity != .always || options.explicitIDs }
        }
        guard !columns.isEmpty else { throw RedshiftStandInLoadProblem.gap("COPY into a table with no column to load") }
        if let unsupported = columns.first(where: { $0.kind == .unsupported }) {
            throw RedshiftStandInLoadProblem.gap("COPY into \(unsupported.typeName.uppercased()) columns")
        }
        if columns.contains(where: { if case .varbyte = $0.kind { true } else { false } }) {
            // "You can't load VARBYTE data with the FIXEDWIDTH option. The ADDQUOTES or REMOVEQUOTES option of COPY is
            // not supported." (dg/copy-usage-varbyte.html)
            if case .fixedWidth = options.format { throw RedshiftStandInLoadSentences.incompatible("VARBYTE columns", "FIXEDWIDTH") }
            if options.removeQuotes { throw RedshiftStandInLoadSentences.incompatible("VARBYTE columns", "REMOVEQUOTES") }
            if options.format.isJSON { throw RedshiftStandInLoadProblem.gap("COPY of JSON into VARBYTE columns") }
        }
        if case .fixedWidth(let widths) = options.format, widths.count != columns.count {
            throw RedshiftStandInLoadSentences.invalidArgument("FIXEDWIDTH", String(widths.count), "it gives \(widths.count) widths for \(columns.count) columns")
        }
        return RedshiftStandInCopyTable(oid: oid, schema: first[1] ?? "", name: first[2] ?? tableName, columns: columns,
                                        overridesIdentity: options.explicitIDs && columns.contains { $0.identity == .always }, user: first[5] ?? context.session.user)
    }

    /// The objects a COPY reads, decompressed: those whose keys start with its prefix, in Amazon S3's order, or those
    /// its manifest lists (dg/loading-data-files-using-manifest.html).
    func copyFiles(_ location: String, options: RedshiftStandInCopyOptions, access: Access, in context: Context) throws -> [RedshiftStandInCopyFile] {
        guard let (bucket, key) = RedshiftStandInS3Store.split(location) else { throw RedshiftStandInLoadSentences.invalidLocation(location) }
        try check(bucket: bucket, access: access, region: options.region, doing: location, in: context)
        let store = host.objectStore
        var found: [(url: String, data: Data)] = []
        if options.manifest {
            guard let manifest = store.object(bucket: bucket, key: key) else {
                if !store.keys(bucket: bucket, prefix: key).isEmpty { throw RedshiftStandInLoadSentences.manifestNeedsObject(queryID: context.queryID) }
                throw RedshiftStandInLoadSentences.s3Exception(.noSuchKey, context: location, queryID: context.queryID)
            }
            guard let entries = RedshiftStandInLoadSQL.manifestEntries(manifest.data) else {
                throw RedshiftStandInLoadSentences.manifestNotJSON(location, queryID: context.queryID)
            }
            for entry in entries {
                guard let (entryBucket, entryKey) = RedshiftStandInS3Store.split(entry.url), !entryKey.isEmpty else {
                    throw RedshiftStandInLoadSentences.manifestNotJSON(location, queryID: context.queryID)
                }
                try check(bucket: entryBucket, access: access, region: options.region, doing: entry.url, in: context)
                if let object = store.object(bucket: entryBucket, key: entryKey) {
                    found.append((entry.url, object.data))
                } else if entry.mandatory {
                    throw RedshiftStandInLoadSentences.mandatoryMissing(entry.url, queryID: context.queryID)
                }
            }
            guard !found.isEmpty else { throw RedshiftStandInLoadSentences.manifestEmpty(location, queryID: context.queryID) }
        } else {
            let keys = store.keys(bucket: bucket, prefix: key)
            guard !keys.isEmpty else { throw RedshiftStandInLoadSentences.noPrefix(key, queryID: context.queryID) }
            for name in keys {
                if let object = store.object(bucket: bucket, key: name) { found.append(("s3://\(bucket)/\(name)", object.data)) }
            }
        }
        return try found.map { url, data in
            var bytes = data
            if options.gzip {
                guard let plain = RedshiftStandInGzip.gunzip(data) else { throw RedshiftStandInLoadSentences.notGzip(url, queryID: context.queryID) }
                bytes = plain
            }
            var array = [UInt8](bytes)
            if options.latin1 { array = Array(String(array.map { Character(Unicode.Scalar($0)) }).utf8) }
            return RedshiftStandInCopyFile(url: url, bytes: array, size: data.count)
        }
    }

    /// Inserts the rows on the session's connection, in batches. Outside a transaction block several batches go in
    /// one transaction of the loader's own, so a COPY loads all its rows or none.
    func insert(_ rows: [RedshiftStandInCopyRun.Row], into table: RedshiftStandInCopyTable, in context: Context) async throws {
        let batches = RedshiftStandInLoadSQL.inserts(rows, into: table)
        let wraps = batches.count > 1 && !context.session.isInTransactionBlock
        if wraps { _ = try await context.connection("BEGIN") }
        do {
            for batch in batches { _ = try await context.connection(batch) }
            if wraps { _ = try await context.connection("COMMIT") }
        } catch {
            if wraps { _ = try? await context.connection("ROLLBACK") }
            throw error
        }
    }
}

// MARK: - SQL for loads

extension RedshiftStandInLoadSQL {
    /// The most text one INSERT of a COPY's rows holds.
    static let insertLimit = 1 << 20

    /// INSERTs of `rows` into `table`, each under `insertLimit` (but for a single row that's longer).
    static func inserts(_ rows: [RedshiftStandInCopyRun.Row], into table: RedshiftStandInCopyTable) -> [String] {
        let head = "INSERT INTO \(table.qualifiedName) (" + table.columns.map { RedshiftStandInSQLText.quotedName($0.name) }.joined(separator: ", ") + ")"
            + (table.overridesIdentity ? " OVERRIDING SYSTEM VALUE" : "") + " VALUES "
        var batches: [String] = []
        var current = ""
        for row in rows {
            let values = "(" + row.cells.map { cell -> String in
                switch cell {
                case .null: "NULL"
                case .default: "DEFAULT"
                case .value(let text), .check(let text, _): literal(text)
                }
            }.joined(separator: ", ") + ")"
            if !current.isEmpty, current.utf8.count + values.utf8.count > insertLimit {
                batches.append(head + current)
                current = ""
            }
            current += current.isEmpty ? values : ", " + values
        }
        if !current.isEmpty { batches.append(head + current) }
        return batches
    }

    /// The load history of a COPY: its row in `pg_standin.load_history`, the rows it couldn't load in
    /// `pg_standin.load_errors`, and its files in `pg_standin.load_files` when the setup has that table.
    static func loadHistory(queryID: Int64, session: RedshiftStandInSQLSession, table: RedshiftStandInCopyTable, source: String, format: String,
                            status: String, loadedRows: Int, files: [RedshiftStandInCopyFile], run: RedshiftStandInCopyRun,
                            errors: [RedshiftStandInLoadError], started: Date, ended: Date) -> [String] {
        let bytes = files.reduce(0) { $0 + $1.size }
        var sql = ["INSERT INTO pg_standin.load_history (query_id, session_id, user_name, database_name, table_oid, table_name, data_source, file_format, "
                   + "status, loaded_rows, loaded_bytes, source_file_count, error_count, start_time, end_time) VALUES ("
                   + [String(queryID), String(session.processID), literal(table.user), literal(session.database), String(table.oid), literal(table.name),
                      literal(source), literal(format), literal(status), String(loadedRows), String(bytes), String(files.count), String(errors.count),
                      timestamp(started), timestamp(ended)].joined(separator: ", ")
                   + ") ON CONFLICT (query_id) DO UPDATE SET status = EXCLUDED.status, loaded_rows = EXCLUDED.loaded_rows, "
                   + "error_count = EXCLUDED.error_count, end_time = EXCLUDED.end_time"]
        if !errors.isEmpty {
            let rows = errors.map { error -> String in
                let column = table.columns[error.column]
                return "(" + [String(queryID), String(session.processID), literal(table.user), String(table.oid), literal(table.name),
                              literal(files[error.file].url), String(error.line), literal(column.name), literal(column.typeName), literal(column.lengthText),
                              String(error.position), literal(stlText(error.rawLine, multibyte: true)), literal(stlText(error.rawField, multibyte: false)),
                              String(error.code), literal(error.reason), timestamp(started)].joined(separator: ", ") + ")"
            }
            sql.append("INSERT INTO pg_standin.load_errors (query_id, session_id, user_name, table_oid, table_name, file_name, line_number, column_name, "
                       + "column_type, column_length, position, raw_line, raw_field_value, error_code, error_message, start_time) VALUES "
                       + rows.joined(separator: ", "))
        }
        let fileRows = files.enumerated().map { number, file in
            "(" + [String(queryID), literal(file.url), String(run.linesScanned[number] ?? 0), String(file.size)].joined(separator: ", ") + ")"
        }
        if !fileRows.isEmpty {
            sql.append(ifTableExists("pg_standin.load_files", "INSERT INTO pg_standin.load_files (query_id, file_name, lines_scanned, bytes) VALUES "
                                     + fileRows.joined(separator: ", ")))
        }
        return sql
    }

    /// A load file's bytes as STL_LOAD_ERRORS shows them, at most 1,024 characters: "Multibyte characters in the load
    /// data are replaced with a period" in raw_line (dg/r_STL_LOAD_ERRORS.html); NUL and bytes that aren't UTF-8 are
    /// periods everywhere.
    static func stlText(_ bytes: [UInt8], multibyte replaces: Bool) -> String {
        var output: [UInt8] = []
        var index = 0
        var count = 0
        while index < bytes.count, count < 1024 {
            let length = RedshiftStandInCopyConverter.characterLength(bytes, at: index)
            if length == 1, bytes[index] != 0 {
                output.append(bytes[index])
            } else if length > 1, !replaces {
                output += bytes[index..<(index + length)]
            } else {
                output.append(UInt8(ascii: "."))
            }
            index += max(1, length)
            count += 1
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// A manifest's entries: `{"entries": [{"url": "s3://…", "mandatory": true}, …]}`; nil when it isn't one.
    static func manifestEntries(_ data: Data) -> [(url: String, mandatory: Bool)]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let entries = object["entries"] as? [[String: Any]] else {
            return nil
        }
        var result: [(url: String, mandatory: Bool)] = []
        for entry in entries {
            guard let url = entry["url"] as? String else { return nil }
            result.append((url, (entry["mandatory"] as? Bool) ?? false))
        }
        return result
    }
}

import Foundation

/// An UNLOAD's options, read and checked as Redshift's reference describes them (dg/r_UNLOAD.html).
struct RedshiftStandInUnloadOptions: Sendable, Equatable {
    /// How the files' rows are written.
    enum Format: Sendable, Equatable {
        /// Fields separated by DELIMITER ('|' unless given).
        case text
        /// CSV: a field in double quotes when it holds the delimiter, a double quote, CR or LF.
        case csv
        /// FIXEDWIDTH 'label:width,…': each field padded to its width.
        case fixedWidth([Int])
    }

    var format: Format = .text
    var delimiter = UInt8(ascii: "|")
    var header = false
    var addQuotes = false
    var escape = false
    /// NULL AS's string; nil writes NULL as an empty field (spaces in a fixed-width file).
    var nullAs: String?
    var gzip = false
    var manifest = false
    var allowOverwrite = false
    var cleanPath = false
    var parallel = true
    /// MAXFILESIZE in bytes: 6.2 GB unless given.
    var maxFileSize = Self.largestFile
    var region: String?
    /// EXTENSION's name, without a leading period.
    var fileExtension: String?

    /// MAXFILESIZE's range: "a decimal value between 5 MB and 6.2 GB".
    static let smallestFile = 5 * 1024 * 1024
    static let largestFile = Int(6.2 * 1024 * 1024 * 1024)

    init() {}

    /// Reads an UNLOAD's options, throwing a problem in Redshift's words for options that don't go together and the
    /// stand-in's own sentence for those it can't play (JSON, PARQUET, PARTITION BY, BZIP2, ZSTD, MANIFEST VERBOSE,
    /// client-side encryption).
    static func read(_ options: [RedshiftStandInLoadOption]) throws -> RedshiftStandInUnloadOptions {
        var result = RedshiftStandInUnloadOptions()
        var seen: [String] = []
        var formatName: String?
        var delimiter: UInt8?
        var encrypted: String?
        func setFormat(_ format: Format, named name: String) throws {
            if let formatName { throw RedshiftStandInLoadSentences.incompatible(formatName, name) }
            formatName = name
            result.format = format
        }
        for option in options {
            let name = option.name.uppercased()
            guard !seen.contains(name) else { throw RedshiftStandInLoadSentences.redundantOptions }
            seen.append(name)
            let value = option.value
            switch name {
            case "CSV":
                try setFormat(.csv, named: "CSV")
            case "JSON", "PARQUET":
                throw RedshiftStandInLoadProblem.gap("UNLOAD FORMAT AS \(name)")
            case "FIXEDWIDTH":
                try setFormat(.fixedWidth(try RedshiftStandInCopyOptions.widths(value ?? "")), named: "FIXEDWIDTH")
            case "DELIMITER":
                let bytes = RedshiftStandInCopyOptions.delimiterBytes(value ?? "")
                guard bytes.count == 1, bytes[0] < 0x80, bytes[0] != 0, bytes[0] != 0x0A, bytes[0] != 0x0D else {
                    throw RedshiftStandInLoadSentences.invalidArgument("DELIMITER", value ?? "", "it's a single ASCII character")
                }
                delimiter = bytes[0]
            case "HEADER": result.header = true
            case "ADDQUOTES": result.addQuotes = true
            case "ESCAPE": result.escape = true
            case "NULL AS": result.nullAs = value ?? ""
            case "GZIP": result.gzip = true
            case "BZIP2", "ZSTD":
                throw RedshiftStandInLoadProblem.gap("UNLOAD to \(name) files")
            case "MANIFEST":
                if value?.uppercased() == "VERBOSE" { throw RedshiftStandInLoadProblem.gap("UNLOAD with MANIFEST VERBOSE") }
                result.manifest = true
            case "ALLOWOVERWRITE": result.allowOverwrite = true
            case "CLEANPATH": result.cleanPath = true
            case "PARALLEL":
                switch (value ?? "ON").uppercased() {
                case "ON", "TRUE": result.parallel = true
                case "OFF", "FALSE": result.parallel = false
                default: throw RedshiftStandInLoadSentences.invalidArgument("PARALLEL", value ?? "", "it's ON, TRUE, OFF or FALSE")
                }
            case "MAXFILESIZE":
                result.maxFileSize = try fileSize(value ?? "")
            case "REGION":
                result.region = value
            case "EXTENSION":
                let name = String((value ?? "").drop { $0 == "." })
                guard !name.isEmpty else { throw RedshiftStandInLoadSentences.invalidArgument("EXTENSION", value ?? "", "it names an extension") }
                result.fileExtension = name
            case "ENCRYPTED":
                // Amazon S3 encrypts what it keeps on its own side; the files read back the same.
                guard value == nil || value?.uppercased() == "AUTO" else {
                    throw RedshiftStandInLoadSentences.invalidArgument("ENCRYPTED", value ?? "", "it's ENCRYPTED or ENCRYPTED AUTO")
                }
                encrypted = value ?? ""
            case "KMS_KEY_ID":
                break
            case "MASTER_SYMMETRIC_KEY":
                throw RedshiftStandInLoadProblem.gap("UNLOAD with client-side encryption")
            case "PARTITION BY", "ROWGROUPSIZE":
                throw RedshiftStandInLoadProblem.gap("UNLOAD with \(name)")
            default:
                throw RedshiftStandInLoadProblem.gap("UNLOAD with \(name)")
            }
        }
        func refuse(_ first: String, with others: [String]) throws {
            if let other = others.first(where: { seen.contains($0) }) { throw RedshiftStandInLoadSentences.incompatible(first, other) }
        }
        switch result.format {
        case .csv: try refuse("CSV", with: ["ESCAPE", "ADDQUOTES"])
        case .fixedWidth: try refuse("FIXEDWIDTH", with: ["DELIMITER", "HEADER"])
        case .text: break
        }
        if result.cleanPath, result.allowOverwrite { throw RedshiftStandInLoadSentences.incompatible("CLEANPATH", "ALLOWOVERWRITE") }
        if seen.contains("KMS_KEY_ID") {
            guard let encrypted else { throw RedshiftStandInLoadSentences.needs("KMS_KEY_ID", "ENCRYPTED") }
            if !encrypted.isEmpty { throw RedshiftStandInLoadSentences.incompatible("ENCRYPTED AUTO", "KMS_KEY_ID") }
        }
        result.delimiter = delimiter ?? (result.format == .csv ? UInt8(ascii: ",") : UInt8(ascii: "|"))
        return result
    }

    /// MAXFILESIZE's bytes: "Specify a decimal value between 5 MB and 6.2 GB … The default unit is MB."
    static func fileSize(_ text: String) throws -> Int {
        var number = text.trimmingCharacters(in: .whitespaces).uppercased()
        var unit = 1024.0 * 1024
        if number.hasSuffix("GB") {
            unit *= 1024
            number.removeLast(2)
        } else if number.hasSuffix("MB") {
            number.removeLast(2)
        }
        guard let value = Double(number.trimmingCharacters(in: .whitespaces)), value.isFinite,
              (Double(smallestFile)...Double(largestFile)).contains((value * unit).rounded()) else {
            throw RedshiftStandInLoadSentences.invalidArgument("MAXFILESIZE", text, "it's from 5 MB to 6.2 GB")
        }
        return Int((value * unit).rounded())
    }
}

/// Writes an UNLOAD's rows as Redshift writes them (dg/r_UNLOAD.html):
/// - text: fields separated by DELIMITER, NULL as NULL AS's string (empty unless given); ESCAPE puts a backslash before
///   each line feed, carriage return, delimiter and backslash of a CHAR or VARCHAR value (and each quotation mark with
///   ADDQUOTES), and ADDQUOTES puts every field in double quotes;
/// - CSV: a field in double quotes when it holds the delimiter, a double quote, CR or LF, its double quotes doubled;
/// - FIXEDWIDTH: each field padded with spaces to its width; a wider value is an error, as FIXEDWIDTH doesn't truncate;
/// - HEADER: the columns' names first, written as the rows are.
struct RedshiftStandInUnloadWriter: Sendable {
    let options: RedshiftStandInUnloadOptions
    let names: [String]
    /// For each column, whether it holds characters (CHAR, VARCHAR, TEXT, SUPER): ESCAPE escapes only those, and a
    /// fixed-width NULL AS wider than its column is an error only for those.
    let characterColumns: [Bool]

    private static let lineFeed = UInt8(ascii: "\n")
    private static let carriageReturn = UInt8(ascii: "\r")
    private static let backslash = UInt8(ascii: "\\")
    private static let doubleQuote = UInt8(ascii: "\"")

    /// The header line, its line feed included.
    func header() throws -> [UInt8] {
        try line(names, isHeader: true)
    }

    /// A row's line, its line feed included.
    func line(_ row: [String?]) throws -> [UInt8] {
        try line(row, isHeader: false)
    }

    private func line(_ row: [String?], isHeader: Bool) throws -> [UInt8] {
        var output: [UInt8] = []
        for (index, value) in row.enumerated() {
            switch options.format {
            case .text:
                if index > 0 { output.append(options.delimiter) }
                output += text(value, escapes: isHeader || (index < characterColumns.count && characterColumns[index]))
            case .csv:
                if index > 0 { output.append(options.delimiter) }
                output += csv(value)
            case .fixedWidth(let widths):
                output += try fixed(value, width: index < widths.count ? widths[index] : 0, column: index)
            }
        }
        output.append(Self.lineFeed)
        return output
    }

    private func text(_ value: String?, escapes: Bool) -> [UInt8] {
        guard let value else { return Array((options.nullAs ?? "").utf8) }
        var bytes = Array(value.utf8)
        if options.escape, escapes {
            var escaped: [UInt8] = []
            escaped.reserveCapacity(bytes.count)
            for byte in bytes {
                if byte == Self.lineFeed || byte == Self.carriageReturn || byte == options.delimiter || byte == Self.backslash
                    || (options.addQuotes && (byte == Self.doubleQuote || byte == UInt8(ascii: "'"))) {
                    escaped.append(Self.backslash)
                }
                escaped.append(byte)
            }
            bytes = escaped
        }
        return options.addQuotes ? [Self.doubleQuote] + bytes + [Self.doubleQuote] : bytes
    }

    private func csv(_ value: String?) -> [UInt8] {
        guard let value else { return Array((options.nullAs ?? "").utf8) }
        let bytes = Array(value.utf8)
        guard bytes.contains(where: { $0 == options.delimiter || $0 == Self.doubleQuote || $0 == Self.carriageReturn || $0 == Self.lineFeed }) else {
            return bytes
        }
        var quoted = [Self.doubleQuote]
        for byte in bytes {
            if byte == Self.doubleQuote { quoted.append(Self.doubleQuote) }
            quoted.append(byte)
        }
        quoted.append(Self.doubleQuote)
        return quoted
    }

    private func fixed(_ value: String?, width: Int, column: Int) throws -> [UInt8] {
        let name = column < names.count ? names[column] : ""
        guard let value else {
            guard let nullAs = options.nullAs else { return Array(repeating: 0x20, count: width) }
            // "If a null string is specified for a fixed-width unload and the width of an output column is less than
            // the width of the null string … An empty field is output for non-character columns [and] an error is
            // reported for character columns."
            if nullAs.unicodeScalars.count > width {
                guard column < characterColumns.count, !characterColumns[column] else { throw RedshiftStandInLoadSentences.tooWide(name, width: width) }
                return Array(repeating: 0x20, count: width)
            }
            return Array(nullAs.utf8) + Array(repeating: 0x20, count: width - nullAs.unicodeScalars.count)
        }
        let count = value.unicodeScalars.count
        guard count <= width else { throw RedshiftStandInLoadSentences.tooWide(name, width: width) }
        return Array(value.utf8) + Array(repeating: 0x20, count: width - count)
    }
}

/// A file an UNLOAD writes.
struct RedshiftStandInUnloadFile: Sendable, Equatable {
    var key: String
    var data: Data
    var rows: Int
}

// MARK: - UNLOAD

extension RedshiftStandInLoader {
    /// What an UNLOAD's query gave: the columns' names, the rows as text, and which columns hold characters.
    struct UnloadResult: Sendable {
        var names: [String]
        var rows: [[String?]]
        var characterColumns: [Bool]
    }

    /// Runs an UNLOAD to Amazon S3 (dg/r_UNLOAD.html): checks its options, takes on its IAM role, refuses a destination
    /// that has objects already unless ALLOWOVERWRITE (or CLEANPATH, which deletes them), runs its query on the
    /// session's connection, and writes the rows to objects named as Redshift names them, with a manifest when asked.
    func unload(_ statement: RedshiftStandInLoadStatement, in context: Context) async throws -> RedshiftStandInLoadResult {
        let started = now()
        let options = try RedshiftStandInUnloadOptions.read(statement.options)
        guard let query = statement.query else { throw RedshiftStandInLoadProblem.gap("UNLOAD without a query") }
        guard let (bucket, key) = RedshiftStandInS3Store.split(statement.location) else {
            throw RedshiftStandInLoadSentences.invalidLocation(statement.location)
        }
        let access = try await access(for: statement, in: context)
        try check(bucket: bucket, access: access, region: options.region, doing: statement.location, in: context)
        let store = host.objectStore
        let existing = store.keys(bucket: bucket, prefix: key)
        if !existing.isEmpty, !options.allowOverwrite, !options.cleanPath {
            throw RedshiftStandInLoadSentences.destinationNotEmpty(queryID: context.queryID)
        }
        let fixedWidth = if case .fixedWidth = options.format { true } else { false }
        let result = try await unloadRows(query, needsTypes: options.escape || fixedWidth, in: context)
        if case .fixedWidth(let widths) = options.format, widths.count != result.names.count {
            throw RedshiftStandInLoadSentences.invalidArgument("FIXEDWIDTH", String(widths.count),
                                                               "it gives \(widths.count) widths for \(result.names.count) columns")
        }
        let writer = RedshiftStandInUnloadWriter(options: options, names: result.names, characterColumns: result.characterColumns)
        let files = try unloadFiles(result.rows, key: key, options: options, writer: writer)
        if options.cleanPath {
            for name in existing { store.delete(bucket: bucket, key: name) }
        }
        let written = now()
        for file in files {
            store.put(file.data, bucket: bucket, key: file.key, at: written)
        }
        let entries = files.map { (url: "s3://\(bucket)/\($0.key)", length: $0.data.count) }
        if options.manifest {
            store.put(RedshiftStandInLoadSQL.unloadManifest(entries), bucket: bucket, key: key + "manifest", at: written)
        }
        await record(RedshiftStandInLoadSQL.unloadHistory(queryID: context.queryID, session: context.session, location: statement.location, options: options,
                                                          rows: result.rows.count, files: files, bucket: bucket, started: started, ended: now()),
                     in: context)
        return RedshiftStandInLoadResult(commandTag: "UNLOAD", notices: [RedshiftStandInNotice(message: RedshiftStandInLoadSentences.unloaded(rows: result.rows.count))],
                                         rowCount: Int64(result.rows.count))
    }

    /// The files of an UNLOAD: `<prefix>0000_part_00` and on (one slice), or `<prefix>000` and on with PARALLEL OFF,
    /// each starting a new one past MAXFILESIZE and starting with the header; `.gz` with GZIP, or EXTENSION's name.
    /// At least one file, even for no rows.
    func unloadFiles(_ rows: [[String?]], key: String, options: RedshiftStandInUnloadOptions, writer: RedshiftStandInUnloadWriter) throws
        -> [RedshiftStandInUnloadFile] {
        let header = options.header ? try writer.header() : []
        func name(_ part: Int) -> String {
            var name = key + (options.parallel ? "0000_part_" + String(format: "%02d", part) : String(format: "%03d", part))
            if let fileExtension = options.fileExtension {
                name += "." + fileExtension
            } else if options.gzip {
                name += ".gz"
            }
            return name
        }
        var files: [RedshiftStandInUnloadFile] = []
        var current = header
        var count = 0
        func finish() {
            let data = Data(current)
            files.append(RedshiftStandInUnloadFile(key: name(files.count), data: options.gzip ? RedshiftStandInGzip.gzip(data) : data, rows: count))
            current = header
            count = 0
        }
        for row in rows {
            let line = try writer.line(row)
            if count > 0, current.count + line.count > options.maxFileSize { finish() }
            current += line
            count += 1
        }
        finish()
        return files
    }

    /// Runs an UNLOAD's query, as the stand-in's SQL rewrites it, on the session's connection. Redshift's reference
    /// takes a SELECT, without a LIMIT in its outer SELECT.
    func unloadRows(_ query: String, needsTypes: Bool, in context: Context) async throws -> UnloadResult {
        let tokens = RedshiftStandInTokens(query)
        let significant = tokens.tokens.filter(\.isSignificant)
        let first = significant.first { !(tokens.kind(of: $0, is: "(")) }.map(tokens.keyword) ?? ""
        guard first == "SELECT" || first == "WITH" else { throw RedshiftStandInLoadSentences.unloadNeedsSelect }
        var depth = 0
        for token in significant {
            if tokens.kind(of: token, is: "(") {
                depth += 1
            } else if tokens.kind(of: token, is: ")") {
                depth -= 1
            } else if depth == 0, tokens.keyword(token) == "LIMIT" {
                throw RedshiftStandInLoadSentences.unloadLimit
            }
        }
        switch RedshiftStandInSQL().rewrite(query, session: context.session) {
        case .refuse(let refusal):
            throw RedshiftStandInLoadProblem(code: refusal.code, message: refusal.message, detail: refusal.detail, isGap: refusal.isGap)
        case .answer(let answer):
            let characters: Set<UInt32> = [25, 1042, 1043, 4000]
            return UnloadResult(names: answer.columns.map(\.name), rows: answer.rows, characterColumns: answer.columns.map { characters.contains($0.typeOID) })
        case .forward(let forward):
            guard forward.statements.count == 1, let statement = forward.statements.first, !statement.isHidden, forward.database == nil else {
                throw RedshiftStandInLoadProblem.gap("UNLOAD of a query that isn't one SELECT")
            }
            guard let result = try await context.connection(forward.sql).last else { throw RedshiftStandInLoadSentences.unloadNeedsSelect }
            var characterColumns = Array(repeating: false, count: result.columns.count)
            if needsTypes, !result.columns.isEmpty {
                // The types of the query's columns, without running it again: a join that never matches still has them.
                let aliases = result.columns.indices.map { "c\($0 + 1)" }
                let probe = "SELECT " + aliases.map { "pg_catalog.pg_typeof(q.\($0))::text" }.joined(separator: ", ")
                    + " FROM (SELECT 1) AS one LEFT JOIN (\(statement.sql)) AS q(\(aliases.joined(separator: ", "))) ON false"
                let types = try await context.connection(probe).last?.rows.first ?? []
                characterColumns = types.map { ["character varying", "character", "text", "super", "name"].contains($0 ?? "") }
            }
            return UnloadResult(names: result.columns, rows: result.rows, characterColumns: characterColumns)
        }
    }
}

extension RedshiftStandInTokens {
    /// Whether `token` is the punctuation `character`.
    func kind(of token: RedshiftStandInToken, is character: Character) -> Bool {
        token.kind == .punctuation && token.range.count == 1 && bytes[token.range.lowerBound] == character.asciiValue
    }
}

// MARK: - SQL for unloads

extension RedshiftStandInLoadSQL {
    /// An UNLOAD's manifest, as Redshift writes it: each file's URL and length (dg/r_UNLOAD_command_examples.html).
    static func unloadManifest(_ entries: [(url: String, length: Int)]) -> Data {
        let lines = entries.map { "    {\"url\":\(RedshiftStandInSQLText.jsonString($0.url)), \"meta\": { \"content_length\": \($0.length) }}" }
        return Data(("{\n  \"entries\": [\n" + lines.joined(separator: ",\n") + "\n  ]\n}\n").utf8)
    }

    /// The history of an UNLOAD that ran: its row in `pg_standin.unload_history` and its files in
    /// `pg_standin.unload_files`, when the setup has those tables.
    static func unloadHistory(queryID: Int64, session: RedshiftStandInSQLSession, location: String, options: RedshiftStandInUnloadOptions, rows: Int,
                              files: [RedshiftStandInUnloadFile], bucket: String, started: Date, ended: Date) -> [String] {
        let format = options.format == .csv ? "CSV" : "Text"
        let size = files.reduce(0) { $0 + $1.data.count }
        let history = "INSERT INTO pg_standin.unload_history (query_id, session_id, user_name, database_name, location, file_format, compression_type, "
            + "unloaded_rows, unloaded_files_count, unloaded_files_size, status, start_time, end_time, error_message) VALUES ("
            + [String(queryID), String(session.processID), literal(session.user), literal(session.database), literal(location), literal(format),
               literal(options.gzip ? "GZIP" : ""), String(rows), String(files.count), String(size), literal("completed"), timestamp(started),
               timestamp(ended), literal("")].joined(separator: ", ") + ")"
        let fileRows = files.map { file in
            "(" + [String(queryID), literal("s3://\(bucket)/\(file.key)"), String(file.rows), String(file.data.count), timestamp(started), timestamp(ended),
                   literal(format)].joined(separator: ", ") + ")"
        }
        return [ifTableExists("pg_standin.unload_history", history),
                ifTableExists("pg_standin.unload_files", "INSERT INTO pg_standin.unload_files (query_id, path, line_count, transfer_size, start_time, "
                              + "end_time, file_format) VALUES " + fileRows.joined(separator: ", "))]
    }
}

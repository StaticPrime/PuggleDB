import Foundation

/// COPY INTO a table from a stage: which files, read with which file format, and what to do about errors. It needs a
/// warehouse.
public struct SnowflakeCopyIntoTable: Hashable, Sendable {
    /// What a COPY that only checks the files returns, rather than loading them (VALIDATION_MODE).
    public enum Validation: Hashable, Sendable {
        /// The first errors, one per file at most: `RETURN_ERRORS`.
        case errors
        /// Every error: `RETURN_ALL_ERRORS`.
        case allErrors
        /// The first rows as they would be loaded: `RETURN_10_ROWS`.
        case rows(Int)

        var sql: String {
            switch self {
            case .errors: "RETURN_ERRORS"
            case .allErrors: "RETURN_ALL_ERRORS"
            case .rows(let count): "RETURN_\(max(1, count))_ROWS"
            }
        }
    }

    public var table: RelationalObjectRef
    /// The stage folder (or file) the files are under.
    public var source: SnowflakeStageLocation
    /// Files under `source`, by their paths from it; empty for all of them (or those `pattern` matches).
    public var files: [String] = []
    /// A regular expression the files' paths must match; "" for every file.
    public var pattern = ""
    public var fileFormat: SnowflakeFileFormatChoice = .stageDefault
    /// COPY's options other than the file format's, by name (`SnowflakeStageDraft.copyOptionList`): ON_ERROR,
    /// MATCH_BY_COLUMN_NAME, PURGE, FORCE…; one missing is the stage's (or Snowflake's) default.
    public var options: [String: String] = [:]
    /// Only check the files; nil loads them.
    public var validation: Validation?

    public init(table: RelationalObjectRef, source: SnowflakeStageLocation) {
        self.table = table
        self.source = source
    }

    /// The most files `FILES = ( … )` names.
    public static let maxFiles = 1000

    /// Why it can't run yet, in a sentence; nil when it can.
    public var problem: String? {
        if files.count > Self.maxFiles { return "COPY names at most \(Self.maxFiles.formatted()) files: choose fewer, or a pattern." }
        if case .inline(let settings) = fileFormat, let problem = settings.problem { return problem }
        for option in SnowflakeStageDraft.copyOptionList {
            if let value = options[option.name], !value.trimmingCharacters(in: .whitespaces).isEmpty, SnowflakeStageDraft.copyOptionSQL(option, value) == nil {
                return option.name == "ON_ERROR" ? "ON_ERROR is ABORT_STATEMENT, CONTINUE, SKIP_FILE, SKIP_FILE_ and a number, or SKIP_FILE_ and a percentage."
                    : option.problem(value)
            }
        }
        if validation != nil, (options["PURGE"] ?? "").uppercased() == "TRUE" { return "A check loads nothing, so it can’t remove the files it reads (PURGE)." }
        return nil
    }

    /// `COPY INTO DB.S.TABLE FROM @stage/path/`, then the files or the pattern, the file format, the options set and
    /// VALIDATION_MODE, a clause a line.
    public var sql: String {
        var lines = ["COPY INTO " + SnowflakeNames.qualified(table), "FROM " + source.sql]
        if !files.isEmpty { lines.append("FILES = (" + files.map(SnowflakeNames.literal).joined(separator: ", ") + ")") }
        let pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pattern.isEmpty { lines.append("PATTERN = " + SnowflakeNames.literal(pattern)) }
        if let format = fileFormat.clause { lines.append(format) }
        let given = Set(options.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }.keys)
        let copy = SnowflakeStageDraft.copyOptionsSQL(options, including: given)
        if !copy.isEmpty { lines.append(copy) }
        if let validation { lines.append("VALIDATION_MODE = " + validation.sql) }
        return lines.enumerated().map { $0.offset == 0 ? $0.element : "  " + $0.element }.joined(separator: "\n")
    }
}

/// COPY INTO a stage from a table or a query: unloading rows into files. It needs a warehouse.
public struct SnowflakeCopyIntoStage: Hashable, Sendable {
    /// Where the rows come from.
    public enum Source: Hashable, Sendable {
        case table(RelationalObjectRef)
        /// A SELECT, written as it runs.
        case query(String)
    }

    /// The folder the files go in (ending with "/"), or a name the files' names start with (`exports/orders_`).
    public var target: SnowflakeStageLocation
    public var source: Source
    /// An expression whose values make folders under the target (`TO_VARCHAR(PLACED_ON, 'YYYY/MM')`); "" for none.
    public var partitionBy = ""
    public var fileFormat: SnowflakeFileFormatChoice = .stageDefault
    /// The first line of CSV files names the columns.
    public var header = false
    /// One file rather than as many as the warehouse writes at once.
    public var single = false
    /// The largest a file gets, in bytes; nil for Snowflake's 16 MB.
    public var maxFileSize: Int64?
    /// Files already there with the same names are replaced.
    public var overwrite = false
    /// The query's ID goes in the files' names, so a later unload never replaces them.
    public var includeQueryID = false

    public init(target: SnowflakeStageLocation, source: Source) {
        self.target = target
        self.source = source
    }

    /// Why it can't run yet, in a sentence; nil when it can.
    public var problem: String? {
        if case .query(let text) = source, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Type the query whose rows go in the files." }
        if single, !partitionBy.trimmingCharacters(in: .whitespaces).isEmpty { return "Partitioned rows go in several files, so they can’t go in a single one." }
        if includeQueryID, single || overwrite { return "File names with the query’s ID can’t go with a single file or with replacing files." }
        if let type = fileFormat.type, !type.canUnload { return "COPY INTO a stage writes CSV, JSON or Parquet files." }
        if case .inline(let settings) = fileFormat, let problem = settings.problem { return problem }
        if let size = maxFileSize, size <= 0 { return "The largest file size is a number of bytes." }
        return nil
    }

    /// `COPY INTO @stage/path/ FROM DB.S.TABLE`, then PARTITION BY, the file format, the options (DETAILED_OUTPUT on,
    /// so the results list each file) and HEADER, a clause a line.
    public var sql: String {
        var lines = ["COPY INTO " + target.sql]
        switch source {
        case .table(let ref):
            lines.append("FROM " + SnowflakeNames.qualified(ref))
        case .query(let text):
            var query = text.trimmingCharacters(in: .whitespacesAndNewlines)
            while query.hasSuffix(";") { query = String(query.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
            lines.append("FROM (" + query + ")")
        }
        let partition = partitionBy.trimmingCharacters(in: .whitespacesAndNewlines)
        if !partition.isEmpty { lines.append("PARTITION BY (" + partition + ")") }
        if let format = fileFormat.clause { lines.append(format) }
        var options: [String] = []
        if overwrite { options.append("OVERWRITE = TRUE") }
        if single { options.append("SINGLE = TRUE") }
        if let maxFileSize { options.append("MAX_FILE_SIZE = \(maxFileSize)") }
        if includeQueryID { options.append("INCLUDE_QUERY_ID = TRUE") }
        options.append("DETAILED_OUTPUT = TRUE")
        lines.append(options.joined(separator: " "))
        if header { lines.append("HEADER = TRUE") }
        return lines.enumerated().map { $0.offset == 0 ? $0.element : "  " + $0.element }.joined(separator: "\n")
    }
}

// MARK: Results

/// What a COPY did with one file: loading it into a table (its status, rows, errors and the first one) or unloading
/// rows into it (its size and rows).
public struct SnowflakeCopyFileResult: Hashable, Sendable, Identifiable {
    /// The file: its path as the results give it.
    public var file: String
    /// LOADED, PARTIALLY_LOADED, LOAD_FAILED, LOAD_SKIPPED; UNLOADED for a file written.
    public var status: String
    public var rowsParsed: Int64?
    /// Rows loaded into the table, or unloaded into the file.
    public var rows: Int64?
    /// A written file's size, in bytes.
    public var size: Int64?
    /// How many errors the file may have before it's skipped, and how many it had.
    public var errorLimit: Int64?
    public var errorsSeen: Int64?
    /// The first error, where it was, and the column.
    public var firstError: String
    public var firstErrorLine: Int64?
    public var firstErrorCharacter: Int64?
    public var firstErrorColumn: String

    public init(file: String, status: String, rowsParsed: Int64? = nil, rows: Int64? = nil, size: Int64? = nil, errorLimit: Int64? = nil,
                errorsSeen: Int64? = nil, firstError: String = "", firstErrorLine: Int64? = nil, firstErrorCharacter: Int64? = nil,
                firstErrorColumn: String = "") {
        self.file = file
        self.status = status
        self.rowsParsed = rowsParsed
        self.rows = rows
        self.size = size
        self.errorLimit = errorLimit
        self.errorsSeen = errorsSeen
        self.firstError = firstError
        self.firstErrorLine = firstErrorLine
        self.firstErrorCharacter = firstErrorCharacter
        self.firstErrorColumn = firstErrorColumn
    }

    public var id: String { file }

    /// The file was loaded (every row, or some of them with ON_ERROR = CONTINUE) or written.
    public var succeeded: Bool {
        let status = status.uppercased()
        return status == "LOADED" || status == "UNLOADED" || status == "PARTIALLY_LOADED"
    }

    /// The status in words: "Loaded", "Partly loaded", "Failed", "Skipped".
    public var statusText: String {
        switch status.uppercased() {
        case "LOADED": "Loaded"
        case "PARTIALLY_LOADED": "Partly loaded"
        case "LOAD_FAILED": "Failed"
        case "LOAD_SKIPPED": "Skipped"
        case "UNLOADED": "Written"
        default: status.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

/// An error a COPY that only checks files found (VALIDATION_MODE = RETURN_ERRORS).
public struct SnowflakeCopyError: Hashable, Sendable, Identifiable {
    public var id: Int
    public var error: String
    public var file: String
    public var line: Int64?
    public var character: Int64?
    public var category: String
    public var code: String
    public var column: String
    public var rowNumber: Int64?
    /// The record as it is in the file.
    public var rejectedRecord: String
}

/// What a COPY returned: each file's result (loading or unloading), the errors a check found, or the rows a check
/// returned (as a table's rows); for a COPY that found no files, Snowflake's sentence.
public struct SnowflakeCopyResult: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case load, unload, errors, rows, message
    }

    public var kind: Kind
    public var files: [SnowflakeCopyFileResult] = []
    public var errors: [SnowflakeCopyError] = []
    /// A check's rows, or anything else COPY returned: its columns and rows as they came.
    public var columns: [String] = []
    public var rows: [RelationalRow] = []
    /// What Snowflake said when it had nothing else ("Copy executed with 0 files processed.").
    public var message: String?
    /// An unload's totals, when its results don't list each file.
    public var rowsUnloaded: Int64?
    public var inputBytes: Int64?
    public var outputBytes: Int64?

    public init(kind: Kind) {
        self.kind = kind
    }

    /// A COPY's result set, read by its columns: a load's (`file`, `status`, `rows_parsed`, `rows_loaded`,
    /// `error_limit`, `errors_seen`, `first_error`, `first_error_line`, `first_error_character`,
    /// `first_error_column_name`), an unload's (`file_name`, `file_size`, `row_count`, or the totals `rows_unloaded`,
    /// `input_bytes`, `output_bytes`), a check's errors (`error`, `file`, `line`, `character`, `category`, `code`,
    /// `column_name`, `row_number`, `rejected_record`), Snowflake's sentence (`status` alone), nothing at all, else rows.
    public init(columns: [String], rows: [RelationalRow]) {
        let names = columns.map { $0.lowercased() }
        let read = rows.map { SnowflakeShowRow(columns: names, row: $0) }
        let has = Set(names)
        if names.isEmpty {
            self.init(kind: .message)
        } else if has.contains("file"), has.contains("status") {
            self.init(kind: .load)
            files = read.map { row in
                SnowflakeCopyFileResult(file: row["file"] ?? "", status: row["status"] ?? "", rowsParsed: row.int64("rows_parsed"), rows: row.int64("rows_loaded"),
                                        errorLimit: row.int64("error_limit"), errorsSeen: row.int64("errors_seen"), firstError: row["first_error"] ?? "",
                                        firstErrorLine: row.int64("first_error_line"), firstErrorCharacter: row.int64("first_error_character"),
                                        firstErrorColumn: row["first_error_column_name"] ?? "")
            }
        } else if has.contains("file_name"), has.contains("row_count") {
            self.init(kind: .unload)
            files = read.map { row in
                SnowflakeCopyFileResult(file: row["file_name"] ?? "", status: "UNLOADED", rows: row.int64("row_count"), size: row.int64("file_size"))
            }
        } else if has.contains("rows_unloaded") {
            self.init(kind: .unload)
            rowsUnloaded = read.first?.int64("rows_unloaded")
            inputBytes = read.first?.int64("input_bytes")
            outputBytes = read.first?.int64("output_bytes")
        } else if has.contains("error"), has.contains("rejected_record") || has.contains("category") {
            self.init(kind: .errors)
            errors = read.enumerated().map { index, row in
                SnowflakeCopyError(id: index, error: row["error"] ?? "", file: row["file"] ?? "", line: row.int64("line"), character: row.int64("character"),
                                   category: row["category"] ?? "", code: row["code"] ?? "", column: row["column_name"] ?? "",
                                   rowNumber: row.int64("row_number"), rejectedRecord: row["rejected_record"] ?? "")
            }
        } else if names == ["status"] {
            self.init(kind: .message)
            message = read.first?["status"]
        } else {
            self.init(kind: .rows)
        }
        self.columns = columns
        self.rows = rows
    }

    /// What it did, in a sentence: "3 files: 2 loaded (1,200 rows), 1 failed.", "2 files written (1,200 rows, 48 KB).",
    /// "No errors found.", "Copy executed with 0 files processed."
    public var summary: String {
        func count(_ number: Int, _ one: String, _ many: String) -> String { number == 1 ? "1 \(one)" : "\(number.formatted()) \(many)" }
        func rows(_ number: Int64) -> String { number == 1 ? "1 row" : "\(number.formatted()) rows" }
        switch kind {
        case .message:
            return message ?? "Nothing was copied."
        case .errors:
            return errors.isEmpty ? "No errors found: the files would load." : count(errors.count, "error", "errors") + " found; nothing was loaded."
        case .rows:
            return count(self.rows.count, "row", "rows") + " as they would be loaded; nothing was loaded."
        case .unload:
            if files.isEmpty {
                guard let rowsUnloaded else { return "Nothing was written." }
                return rows(rowsUnloaded) + " unloaded" + (outputBytes.map { ", " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "") + "."
            }
            let total = files.reduce(Int64(0)) { $0 + ($1.rows ?? 0) }, size = files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
            return count(files.count, "file", "files") + " written (" + rows(total) + ", " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file) + ")."
        case .load:
            guard !files.isEmpty else { return "No files were loaded." }
            let loaded = files.filter(\.succeeded)
            let total = loaded.reduce(Int64(0)) { $0 + ($1.rows ?? 0) }
            var parts = ["\(loaded.count.formatted()) loaded (" + rows(total) + ")"]
            let failed = files.filter { $0.status.uppercased() == "LOAD_FAILED" }.count
            let skipped = files.filter { $0.status.uppercased() == "LOAD_SKIPPED" }.count
            if failed > 0 { parts.append("\(failed.formatted()) failed") }
            if skipped > 0 { parts.append("\(skipped.formatted()) skipped") }
            return count(files.count, "file", "files") + ": " + parts.joined(separator: ", ") + "."
        }
    }
}

// MARK: Querying staged files

/// The SELECT that shows a staged file's first rows: `SELECT METADATA$FILE_ROW_NUMBER, $1, $2 … FROM @stage/path`
/// with a named file format (`FILE_FORMAT => 'DB.S.NAME'`, else the stage's own). It needs a warehouse.
public enum SnowflakeStagePreview {
    /// The SELECT of a file's first `rows` rows: `columns` of them (`$1` … `$n`) for a CSV file, `$1` (each record
    /// whole) for a semi-structured one. A path a bare location can't hold is read from its folder with a PATTERN
    /// matching its name.
    public static func sql(_ file: SnowflakeStageLocation, format: RelationalObjectRef?, semiStructured: Bool = false, columns: Int = 10,
                           rows: Int = 100) -> String {
        let count = semiStructured ? 1 : max(1, min(columns, 500))
        let values = (1...count).map { "$\($0)" }.joined(separator: ", ")
        var from = file
        var arguments: [String] = []
        if let format { arguments.append("FILE_FORMAT => " + SnowflakeNames.literal(SnowflakeNames.qualified(format))) }
        if file.sql.hasPrefix("'") {
            // A FROM can't take a quoted location: read the stage's top and match the file's path.
            from = SnowflakeStageLocation(file.stage)
            arguments.append("PATTERN => " + SnowflakeNames.literal(".*" + SnowflakeStageFiles.regexEscaped(file.path)))
        }
        return "SELECT METADATA$FILE_ROW_NUMBER AS ROW_NUMBER, " + values + "\nFROM " + from.sql
            + (arguments.isEmpty ? "" : " (" + arguments.joined(separator: ", ") + ")") + "\nLIMIT \(max(1, rows))"
    }
}

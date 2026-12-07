import Foundation

/// A row COPY couldn't load, as Redshift's load-error tables list it.
public struct RedshiftLoadError: Hashable, Sendable {
    /// The file in S3 it came from.
    public var file: String
    public var line: Int?
    public var column: String
    /// The column's type as Redshift names it.
    public var type: String
    /// Where in the line the value starts, counted from 0.
    public var position: Int?
    /// Redshift's load error code (1200 to 1224, and others).
    public var code: Int?
    public var message: String
    /// The line and the value as they were in the file (provisioned clusters' STL_LOAD_ERRORS has them).
    public var rawLine: String?
    public var rawValue: String?

    public init(file: String, line: Int?, column: String, type: String, position: Int?, code: Int?, message: String, rawLine: String? = nil,
                rawValue: String? = nil) {
        self.file = file
        self.line = line
        self.column = column
        self.type = type
        self.position = position
        self.code = code
        self.message = message
        self.rawLine = rawLine
        self.rawValue = rawValue
    }
}

/// What a COPY or an UNLOAD did, as its sheet reports it.
public struct RedshiftS3Outcome: Hashable, Sendable {
    /// The rows loaded or unloaded, as `pg_last_copy_count()` or `pg_last_unload_count()` said; nil when they couldn't be asked.
    public var rows: Int?
    /// Redshift's refusal when the statement failed; nil when it ran.
    public var failure: String?
    /// The rows a COPY couldn't load, at most `RedshiftS3Runs.errorLimit` of them.
    public var loadErrors: [RedshiftLoadError]

    public init(rows: Int? = nil, failure: String? = nil, loadErrors: [RedshiftLoadError] = []) {
        self.rows = rows
        self.failure = failure
        self.loadErrors = loadErrors
    }

    public var succeeded: Bool { failure == nil }
}

/// Runs a COPY or an UNLOAD on a connection nothing else uses meanwhile (a pooled one lent to it alone), outside a
/// transaction, and asks the same connection what it did: `pg_last_copy_count()` and the load errors for a COPY,
/// `pg_last_unload_count()` for an UNLOAD. The questions go to the session that ran the statement, as Redshift answers
/// them for that session only, and are only asked when there's something to tell: Serverless bills every query.
public enum RedshiftS3Runs {
    /// The most load errors the sheet lists.
    public static let errorLimit = 100

    public static let lastCopyCountSQL = "SELECT pg_last_copy_count()"
    public static let lastUnloadCountSQL = "SELECT pg_last_unload_count()"

    /// A provisioned cluster's load errors for the session's last COPY, with the lines as they were in the files.
    public static let stlLoadErrorsSQL = "SELECT TRIM(filename), line_number, TRIM(colname), TRIM(\"type\"), \"position\", err_code, TRIM(err_reason), "
        + "TRIM(raw_line), TRIM(raw_field_value) FROM stl_load_errors WHERE query = pg_last_copy_id() ORDER BY line_number, \"position\" LIMIT \(errorLimit)"

    /// Serverless's load errors for the session's last COPY that had any (SYS_LOAD_ERROR_DETAIL, which provisioned
    /// clusters have too).
    public static let sysLoadErrorsSQL = "SELECT TRIM(file_name), line_number, TRIM(column_name), TRIM(column_type), \"position\", error_code, TRIM(error_message) "
        + "FROM sys_load_error_detail WHERE session_id = pg_backend_pid() AND query_id = (SELECT MAX(query_id) FROM sys_load_error_detail "
        + "WHERE session_id = pg_backend_pid()) ORDER BY line_number, \"position\" LIMIT \(errorLimit)"

    /// The load-errors query for a deployment.
    public static func loadErrorsSQL(for deployment: RedshiftDeployment) -> String {
        deployment == .serverless ? sysLoadErrorsSQL : stlLoadErrorsSQL
    }

    /// Runs a COPY and gathers what it did. `allowsErrors` (MAXERROR above 0) means rows may have failed though the COPY
    /// ran, so their errors are asked for too.
    public static func copy(_ sql: String, allowsErrors: Bool, deployment: RedshiftDeployment, on connection: any RelationalConnection) async throws -> RedshiftS3Outcome {
        do {
            _ = try await connection.execute(sql)
        } catch let error where RelationalTransferErrors.isServerRefusal(error) {
            let message = RelationalTransferErrors.message(error)
            let errors = mentionsLoadErrors(message) ? (try? await loadErrors(deployment: deployment, on: connection)) ?? [] : []
            return RedshiftS3Outcome(rows: 0, failure: message, loadErrors: errors)
        }
        let rows = try? await count(lastCopyCountSQL, on: connection)
        let errors = allowsErrors ? (try? await loadErrors(deployment: deployment, on: connection)) ?? [] : []
        return RedshiftS3Outcome(rows: rows, loadErrors: errors)
    }

    /// Runs an UNLOAD and gathers how many rows it wrote.
    public static func unload(_ sql: String, on connection: any RelationalConnection) async throws -> RedshiftS3Outcome {
        do {
            _ = try await connection.execute(sql)
        } catch let error where RelationalTransferErrors.isServerRefusal(error) {
            return RedshiftS3Outcome(failure: RelationalTransferErrors.message(error))
        }
        return RedshiftS3Outcome(rows: try? await count(lastUnloadCountSQL, on: connection))
    }

    /// Whether Redshift's refusal says the rows' errors are in its load-error tables, as a COPY that failed on its data
    /// does ("Check 'stl_load_errors' system table for details.").
    static func mentionsLoadErrors(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("stl_load_errors") || lowered.contains("sys_load_error_detail")
    }

    /// The load errors of the connection's last COPY.
    static func loadErrors(deployment: RedshiftDeployment, on connection: any RelationalConnection) async throws -> [RedshiftLoadError] {
        loadErrors(from: try await connection.query(loadErrorsSQL(for: deployment)))
    }

    /// The load errors in a result of `stlLoadErrorsSQL` or `sysLoadErrorsSQL`.
    static func loadErrors(from result: RelationalResult) -> [RedshiftLoadError] {
        result.rows.map { row in
            func text(_ index: Int) -> String? { index < row.count ? row[index] : nil }
            func number(_ index: Int) -> Int? { text(index).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
            return RedshiftLoadError(file: text(0) ?? "", line: number(1), column: text(2) ?? "", type: text(3) ?? "", position: number(4), code: number(5),
                                     message: text(6) ?? "", rawLine: text(7), rawValue: text(8))
        }
    }

    private static func count(_ sql: String, on connection: any RelationalConnection) async throws -> Int? {
        guard let value = try await connection.query(sql).rows.first?.first ?? nil else { return nil }
        return Int(value.trimmingCharacters(in: .whitespaces))
    }

    // MARK: Words

    /// A sentence for what a COPY did: "Amazon Redshift loaded 1,204 rows into public.events."
    public static func copySummary(_ outcome: RedshiftS3Outcome, table: RelationalObjectRef, noLoad: Bool) -> String {
        let name = table.displayName
        guard outcome.succeeded else {
            return "Amazon Redshift loaded nothing into \(name)" + (outcome.loadErrors.isEmpty ? "." : ": the rows it couldn’t load are below.")
        }
        if noLoad { return "The files can be loaded: Amazon Redshift read them through without loading any rows." }
        let loaded = outcome.rows.map { "Amazon Redshift loaded \(rows($0)) into \(name)." } ?? "Amazon Redshift loaded the files into \(name)."
        guard !outcome.loadErrors.isEmpty else { return loaded }
        let skipped = outcome.loadErrors.count == errorLimit ? "at least \(TransferText.number(errorLimit)) rows" : rows(outcome.loadErrors.count)
        return loaded + " It left out \(skipped) it couldn’t load, as MAXERROR allows: they’re below."
    }

    /// A sentence for what an UNLOAD did: "Amazon Redshift wrote 1,204 rows to s3://…".
    public static func unloadSummary(_ outcome: RedshiftS3Outcome, destination: String) -> String {
        guard outcome.succeeded else { return "Amazon Redshift wrote nothing to \(destination)." }
        return outcome.rows.map { "Amazon Redshift wrote \(rows($0)) to \(destination)." } ?? "Amazon Redshift wrote the rows to \(destination)."
    }

    private static func rows(_ count: Int) -> String {
        count == 1 ? "1 row" : "\(TransferText.number(count)) rows"
    }
}

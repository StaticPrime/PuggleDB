import Foundation

/// Which columns ANALYZE reads.
public enum RedshiftHealthAnalyzeColumns: Hashable, Sendable {
    /// `ALL COLUMNS`, Redshift's default.
    case all
    /// `PREDICATE COLUMNS`: those queries have filtered, joined or grouped on, and the distribution and sort keys.
    /// Redshift analyzes every column of a table without any.
    case predicate
    /// The columns named, of one table.
    case chosen([String])
}

/// What an ANALYZE is to do: its table (or every table in the database), its columns, and whether to analyze even
/// tables that have hardly changed.
public struct RedshiftHealthAnalyzeOptions: Hashable, Sendable {
    /// The table or materialized view; nil analyzes every table in the connected database, the system catalog's
    /// included.
    public var table: RelationalObjectRef?
    public var columns: RedshiftHealthAnalyzeColumns
    /// `VERBOSE`: Redshift reports each table as it goes.
    public var verbose: Bool
    /// Sets `analyze_threshold_percent` for the run: Redshift skips a table when fewer of its rows than this share
    /// changed since its last ANALYZE. 0 analyzes every table; nil keeps the session's, 10 by default.
    public var thresholdPercent: Double?
    /// The table is a materialized view, which Redshift analyzes whole, without a column list.
    public var isMaterializedView: Bool

    public init(table: RelationalObjectRef? = nil, columns: RedshiftHealthAnalyzeColumns = .all, verbose: Bool = true, thresholdPercent: Double? = nil,
                isMaterializedView: Bool = false) {
        self.table = table
        self.columns = columns
        self.verbose = verbose
        self.thresholdPercent = thresholdPercent
        self.isMaterializedView = isMaterializedView
    }
}

/// A row of SYS_ANALYZE_HISTORY: one ANALYZE of one table, the person's or Redshift's own.
public struct RedshiftHealthAnalyzeRecord: Hashable, Sendable, Identifiable {
    /// Its place in the list it was read in, which tells rows apart.
    public var id: Int
    public var transactionID: Int64?
    public var userID: Int?
    public var database: String
    /// Empty when the view doesn't give it: AWS's page lists the columns without `schema_name`, and its sample has it.
    public var schema: String
    public var table: String
    public var tableID: Int64?
    /// Redshift ran it on its own.
    public var isAutomatic: Bool
    /// "Full", "Skipped" or "PredicateColumn".
    public var status: String
    public var start: Date?
    public var end: Date?
    public var rows: Int64?
    /// Rows changed since the ANALYZE before it.
    public var modifiedRows: Int64?
    /// `analyze_threshold_percent` when it ran.
    public var thresholdPercent: Double?
    /// When the table was analyzed before.
    public var lastAnalyzed: Date?

    public init(id: Int, transactionID: Int64? = nil, userID: Int? = nil, database: String = "", schema: String = "", table: String, tableID: Int64? = nil,
                isAutomatic: Bool = false, status: String, start: Date? = nil, end: Date? = nil, rows: Int64? = nil, modifiedRows: Int64? = nil,
                thresholdPercent: Double? = nil, lastAnalyzed: Date? = nil) {
        self.id = id
        self.transactionID = transactionID
        self.userID = userID
        self.database = database
        self.schema = schema
        self.table = table
        self.tableID = tableID
        self.isAutomatic = isAutomatic
        self.status = status
        self.start = start
        self.end = end
        self.rows = rows
        self.modifiedRows = modifiedRows
        self.thresholdPercent = thresholdPercent
        self.lastAnalyzed = lastAnalyzed
    }

    /// "sales" or "public.sales".
    public var tableTitle: String { schema.isEmpty ? table : schema + "." + table }

    /// "All columns", "Predicate columns", "Skipped".
    public var statusTitle: String {
        switch status.lowercased() {
        case "full": "All columns"
        case "predicatecolumn", "predicate column", "predicate columns": "Predicate columns"
        case "skipped": "Skipped"
        default: status
        }
    }

    /// How long it took, in seconds.
    public var duration: Double? {
        guard let start, let end else { return nil }
        return max(end.timeIntervalSince(start), 0)
    }

    /// The share of the table's rows that changed since the ANALYZE before it, in percent.
    public var modifiedPercent: Double? {
        guard let rows, rows > 0, let modifiedRows else { return nil }
        return Double(modifiedRows) * 100 / Double(rows)
    }
}

/// ANALYZE: its statements, what's wrong with one before it runs, its review, its outcome, and its history.
public enum RedshiftHealthAnalyze {
    /// Redshift's `analyze_threshold_percent` unless a session sets another.
    public static let defaultThresholdPercent = 10.0

    /// The statements in order: `SET analyze_threshold_percent TO 0` first when the options set it, then `ANALYZE
    /// VERBOSE public.sales (qtysold, pricepaid)`, `ANALYZE public.sales PREDICATE COLUMNS`, `ANALYZE VERBOSE`.
    public static func statements(_ options: RedshiftHealthAnalyzeOptions, dialect: RedshiftDialect = RedshiftDialect()) -> [String] {
        var statements: [String] = []
        if let threshold = options.thresholdPercent { statements.append("SET analyze_threshold_percent TO " + number(threshold)) }
        var parts = ["ANALYZE"]
        if options.verbose { parts.append("VERBOSE") }
        if let table = options.table {
            var name = dialect.qualifiedName(RelationalObjectRef(database: "", schema: table.schema, name: table.name))
            if case .chosen(let columns) = options.columns, !columns.isEmpty {
                name += " (" + columns.map(dialect.quoteIdentifier).joined(separator: ", ") + ")"
            }
            parts.append(name)
        }
        switch options.columns {
        case .all: parts.append("ALL COLUMNS")
        case .predicate: parts.append("PREDICATE COLUMNS")
        case .chosen: break
        }
        statements.append(parts.joined(separator: " "))
        return statements
    }

    /// What keeps an ANALYZE from running as it's set, a sentence each.
    public static func problems(_ options: RedshiftHealthAnalyzeOptions, isReadOnly: Bool = false) -> [String] {
        var problems: [String] = []
        if isReadOnly { problems.append(DatabaseError.readOnly.errorDescription ?? "This connection is read-only.") }
        if case .chosen(let columns) = options.columns {
            if options.table == nil {
                problems.append("Choose the table whose columns to analyze.")
            } else if options.isMaterializedView {
                problems.append("Redshift analyzes a materialized view whole: it takes no list of columns for one.")
            } else if columns.isEmpty {
                problems.append("Choose at least one column.")
            }
        }
        if let threshold = options.thresholdPercent, !(0...100).contains(threshold) || !threshold.isFinite {
            problems.append("The threshold is a percentage from 0 to 100.")
        }
        return problems
    }

    /// The review of an ANALYZE: its statements, what it locks, how long it may take, and what else to know first.
    public static func change(_ options: RedshiftHealthAnalyzeOptions, table: RedshiftHealthTable? = nil, deployment: RedshiftDeployment = .provisioned,
                              dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftHealthChange {
        let locks = "ANALYZE reads a sample of the rows and updates the planner’s statistics; it doesn’t change the data."
        var duration = options.table == nil
            ? "Analyzing a whole database reads every table that needs it, one after another, and uses the cluster’s resources while it runs: run "
                + "it when the workload is light."
            : "It uses the cluster’s resources while it runs, more on a big table: run it when the workload is light."
        if let table, let size = table.sizeMB { duration += " \(table.name) takes \(RedshiftHealthText.megabytes(size))." }
        if deployment == .serverless { duration += " Serverless bills the compute it uses while it runs." }

        var notes: [String] = []
        if let threshold = options.thresholdPercent {
            notes.append(threshold == 0
                ? "With the threshold at 0, it analyzes even tables none of whose rows changed since they were last analyzed."
                : "It skips any table fewer than \(number(threshold))% of whose rows changed since it was last analyzed.")
        } else {
            notes.append("Redshift skips a table fewer than \(number(defaultThresholdPercent))% of whose rows changed since it was last analyzed, "
                + "and says ANALYZE SKIP. Set the threshold to 0 to analyze it anyway.")
        }
        switch options.columns {
        case .all: notes.append("It reads every column.")
        case .predicate:
            notes.append("It reads only the columns queries have filtered, joined or grouped on, and the distribution and sort keys. Redshift "
                + "reads every column of a table it has no such columns for.")
        case .chosen(let columns):
            notes.append("It reads only " + columns.joined(separator: ", ") + ".")
        }
        if options.table == nil { notes.append("With no table named, it also analyzes the system catalog’s tables.") }
        if let table, let stale = table.statsOff {
            notes.append("\(table.name)’s statistics are \(RedshiftHealthText.percent(stale)) stale now.")
        }
        notes.append("It runs on a connection of its own, outside any transaction.")
        return RedshiftHealthChange(statements: statements(options, dialect: dialect), locks: locks, duration: duration, notes: notes)
    }

    /// What an ANALYZE did, in a sentence, from what the server sent back: skipped, analyzed, or analyzed every column
    /// for want of predicate columns.
    public static func outcome(_ runs: [RedshiftHealthStatementRun], options: RedshiftHealthAnalyzeOptions) -> String {
        let lines = runs.flatMap(\.lines).map { $0.uppercased() }
        let what = options.table.map { $0.schema.isEmpty ? $0.name : $0.schema + "." + $0.name } ?? "The database"
        if lines.contains(where: { $0.contains("ANALYZE SKIP") }) {
            return options.table == nil
                ? "Analyzed the tables that needed it: Redshift skipped those that had hardly changed."
                : "Redshift skipped \(what): too few of its rows changed since it was last analyzed. Set the threshold to 0 to analyze it anyway."
        }
        if lines.contains(where: { $0.contains("NO PREDICATE COLUMNS") }) {
            return "Analyzed every column of \(what): Redshift had no predicate columns for it yet."
        }
        return options.table == nil ? "Analyzed the database." : "Analyzed \(what)."
    }

    /// The latest ANALYZE runs in SYS_ANALYZE_HISTORY, newest first: every table's, or one table's. Superusers only.
    public static func historySQL(tableID: Int64? = nil, limit: Int = 200) -> String {
        "SELECT * FROM sys_analyze_history" + (tableID.map { " WHERE table_id = \($0)" } ?? "") + " ORDER BY start_time DESC LIMIT \(max(limit, 1))"
    }

    public static func records(from result: RelationalResult) -> [RedshiftHealthAnalyzeRecord] {
        RedshiftHealthRows(result).rows.enumerated().map { index, row in
            RedshiftHealthAnalyzeRecord(
                id: index, transactionID: row.int64("transaction_id"), userID: row.int("user_id"), database: row.string("database_name"),
                schema: row.string("schema_name"), table: row.string("table_name"), tableID: row.int64("table_id"),
                isAutomatic: row.flag("is_automatic") ?? false, status: row.string("status"), start: row.date("start_time"), end: row.date("end_time"),
                rows: row.int64("rows"), modifiedRows: row.int64("modified_rows"), thresholdPercent: row.double("analyze_threshold_percent"),
                lastAnalyzed: row.date("last_analyze_time"))
        }
    }

    public static func history(tableID: Int64? = nil, limit: Int = 200, in database: String, on session: any RelationalSession) async throws
        -> [RedshiftHealthAnalyzeRecord] {
        records(from: try await session.query(historySQL(tableID: tableID, limit: limit), in: database))
    }

    /// A threshold as SQL writes it: "0", "15", "0.01".
    static func number(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }
}

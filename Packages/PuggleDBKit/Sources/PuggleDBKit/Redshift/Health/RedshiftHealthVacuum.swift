import Foundation

/// The kinds of VACUUM Redshift runs. FULL, its default, both sorts a table and reclaims the space its deleted rows
/// leave; the others do part of that, or more.
public enum RedshiftHealthVacuumKind: String, Hashable, Sendable, CaseIterable, Identifiable {
    case full = "FULL"
    case sortOnly = "SORT ONLY"
    case deleteOnly = "DELETE ONLY"
    case reindex = "REINDEX"
    case recluster = "RECLUSTER"

    public var id: String { rawValue }

    /// "Full", "Sort Only", "Delete Only", "Reindex", "Recluster".
    public var title: String {
        switch self {
        case .full: "Full"
        case .sortOnly: "Sort Only"
        case .deleteOnly: "Delete Only"
        case .reindex: "Reindex"
        case .recluster: "Recluster"
        }
    }

    /// What it does, in a sentence or two.
    public var summary: String {
        switch self {
        case .full:
            "Sorts the rows and reclaims the space deleted rows leave. It’s what VACUUM does when no kind is named."
        case .sortOnly:
            "Sorts the rows without reclaiming the space deleted rows leave."
        case .deleteOnly:
            "Reclaims the space deleted rows leave, without sorting. Redshift does this in the background by itself, so it’s rarely needed."
        case .reindex:
            "For a table with an interleaved sort key: works out how the sort key’s values are spread, then runs a full vacuum."
        case .recluster:
            "Sorts only the parts of the table that aren’t sorted yet, leaving the sorted part as it is, and doesn’t reclaim all of the "
                + "deleted rows’ space: quicker on big tables that take new rows often."
        }
    }

    /// It works on one table only: REINDEX and RECLUSTER.
    public var needsTable: Bool { self == .reindex || self == .recluster }
    /// It takes TO n PERCENT: all but REINDEX and RECLUSTER.
    public var takesThreshold: Bool { !needsTable }
    /// BOOST does something for it: all but REINDEX, which refuses it, and DELETE ONLY, which ignores it.
    public var takesBoost: Bool { self != .reindex && self != .deleteOnly }
    /// It takes FORCE: FULL, DELETE ONLY and REINDEX.
    public var takesForce: Bool { self == .full || self == .deleteOnly || self == .reindex }
    /// It sorts, so a threshold decides whether it sorts at all.
    var sorts: Bool { self != .deleteOnly }
    /// It reclaims deleted rows' space.
    var reclaims: Bool { self != .sortOnly }

    /// The kind SYS_VACUUM_HISTORY's `vacuum_type` names ("Full", "Sort", "Delete", "Reindex", "Recluster"); nil for
    /// another word.
    public init?(historyType: String) {
        switch historyType.trimmingCharacters(in: .whitespaces).lowercased() {
        case "full": self = .full
        case "sort", "sort only": self = .sortOnly
        case "delete", "delete only": self = .deleteOnly
        case "reindex": self = .reindex
        case "recluster": self = .recluster
        default: return nil
        }
    }
}

/// What a VACUUM is to do: its kind, its table (or every table in the database), and its options.
public struct RedshiftHealthVacuumOptions: Hashable, Sendable {
    public var kind: RedshiftHealthVacuumKind
    /// The table or materialized view; nil vacuums every table in the connected database, one after another.
    public var table: RelationalObjectRef?
    /// `TO n PERCENT`: it skips sorting when at least n% of the rows are sorted, and reclaims space until at least n% of
    /// the rows aren't deleted. Nil keeps Redshift's default, 95.
    public var thresholdPercent: Int?
    /// `BOOST`: more memory and disk as they're free, in one pass that blocks updates and deletes on the table until it
    /// ends.
    public var boost: Bool
    /// `FORCE`: reclaims every deleted row even when materialized views on the table haven't caught up with them.
    public var force: Bool
    /// The table is a materialized view: Redshift vacuums the table under it, with FULL, SORT ONLY or DELETE ONLY.
    public var isMaterializedView: Bool

    public init(kind: RedshiftHealthVacuumKind = .full, table: RelationalObjectRef? = nil, thresholdPercent: Int? = nil, boost: Bool = false,
                force: Bool = false, isMaterializedView: Bool = false) {
        self.kind = kind
        self.table = table
        self.thresholdPercent = thresholdPercent
        self.boost = boost
        self.force = force
        self.isMaterializedView = isMaterializedView
    }
}

/// A VACUUM running now: from SVV_VACUUM_PROGRESS on a provisioned cluster, or a SYS_VACUUM_HISTORY row that hasn't
/// ended.
public struct RedshiftHealthRunningVacuum: Hashable, Sendable {
    /// The table, as the view names it.
    public var table: String
    /// What it's doing: "Sort", "Merge", "Delete", "Initialize".
    public var status: String
    /// Redshift's estimate of the time left ("5m 10s"), once it has one.
    public var timeRemaining: String?

    public init(table: String, status: String, timeRemaining: String? = nil) {
        self.table = table
        self.status = status
        self.timeRemaining = timeRemaining
    }
}

/// A row of SVV_VACUUM_PROGRESS: the VACUUM running now, or the last one when none is.
public struct RedshiftHealthVacuumProgress: Hashable, Sendable {
    public var table: String
    /// "Initialize", "Sort", "Merge", "Delete", "Select", "Building INTERLEAVED SORTKEY order", or "Complete",
    /// "Skipped" and "Failed" once it has ended.
    public var status: String
    /// "5m 10s"; nil until the first sort is done, and once it has ended.
    public var timeRemaining: String?

    public init(table: String, status: String, timeRemaining: String? = nil) {
        self.table = table
        self.status = status
        self.timeRemaining = timeRemaining
    }

    /// It's still working.
    public var isRunning: Bool { !RedshiftHealthVacuum.hasEnded(status) }

    /// "Sort: about 5m 10s left", "Merge", "Complete".
    public var sentence: String {
        guard isRunning, let timeRemaining else { return status }
        return "\(status): about \(timeRemaining) left"
    }
}

/// A row of SYS_VACUUM_HISTORY: one vacuum of one table, the person's or Redshift's own, on a cluster or a workgroup.
public struct RedshiftHealthVacuumRecord: Hashable, Sendable, Identifiable {
    /// Its place in the list it was read in, which tells rows apart.
    public var id: Int
    public var queryID: Int64?
    public var transactionID: Int64?
    public var userID: Int?
    public var database: String
    public var schema: String
    public var table: String
    public var tableID: Int64?
    /// The view's `vacuum_type`: "Full", "Sort", "Delete", "Reindex", "Recluster".
    public var type: String
    /// Redshift ran it in the background.
    public var isAutomatic: Bool
    /// "Complete", "Skipped", "Failed", or what it's doing while it runs.
    public var status: String
    public var start: Date?
    /// Nil while it runs.
    public var end: Date?
    /// How long it took, in seconds; nil while it runs.
    public var duration: Double?
    /// Rows stored before it started, deleted ones included.
    public var rowsBefore: Int64?
    public var sizeBeforeMB: Int64?
    public var reclaimableRows: Int64?
    public var reclaimedRows: Int64?
    /// Blocks reclaimed, 1 MB each.
    public var reclaimedBlocks: Int64?
    public var sortedRowsBefore: Int64?
    /// The rows it sorted: SYS_VACUUM_HISTORY counts those sorted after it beyond those sorted before.
    public var sortedRowsAdded: Int64?

    public init(id: Int, queryID: Int64? = nil, transactionID: Int64? = nil, userID: Int? = nil, database: String = "", schema: String = "",
                table: String, tableID: Int64? = nil, type: String, isAutomatic: Bool = false, status: String, start: Date? = nil, end: Date? = nil,
                duration: Double? = nil, rowsBefore: Int64? = nil, sizeBeforeMB: Int64? = nil, reclaimableRows: Int64? = nil, reclaimedRows: Int64? = nil,
                reclaimedBlocks: Int64? = nil, sortedRowsBefore: Int64? = nil, sortedRowsAdded: Int64? = nil) {
        self.id = id
        self.queryID = queryID
        self.transactionID = transactionID
        self.userID = userID
        self.database = database
        self.schema = schema
        self.table = table
        self.tableID = tableID
        self.type = type
        self.isAutomatic = isAutomatic
        self.status = status
        self.start = start
        self.end = end
        self.duration = duration
        self.rowsBefore = rowsBefore
        self.sizeBeforeMB = sizeBeforeMB
        self.reclaimableRows = reclaimableRows
        self.reclaimedRows = reclaimedRows
        self.reclaimedBlocks = reclaimedBlocks
        self.sortedRowsBefore = sortedRowsBefore
        self.sortedRowsAdded = sortedRowsAdded
    }

    public var kind: RedshiftHealthVacuumKind? { RedshiftHealthVacuumKind(historyType: type) }

    /// "sales" or "public.sales".
    public var tableTitle: String { schema.isEmpty ? table : schema + "." + table }

    /// It hasn't ended.
    public var isRunning: Bool { end == nil && duration == nil && !RedshiftHealthVacuum.hasEnded(status) }

    /// What it did, in a sentence: "Reclaimed 1,234 deleted rows and 5 MB, and sorted 10,000 rows, in 3 min 2 s."
    public var sentence: String {
        let status = status.lowercased()
        if isRunning { return "Running: \(self.status)." }
        if status.hasPrefix("skip") { return "Skipped: there was nothing to do." }
        if status.hasPrefix("fail") { return "Failed." }
        var did: [String] = []
        if let rows = reclaimedRows, rows > 0 {
            let blocks = reclaimedBlocks.map { $0 > 0 ? " and \(RedshiftHealthText.megabytes($0))" : "" } ?? ""
            did.append("reclaimed \(rows.formatted()) deleted \(rows == 1 ? "row" : "rows")" + blocks)
        } else if let blocks = reclaimedBlocks, blocks > 0 {
            did.append("reclaimed \(RedshiftHealthText.megabytes(blocks))")
        }
        if let sorted = sortedRowsAdded, sorted > 0 {
            did.append("sorted \(sorted.formatted()) \(sorted == 1 ? "row" : "rows")")
        }
        let time = duration.map(RedshiftHealthText.duration)
        guard !did.isEmpty else { return "Finished" + (time.map { " in \($0)" } ?? "") + ": nothing needed reclaiming or sorting." }
        let text = did.joined(separator: ", and ")
        return text.prefix(1).uppercased() + text.dropFirst() + (time.map { ", in \($0)" } ?? "") + "."
    }
}

/// A row of SVV_VACUUM_SUMMARY (provisioned clusters only): what one vacuum transaction did to one table.
public struct RedshiftHealthVacuumSummary: Hashable, Sendable, Identifiable {
    public var id: Int
    public var table: String
    public var transactionID: Int64?
    /// Sorted partitions its sort phase made.
    public var sortPartitions: Int64?
    /// Merge steps its merge phase took.
    public var mergeIncrements: Int64?
    /// How long it ran, in seconds.
    public var elapsed: Double?
    /// The change in the table's rows: negative when it reclaimed deleted ones.
    public var rowDelta: Int64?
    /// The change in the table's sorted rows.
    public var sortedRowDelta: Int64?
    /// The change in the table's 1 MB blocks.
    public var blockDelta: Int64?

    public init(id: Int, table: String, transactionID: Int64? = nil, sortPartitions: Int64? = nil, mergeIncrements: Int64? = nil, elapsed: Double? = nil,
                rowDelta: Int64? = nil, sortedRowDelta: Int64? = nil, blockDelta: Int64? = nil) {
        self.id = id
        self.table = table
        self.transactionID = transactionID
        self.sortPartitions = sortPartitions
        self.mergeIncrements = mergeIncrements
        self.elapsed = elapsed
        self.rowDelta = rowDelta
        self.sortedRowDelta = sortedRowDelta
        self.blockDelta = blockDelta
    }
}

/// A row of STL_VACUUM (provisioned clusters only): a vacuum of a table starting, finishing or being skipped, with the
/// table's rows and blocks at that moment.
public struct RedshiftHealthVacuumEvent: Hashable, Sendable, Identifiable {
    public var id: Int
    public var transactionID: Int64?
    public var tableID: Int64?
    /// "Started", "Started Delete Only", "Finished", "Skipped (sort only, sorted>=95%)", "[VacuumBG] Started Delete
    /// Only".
    public var status: String
    /// Rows stored, deleted ones included: before for a start, after for a finish.
    public var rows: Int64?
    public var sortedRows: Int64?
    /// 1 MB blocks.
    public var blocks: Int64?
    public var time: Date?
    public var reclaimableRows: Int64?
    public var reclaimableMB: Int64?

    public init(id: Int, transactionID: Int64? = nil, tableID: Int64? = nil, status: String, rows: Int64? = nil, sortedRows: Int64? = nil,
                blocks: Int64? = nil, time: Date? = nil, reclaimableRows: Int64? = nil, reclaimableMB: Int64? = nil) {
        self.id = id
        self.transactionID = transactionID
        self.tableID = tableID
        self.status = status
        self.rows = rows
        self.sortedRows = sortedRows
        self.blocks = blocks
        self.time = time
        self.reclaimableRows = reclaimableRows
        self.reclaimableMB = reclaimableMB
    }

    /// Redshift's automatic vacuum ran it (`[VacuumBG]`).
    public var isAutomatic: Bool { status.uppercased().contains("VACUUMBG") }
}

/// VACUUM: its statement, what's wrong with one before it runs, its review, and reading its progress and history.
///
/// VACUUM can't run inside a transaction block and commits as it goes, so it runs on a connection of its own
/// (`RedshiftHealthRunner`). Two vacuums can't work on one table at once, and releases from before concurrent vacuums
/// run only one at a time on a whole cluster.
public enum RedshiftHealthVacuum {
    /// Redshift's default threshold: it skips sorting a table at least this sorted.
    public static let defaultThresholdPercent = 95

    /// `VACUUM SORT ONLY sales TO 99 PERCENT BOOST`, `VACUUM FULL`, `VACUUM DELETE ONLY public.events FORCE`: the kind is
    /// always named, and the options follow the table as Redshift's syntax has them.
    public static func statement(_ options: RedshiftHealthVacuumOptions, dialect: RedshiftDialect = RedshiftDialect()) -> String {
        var parts = ["VACUUM", options.kind.rawValue]
        if let table = options.table { parts.append(dialect.qualifiedName(RelationalObjectRef(database: "", schema: table.schema, name: table.name))) }
        if let threshold = options.thresholdPercent { parts.append("TO \(threshold) PERCENT") }
        if options.boost { parts.append("BOOST") }
        if options.force { parts.append("FORCE") }
        return parts.joined(separator: " ")
    }

    /// What keeps a VACUUM from running as it's set, a sentence each: options its kind doesn't take, options that need
    /// a table, RECLUSTER on a table it doesn't work on, and a read-only connection. `table` is what Table Health knows
    /// of the table, when it knows it.
    public static func problems(_ options: RedshiftHealthVacuumOptions, table: RedshiftHealthTable? = nil, isReadOnly: Bool = false) -> [String] {
        var problems: [String] = []
        let kind = options.kind
        if isReadOnly { problems.append(DatabaseError.readOnly.errorDescription ?? "This connection is read-only.") }
        if kind.needsTable, options.table == nil { problems.append("VACUUM \(kind.rawValue) works on one table: choose it.") }
        if kind.needsTable, options.isMaterializedView {
            problems.append("VACUUM \(kind.rawValue) doesn’t work on materialized views: Redshift vacuums one with FULL, SORT ONLY or DELETE ONLY.")
        }
        if let threshold = options.thresholdPercent {
            if !kind.takesThreshold {
                problems.append("VACUUM \(kind.rawValue) doesn’t take a threshold.")
            } else if options.table == nil {
                problems.append("A threshold needs a table: Redshift keeps its default for a whole database.")
            }
            if !(0...100).contains(threshold) { problems.append("The threshold is a whole number from 0 to 100.") }
        }
        if options.boost {
            if kind == .reindex {
                problems.append("BOOST doesn’t work with REINDEX.")
            } else if kind == .deleteOnly {
                problems.append("Redshift ignores BOOST with DELETE ONLY.")
            } else if options.table == nil {
                problems.append("BOOST needs a table.")
            }
        }
        if options.force {
            if !kind.takesForce {
                problems.append("FORCE doesn’t work with \(kind.rawValue).")
            } else if options.table == nil {
                problems.append("FORCE needs a table: a whole database can’t be vacuumed with it.")
            }
        }
        if kind == .recluster, let table {
            if table.distribution.style == .all {
                problems.append("RECLUSTER doesn’t work on tables with ALL distribution, as \(table.name) has.")
            }
            if table.sortKey.isInterleaved {
                problems.append("RECLUSTER doesn’t work on tables with an interleaved sort key, as \(table.name) has.")
            }
        }
        return problems
    }

    /// The review of a VACUUM: its statement, what it locks, how long it may take, and what else to know first.
    /// `table` is Table Health's row for its table, `running` the vacuums running now, and `deployment` where it runs.
    public static func change(_ options: RedshiftHealthVacuumOptions, table: RedshiftHealthTable? = nil, running: [RedshiftHealthRunningVacuum] = [],
                              deployment: RedshiftDeployment = .provisioned, dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftHealthChange {
        let kind = options.kind
        var locks = "Queries can read the table while VACUUM works on it. It needs the table to itself for a moment to start, so a load or insert in "
            + "progress can hold it up"
        if options.boost, options.table != nil {
            locks += ", and with BOOST it blocks updates and deletes on the table until it ends."
        } else if kind.reclaims {
            locks += ", and it blocks updates and deletes on the table at times while it reclaims space."
        } else {
            locks += "."
        }
        if options.table == nil { locks += " With no table named, it does this to every table in the database, one after another." }

        var duration: String
        if let table, let size = table.sizeMB {
            duration = "VACUUM takes longer the bigger and the less sorted a table is: \(table.name) takes \(RedshiftHealthText.megabytes(size))"
            if let unsorted = table.unsortedPercent { duration += ", \(RedshiftHealthText.percent(unsorted)) unsorted" }
            if let deleted = table.deletedRows, deleted > 0 { duration += ", with about \(deleted.formatted()) deleted rows" }
            duration += ". It uses the cluster’s resources while it runs, so run it when the workload is light."
        } else if options.table == nil {
            duration = "Vacuuming a whole database can take hours: it vacuums every table that needs it, one after another. Run it when the workload "
                + "is light."
        } else {
            duration = "VACUUM takes longer the bigger and the less sorted a table is, and uses the cluster’s resources while it runs, so run it when "
                + "the workload is light."
        }
        duration += deployment == .serverless
            ? " Serverless bills the compute it uses while it runs."
            : " Its progress shows while it runs, for a superuser."

        var notes: [String] = [kind.summary]
        notes.append("It runs on a connection of its own, outside any transaction, and commits as it goes: it can’t be rolled back. If it stops "
            + "partway, the table stays consistent and the rows it already merged stay sorted; running it again finishes the job.")
        if kind.takesThreshold, options.table != nil {
            let threshold = options.thresholdPercent ?? defaultThresholdPercent
            var parts: [String] = []
            if kind.sorts { parts.append("skips sorting when at least \(threshold)% of the rows are sorted") }
            if kind.reclaims { parts.append("reclaims space until at least \(threshold)% of the rows aren’t deleted") }
            let prefix = options.thresholdPercent == nil ? "At Redshift’s default threshold, \(threshold)%, it " : "At \(threshold)%, it "
            notes.append(prefix + parts.joined(separator: ", and ") + ".")
        } else if kind.sorts, options.table == nil {
            notes.append("It skips sorting any table already \(defaultThresholdPercent)% sorted.")
        }
        if options.force {
            notes.append("FORCE reclaims every deleted row even when materialized views on the table haven’t caught up with them yet. Each of those "
                + "is then recomputed in full on its next refresh, rather than refreshed incrementally.")
        }
        if !running.isEmpty {
            let tables = running.map(\.table).filter { !$0.isEmpty }
            let on = tables.isEmpty ? "" : " on " + tables.joined(separator: ", ")
            notes.append("Another VACUUM is running now\(on). Two can’t work on one table at once, and some Redshift releases run only one VACUUM at "
                + "a time on a cluster, so this one may wait, or fail, until it ends.")
        }
        notes.append("On a table this user may not vacuum, VACUUM ends without an error and does nothing: the history shows what it did.")
        return RedshiftHealthChange(statements: [statement(options, dialect: dialect)], locks: locks, duration: duration, notes: notes)
    }

    // MARK: Progress and history

    /// The VACUUM running now, or the last one when none is (provisioned clusters, superusers). Every column of it, so
    /// rows read by name survive Redshift adding some.
    public static let progressSQL = "SELECT * FROM svv_vacuum_progress"

    public static func progress(from result: RelationalResult) -> [RedshiftHealthVacuumProgress] {
        RedshiftHealthRows(result).rows.map { row in
            RedshiftHealthVacuumProgress(table: row.string("table_name"), status: row.string("status"), timeRemaining: row.text("time_remaining_estimate"))
        }
    }

    /// SVV_VACUUM_PROGRESS's rows. Provisioned clusters only: Serverless doesn't have the view.
    public static func progress(in database: String, on session: any RelationalSession) async throws -> [RedshiftHealthVacuumProgress] {
        progress(from: try await session.query(progressSQL, in: database))
    }

    /// The latest vacuums in SYS_VACUUM_HISTORY, newest first: every table's, or one table's. Redshift shows a user who
    /// isn't a superuser only their own.
    public static func historySQL(tableID: Int64? = nil, limit: Int = 200) -> String {
        "SELECT * FROM sys_vacuum_history" + (tableID.map { " WHERE table_id = \($0)" } ?? "") + " ORDER BY start_time DESC LIMIT \(max(limit, 1))"
    }

    public static func records(from result: RelationalResult) -> [RedshiftHealthVacuumRecord] {
        RedshiftHealthRows(result).rows.enumerated().map { index, row in
            RedshiftHealthVacuumRecord(
                id: index, queryID: row.int64("query_id"), transactionID: row.int64("transaction_id"), userID: row.int("user_id"),
                database: row.string("database_name"), schema: row.string("schema_name"), table: row.string("table_name"), tableID: row.int64("table_id"),
                type: row.string("vacuum_type"), isAutomatic: row.flag("is_automatic") ?? false, status: row.string("status"), start: row.date("start_time"),
                end: row.date("end_time"), duration: row.double("duration").map { $0 / 1_000_000 }, rowsBefore: row.int64("rows_before_vacuum"),
                sizeBeforeMB: row.int64("size_before_vacuum"), reclaimableRows: row.int64("reclaimable_rows"), reclaimedRows: row.int64("reclaimed_rows"),
                reclaimedBlocks: row.int64("reclaimed_blocks"), sortedRowsBefore: row.int64("sortedrows_before_vacuum"),
                sortedRowsAdded: row.int64("sortedrows_after_vacuum"))
        }
    }

    public static func history(tableID: Int64? = nil, limit: Int = 200, in database: String, on session: any RelationalSession) async throws
        -> [RedshiftHealthVacuumRecord] {
        records(from: try await session.query(historySQL(tableID: tableID, limit: limit), in: database))
    }

    /// The latest rows of SVV_VACUUM_SUMMARY (provisioned clusters only), newest first: every table's, or those of tables
    /// with one name (the view names tables without their schema).
    public static func summarySQL(table: String? = nil, limit: Int = 100) -> String {
        "SELECT * FROM svv_vacuum_summary" + (table.map { " WHERE table_name = " + RedshiftLiterals.string($0) } ?? "")
            + " ORDER BY xid DESC LIMIT \(max(limit, 1))"
    }

    public static func summaries(from result: RelationalResult) -> [RedshiftHealthVacuumSummary] {
        RedshiftHealthRows(result).rows.enumerated().map { index, row in
            RedshiftHealthVacuumSummary(id: index, table: row.string("table_name"), transactionID: row.int64("xid"), sortPartitions: row.int64("sort_partitions"),
                                        mergeIncrements: row.int64("merge_increments"), elapsed: row.double("elapsed_time").map { $0 / 1_000_000 },
                                        rowDelta: row.int64("row_delta"), sortedRowDelta: row.int64("sortedrow_delta"), blockDelta: row.int64("block_delta"))
        }
    }

    /// One table's latest rows of STL_VACUUM (provisioned clusters only), newest first: each vacuum's start, finish or
    /// skip, with why it skipped.
    public static func eventsSQL(tableID: Int64, limit: Int = 100) -> String {
        "SELECT xid, table_id, status, rows, sortedrows, blocks, eventtime, reclaimable_rows, reclaimable_space_mb FROM stl_vacuum WHERE table_id = "
            + "\(tableID) ORDER BY eventtime DESC LIMIT \(max(limit, 1))"
    }

    public static func events(from result: RelationalResult) -> [RedshiftHealthVacuumEvent] {
        RedshiftHealthRows(result).rows.enumerated().map { index, row in
            RedshiftHealthVacuumEvent(id: index, transactionID: row.int64("xid"), tableID: row.int64("table_id"), status: row.string("status"),
                                      rows: row.int64("rows"), sortedRows: row.int64("sortedrows"), blocks: row.int64("blocks"), time: row.date("eventtime"),
                                      reclaimableRows: row.int64("reclaimable_rows"), reclaimableMB: row.int64("reclaimable_space_mb"))
        }
    }

    /// The vacuums running now, read the cheapest way that sees them: SVV_VACUUM_PROGRESS for a superuser on a
    /// provisioned cluster, else the history's rows that haven't ended (only the user's own, for a user who isn't a
    /// superuser). Rows that started more than a day before `now` are left out: a vacuum cut off by a restart may never
    /// get its end.
    public static func running(deployment: RedshiftDeployment, isSuperuser: Bool, now: Date = Date(), in database: String,
                               on session: any RelationalSession) async throws -> [RedshiftHealthRunningVacuum] {
        if deployment == .provisioned, isSuperuser {
            return try await progress(in: database, on: session).filter(\.isRunning).map {
                RedshiftHealthRunningVacuum(table: $0.table, status: $0.status, timeRemaining: $0.timeRemaining)
            }
        }
        return running(in: try await history(limit: 50, in: database, on: session), now: now)
    }

    /// The history's rows that haven't ended and started within a day of `now`.
    public static func running(in records: [RedshiftHealthVacuumRecord], now: Date = Date()) -> [RedshiftHealthRunningVacuum] {
        records.filter { record in
            record.isRunning && (record.start.map { now.timeIntervalSince($0) < 86_400 } ?? true)
        }.map { RedshiftHealthRunningVacuum(table: $0.tableTitle, status: $0.status) }
    }

    /// What a VACUUM the person ran did, in a sentence, from its table's history read after it ended: the latest of
    /// their own (not automatic) rows that started at most two minutes before `startedAt`, which allows for the Mac's
    /// clock and the cluster's to differ.
    public static func outcome(of options: RedshiftHealthVacuumOptions, records: [RedshiftHealthVacuumRecord], startedAt: Date) -> String {
        guard options.table != nil else { return "VACUUM finished. The history shows what it did to each table." }
        let mine = records.filter { !$0.isAutomatic && ($0.start.map { $0 >= startedAt.addingTimeInterval(-120) } ?? false) }
        guard let record = mine.max(by: { ($0.start ?? .distantPast) < ($1.start ?? .distantPast) }) else {
            return "VACUUM finished, and Redshift has no record of it yet. It does nothing, without an error, on a table this user may not vacuum."
        }
        return record.sentence
    }

    /// Whether a vacuum's status says it has ended: complete, skipped or failed.
    static func hasEnded(_ status: String) -> Bool {
        let status = status.lowercased()
        return status.contains("complete") || status.hasPrefix("skip") || status.hasPrefix("fail") || status.hasPrefix("finish")
    }
}

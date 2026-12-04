import Foundation

/// A statistic on a table or view: the distribution the optimizer keeps for one column or a list of columns.
public struct SQLServerStatistic: Hashable, Sendable, Codable, Identifiable {
    /// Who made it.
    public enum Origin: String, Hashable, Sendable, Codable, CaseIterable {
        /// An index’s own statistics, made and dropped with it.
        case index
        /// Made by the server when a query needed it (`_WA_Sys_…`).
        case automatic
        /// Made with CREATE STATISTICS.
        case user
    }

    /// The statistic’s name: an index’s, `_WA_Sys_…` for the server’s own, or the user’s.
    public var name: String
    /// `sys.stats.stats_id`.
    public var statsID: Int
    /// Its columns, in order.
    public var columns: [String]
    /// Who made it.
    public var origin: Origin
    /// A filtered statistic’s WHERE, without the word.
    public var filter: String?
    /// Kept as it is: the server doesn’t update it when the data changes (NORECOMPUTE).
    public var noRecompute: Bool
    /// Kept per partition (INCREMENTAL = ON).
    public var isIncremental: Bool
    /// Made on a readable secondary replica, kept in tempdb.
    public var isTemporary: Bool
    /// Dropped by the server when it gets in the way of a schema change (AUTO_DROP = ON, SQL Server 2022).
    public var autoDrop: Bool
    /// When it was last updated, as the server’s text; nil when it never was.
    public var lastUpdated: String?
    /// Rows in the table when it was last updated, and how many of them were read.
    public var rows: Int64?
    public var rowsSampled: Int64?
    /// Steps in its histogram.
    public var steps: Int?
    /// Rows before a filtered statistic’s filter.
    public var unfilteredRows: Int64?
    /// Changes to its leading column since it was last updated.
    public var modifications: Int64?
    /// The sample percentage kept for later updates (PERSIST_SAMPLE_PERCENT); nil when none is kept.
    public var persistedSamplePercent: Double?

    public var id: Int { statsID }

    public init(name: String, statsID: Int, columns: [String], origin: Origin, filter: String? = nil, noRecompute: Bool = false, isIncremental: Bool = false,
                isTemporary: Bool = false, autoDrop: Bool = false, lastUpdated: String? = nil, rows: Int64? = nil, rowsSampled: Int64? = nil,
                steps: Int? = nil, unfilteredRows: Int64? = nil, modifications: Int64? = nil, persistedSamplePercent: Double? = nil) {
        self.name = name
        self.statsID = statsID
        self.columns = columns
        self.origin = origin
        self.filter = filter
        self.noRecompute = noRecompute
        self.isIncremental = isIncremental
        self.isTemporary = isTemporary
        self.autoDrop = autoDrop
        self.lastUpdated = lastUpdated
        self.rows = rows
        self.rowsSampled = rowsSampled
        self.steps = steps
        self.unfilteredRows = unfilteredRows
        self.modifications = modifications
        self.persistedSamplePercent = persistedSamplePercent
    }
}

/// One step of a statistic’s histogram: the rows up to and at its upper bound.
public struct SQLServerHistogramStep: Hashable, Sendable, Codable {
    /// The step’s upper bound, as canonical text of the leading column’s type.
    public var rangeHighKey: String?
    /// Rows estimated strictly between the previous step’s bound and this one’s.
    public var rangeRows: Double
    /// Rows estimated equal to the bound.
    public var equalRows: Double
    /// Distinct values estimated in the range, and rows per distinct value there.
    public var distinctRangeRows: Double
    public var averageRangeRows: Double

    public init(rangeHighKey: String?, rangeRows: Double, equalRows: Double, distinctRangeRows: Double, averageRangeRows: Double) {
        self.rangeHighKey = rangeHighKey
        self.rangeRows = rangeRows
        self.equalRows = equalRows
        self.distinctRangeRows = distinctRangeRows
        self.averageRangeRows = averageRangeRows
    }
}

/// One entry of a statistic’s density vector: how selective a prefix of its columns is.
public struct SQLServerDensity: Hashable, Sendable, Codable {
    /// The prefix of columns, as the server lists it (“CustomerID, OrderDate”).
    public var columns: String
    /// 1 ÷ distinct values of the prefix.
    public var allDensity: Double?
    /// The prefix’s average length in bytes.
    public var averageLength: Double?

    public init(columns: String, allDensity: Double?, averageLength: Double?) {
        self.columns = columns
        self.allDensity = allDensity
        self.averageLength = averageLength
    }
}

/// A statistic with its histogram and density vector, for the inspector.
public struct SQLServerStatisticDetails: Hashable, Sendable {
    /// The statistic, and its histogram’s steps in order (up to 200).
    public var statistic: SQLServerStatistic
    public var histogram: [SQLServerHistogramStep]
    /// Nil when it couldn’t be read (it needs DBCC SHOW_STATISTICS, which a read-only connection doesn’t send); `note`
    /// then says why.
    public var densityVector: [SQLServerDensity]?
    public var note: String?

    public init(statistic: SQLServerStatistic, histogram: [SQLServerHistogramStep] = [], densityVector: [SQLServerDensity]? = nil, note: String? = nil) {
        self.statistic = statistic
        self.histogram = histogram
        self.densityVector = densityVector
        self.note = note
    }
}

/// Reads a table’s or view’s statistics, each one’s histogram and density vector, and writes the statements that
/// make and update them.
public enum SQLServerStatistics {
    // MARK: Queries

    static func listSQL(features: SQLServerCatalogFeatures) -> String {
        """
        SELECT st.stats_id, st.name, st.auto_created, st.user_created, st.no_recompute, st.has_filter, st.filter_definition, st.is_temporary,
               st.is_incremental, \(features.statsAutoDrop ? "st.auto_drop" : "CAST(0 AS bit) AS auto_drop"),
               CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.indexes AS i WHERE i.object_id = st.object_id AND i.index_id = st.stats_id AND i.name = st.name)
                         THEN 1 ELSE 0 END AS bit) AS is_index,
               STATS_DATE(st.object_id, st.stats_id) AS last_updated, sp.rows, sp.rows_sampled, sp.steps, sp.unfiltered_rows, sp.modification_counter,
               sp.persisted_sample_percent
        FROM sys.stats AS st
        OUTER APPLY sys.dm_db_stats_properties(st.object_id, st.stats_id) AS sp
        WHERE st.object_id = OBJECT_ID(@name)
        ORDER BY st.name;
        SELECT sc.stats_id, sc.stats_column_id, c.name AS column_name
        FROM sys.stats_columns AS sc
        JOIN sys.all_columns AS c ON c.object_id = sc.object_id AND c.column_id = sc.column_id
        WHERE sc.object_id = OBJECT_ID(@name)
        ORDER BY sc.stats_id, sc.stats_column_id;
        """
    }

    /// The histogram of the statistic `@stat` on `@name`.
    static let histogramSQL = """
        SELECT h.step_number, h.range_high_key, h.range_rows, h.equal_rows, h.distinct_range_rows, h.average_range_rows
        FROM sys.stats AS st
        CROSS APPLY sys.dm_db_stats_histogram(st.object_id, st.stats_id) AS h
        WHERE st.object_id = OBJECT_ID(@name) AND st.name = @stat
        ORDER BY h.step_number
        """

    /// DBCC SHOW_STATISTICS for one part of a statistic (`DENSITY_VECTOR`, `HISTOGRAM`), naming the table and
    /// statistic in the statement as DBCC needs: DBCC takes only constants and variables, so a table’s name one literal
    /// can’t hold is set in a variable first.
    static func showStatistics(_ part: String, statistic: String, on object: RelationalObjectRef) -> String {
        var variables = TSQLVariables(literal: { SQLServerCatalogText.literal($0) })
        let table = variables.text(SQLServerCatalogText.qualified(object))
        return variables.statement("DBCC SHOW_STATISTICS (\(table), \(SQLServerCatalogText.quote(statistic))) WITH \(part), NO_INFOMSGS")
    }

    // MARK: Reading

    /// The statistics on a table or view, by name, with when each was updated and how many rows it saw.
    public static func list(on object: RelationalObjectRef, session: any RelationalSession) async throws -> [SQLServerStatistic] {
        let features = await SQLServerCatalogFeatures.of(session, in: object.database)
        let results = try await session.execute(listSQL(features: features), parameters: [SQLServerCatalogText.objectName(object)], in: object.database)
            .filter(\.hasResultSet)
        guard results.count >= 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "statistics")) }
        return statistics(results[0].catalogRows, columns: results[1].catalogRows)
    }

    static func statistics(_ rows: [SQLServerCatalogRow], columns: [SQLServerCatalogRow]) -> [SQLServerStatistic] {
        var columnsByStat: [String: [String]] = [:]
        for row in columns {
            if let name = row.optional("column_name") { columnsByStat[row.optional("stats_id") ?? "", default: []].append(name) }
        }
        return rows.compactMap { row in
            guard let name = row.optional("name"), let id = row.int("stats_id") else { return nil }
            let origin: SQLServerStatistic.Origin = row.bool("is_index") ? .index : row.bool("auto_created") ? .automatic : .user
            return SQLServerStatistic(
                name: name, statsID: id, columns: columnsByStat[String(id)] ?? [], origin: origin,
                filter: row.bool("has_filter") ? row.optional("filter_definition") : nil, noRecompute: row.bool("no_recompute"),
                isIncremental: row.bool("is_incremental"), isTemporary: row.bool("is_temporary"), autoDrop: row.bool("auto_drop"),
                lastUpdated: row.optional("last_updated"), rows: row.int64("rows"), rowsSampled: row.int64("rows_sampled"), steps: row.int("steps"),
                unfilteredRows: row.int64("unfiltered_rows"), modifications: row.int64("modification_counter"),
                persistedSamplePercent: row.optional("persisted_sample_percent").flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil })
        }
    }

    /// A statistic with its histogram (from `sys.dm_db_stats_histogram`) and density vector (from DBCC
    /// SHOW_STATISTICS). A density vector that can’t be read leaves `densityVector` nil and says why in `note`.
    public static func details(of name: String, on object: RelationalObjectRef, session: any RelationalSession) async throws -> SQLServerStatisticDetails {
        let features = await SQLServerCatalogFeatures.of(session, in: object.database)
        guard let statistic = try await list(on: object, session: session).first(where: { $0.name == name }) else {
            throw SQLServerCatalogErrors.missing("The statistic “\(name)”")
        }
        let histogram: [SQLServerHistogramStep]
        if features.statsHistogram {
            let parameters = [SQLServerCatalogText.objectName(object), SQLServerCatalogText.name("@stat", name)]
            histogram = try await session.query(histogramSQL, parameters: parameters, in: object.database).catalogRows.map(step)
        } else {
            histogram = try await session.query(showStatistics("HISTOGRAM", statistic: name, on: object), in: object.database).catalogRows.map(step)
        }
        var details = SQLServerStatisticDetails(statistic: statistic, histogram: histogram)
        do {
            let rows = try await session.query(showStatistics("DENSITY_VECTOR", statistic: name, on: object), in: object.database).catalogRows
            details.densityVector = rows.map { row in
                SQLServerDensity(columns: row.optional("Columns") ?? "", allDensity: row.optional("All density").flatMap(Double.init),
                                 averageLength: row.optional("Average Length").flatMap(Double.init))
            }
        } catch {
            let reason = (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
            details.note = "The density vector couldn’t be read: \(reason)"
        }
        return details
    }

    /// A histogram step from a row of `sys.dm_db_stats_histogram`, or of DBCC SHOW_STATISTICS’s histogram (whose
    /// columns are named in capitals).
    static func step(_ row: SQLServerCatalogRow) -> SQLServerHistogramStep {
        func number(_ names: String...) -> Double {
            for name in names { if let value = row.optional(name).flatMap(Double.init) { return value } }
            return 0
        }
        return SQLServerHistogramStep(rangeHighKey: row.optional("range_high_key") ?? row.optional("RANGE_HI_KEY"),
                                      rangeRows: number("range_rows", "RANGE_ROWS"), equalRows: number("equal_rows", "EQ_ROWS"),
                                      distinctRangeRows: number("distinct_range_rows", "DISTINCT_RANGE_ROWS"),
                                      averageRangeRows: number("average_range_rows", "AVG_RANGE_ROWS"))
    }

    // MARK: Statements

    /// CREATE STATISTICS for a statistic as it is: its columns, filter and options. An index’s own statistics are made
    /// with the index, so they throw a sentence.
    public static func createStatement(_ name: String, on object: RelationalObjectRef, session: any RelationalSession) async throws -> String {
        guard let statistic = try await list(on: object, session: session).first(where: { $0.name == name }) else {
            throw SQLServerCatalogErrors.missing("The statistic “\(name)”")
        }
        guard statistic.origin != .index else {
            throw SQLServerCatalogError("“\(name)” is the index “\(name)”’s own statistic; it’s made and dropped with the index.")
        }
        return createStatement(statistic, on: object)
    }

    /// CREATE STATISTICS for a statistic’s description.
    public static func createStatement(_ statistic: SQLServerStatistic, on object: RelationalObjectRef) -> String {
        var sql = "CREATE STATISTICS \(SQLServerCatalogText.quote(statistic.name)) ON \(SQLServerCatalogText.qualified(object)) ("
            + statistic.columns.map(SQLServerCatalogText.quote).joined(separator: ", ") + ")"
        if let filter = statistic.filter { sql += " WHERE " + filter }
        var options: [String] = []
        if statistic.noRecompute { options.append("NORECOMPUTE") }
        if statistic.isIncremental { options.append("INCREMENTAL = ON") }
        if statistic.autoDrop { options.append("AUTO_DROP = ON") }
        if !options.isEmpty { sql += " WITH " + options.joined(separator: ", ") }
        return sql
    }

    /// How UPDATE STATISTICS reads the rows.
    public enum Sampling: Hashable, Sendable {
        /// The server’s choice.
        case automatic
        /// Every row (FULLSCAN).
        case fullScan
        /// A percentage of the rows (SAMPLE n PERCENT).
        case percent(Double)
        /// A number of rows (SAMPLE n ROWS).
        case rows(Int64)
    }

    /// UPDATE STATISTICS for one statistic, or all of an object’s (nil), read as `sampling` says.
    public static func updateStatement(_ name: String?, on object: RelationalObjectRef, sampling: Sampling = .automatic) -> String {
        var sql = "UPDATE STATISTICS \(SQLServerCatalogText.qualified(object))" + (name.map { " " + SQLServerCatalogText.quote($0) } ?? "")
        switch sampling {
        case .automatic: break
        case .fullScan: sql += " WITH FULLSCAN"
        case .percent(let value): sql += " WITH SAMPLE \(value.formatted(.number.grouping(.never).precision(.fractionLength(0...4)).locale(Locale(identifier: "en_US_POSIX")))) PERCENT"
        case .rows(let count): sql += " WITH SAMPLE \(count) ROWS"
        }
        return sql
    }
}

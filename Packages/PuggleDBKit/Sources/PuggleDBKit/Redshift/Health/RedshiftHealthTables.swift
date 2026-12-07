import Foundation

/// A table's distribution as SVV_TABLE_INFO writes it: "EVEN", "KEY(customer_id)", "ALL", or the same inside `AUTO(…)`
/// when Redshift chooses it (automatic table optimization).
public struct RedshiftHealthDistribution: Hashable, Sendable {
    public enum Style: String, Hashable, Sendable {
        case even = "EVEN"
        case key = "KEY"
        case all = "ALL"
    }

    /// The style; nil when the text is something else, or plain `AUTO` before Redshift has chosen one.
    public var style: Style?
    /// The distribution key's column, for KEY distribution.
    public var key: String?
    /// Redshift chooses it, and changes it as the table grows and queries change.
    public var isAutomatic: Bool
    /// As SVV_TABLE_INFO wrote it.
    public var text: String

    public init(_ text: String) {
        self.text = text.trimmingCharacters(in: .whitespaces)
        var inner = self.text
        isAutomatic = false
        if inner.uppercased().hasPrefix("AUTO") {
            isAutomatic = true
            inner = Self.inside(inner, after: 4) ?? ""
        }
        let upper = inner.uppercased()
        if upper == "EVEN" {
            style = .even
        } else if upper == "ALL" {
            style = .all
        } else if upper.hasPrefix("KEY"), let column = Self.inside(inner, after: 3) {
            style = .key
            key = column
        } else {
            style = nil
        }
    }

    /// "Key (customer_id)", "Even", "All", "Auto: Key (customer_id)", "Auto".
    public var title: String {
        let chosen = switch style {
        case .even?: "Even"
        case .all?: "All"
        case .key?: "Key (\(key ?? ""))"
        case nil: isAutomatic ? "" : text
        }
        guard isAutomatic else { return chosen }
        return chosen.isEmpty ? "Auto" : "Auto: " + chosen
    }

    /// What's between the parentheses that follow the first `count` characters: `KEY(a)` after 3 is `a`; nil without
    /// them.
    static func inside(_ text: String, after count: Int) -> String? {
        let rest = text.dropFirst(count).trimmingCharacters(in: .whitespaces)
        guard rest.hasPrefix("("), rest.hasSuffix(")"), rest.count >= 2 else { return nil }
        return String(rest.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
    }
}

/// A table's sort key as SVV_TABLE_INFO tells it: its first column ("dateid"), `AUTO(SORTKEY)` before Redshift has
/// chosen one, `AUTO(SORTKEY(dateid))` once it has, or `INTERLEAVED` for an interleaved key.
public struct RedshiftHealthSortKey: Hashable, Sendable {
    /// The first column of the sort key; nil without one, while Redshift hasn't chosen one, and for an interleaved key.
    public var firstColumn: String?
    /// Redshift chooses the sort key (automatic table optimization).
    public var isAutomatic: Bool
    /// The sort key is interleaved, which RECLUSTER and in-place distribution and encoding changes don't work on.
    public var isInterleaved: Bool
    /// How many columns the sort key has; 0 without one.
    public var columnCount: Int
    /// The first column's encoding ("raw", "az64", "none"); nil without a sort key.
    public var firstColumnEncoding: String?

    public init(_ text: String?, columnCount: Int = 0, firstColumnEncoding: String? = nil) {
        self.columnCount = columnCount
        self.firstColumnEncoding = firstColumnEncoding
        let text = (text ?? "").trimmingCharacters(in: .whitespaces)
        isInterleaved = false
        if text.uppercased().hasPrefix("AUTO(") {
            isAutomatic = true
            let inner = RedshiftHealthDistribution.inside(text, after: 4) ?? ""
            firstColumn = inner.uppercased().hasPrefix("SORTKEY") ? RedshiftHealthDistribution.inside(inner, after: 7).flatMap { $0.isEmpty ? nil : $0 } : nil
        } else if text.uppercased() == "INTERLEAVED" {
            isAutomatic = false
            isInterleaved = true
            firstColumn = nil
        } else {
            isAutomatic = false
            firstColumn = text.isEmpty ? nil : text
        }
    }

    /// Whether the table has a sort key, its own or one Redshift chose.
    public var exists: Bool { firstColumn != nil || isInterleaved || columnCount > 0 }

    /// Whether the first column's values are kept uncompressed: RAW, which SVV_TABLE_INFO may write as "none".
    public var isFirstColumnRaw: Bool {
        guard let encoding = firstColumnEncoding?.lowercased(), !encoding.isEmpty else { return true }
        return encoding == "raw" || encoding == "none"
    }

    /// "dateid", "dateid + 2 more", "Auto: dateid", "Auto", "Interleaved (3)", "None".
    public var title: String {
        if isInterleaved { return columnCount > 0 ? "Interleaved (\(columnCount))" : "Interleaved" }
        guard let column = firstColumn else { return isAutomatic ? "Auto" : "None" }
        let more = columnCount > 1 ? " + \(columnCount - 1) more" : ""
        return (isAutomatic ? "Auto: " : "") + column + more
    }
}

/// What Table Health found wrong with a table, with what to do about it.
public struct RedshiftHealthProblem: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case unsorted
        case staleStatistics
        case deletedRows
        case rowSkew
        case notEncoded
        case sortKeySkew
        case identityRisk
    }

    public enum Severity: Int, Hashable, Sendable, Comparable {
        /// Worth doing when there's time.
        case advice
        /// Slowing its queries or wasting a lot of space now.
        case warning

        public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// What fixes a problem from Table Health.
    public enum Fix: Hashable, Sendable {
        case vacuum(RedshiftHealthVacuumKind)
        case analyze
        case analyzeCompression
    }

    public var kind: Kind
    public var severity: Severity
    /// What's wrong, in a sentence: "38% of its rows are unsorted."
    public var finding: String
    /// What to do about it, in a sentence or two.
    public var advice: String
    /// The maintenance that fixes it, when one does.
    public var fix: Fix?

    public init(kind: Kind, severity: Severity, finding: String, advice: String, fix: Fix? = nil) {
        self.kind = kind
        self.severity = severity
        self.finding = finding
        self.advice = advice
        self.fix = fix
    }

    public var id: Kind { kind }
}

/// A table or materialized view as SVV_TABLE_INFO describes it: its size, rows, distribution, sort key and encoding,
/// how much of it is unsorted, how stale its statistics are and how evenly its rows are spread, with what Table Health
/// finds wrong (`problems`).
///
/// SVV_TABLE_INFO covers the connected database only, leaves out tables without rows, and shows every table only to a
/// superuser (`RedshiftHealthAccess`).
public struct RedshiftHealthTable: Hashable, Sendable, Identifiable {
    public var database: String
    public var schema: String
    public var name: String
    public var tableID: Int64
    public var distribution: RedshiftHealthDistribution
    public var sortKey: RedshiftHealthSortKey
    /// Whether any column has an encoding; nil when SVV_TABLE_INFO didn't say.
    public var isEncoded: Bool?
    /// The table's encodings are ENCODE AUTO: Redshift chooses them.
    public var isAutoEncoded: Bool
    /// Every row, those deleted but not yet vacuumed away included (`tbl_rows`).
    public var rows: Int64?
    /// The rows without those deleted, estimated (`estimated_visible_rows`).
    public var visibleRows: Int64?
    /// Its size in 1 MB blocks, so in MB.
    public var sizeMB: Int64?
    /// The share of the cluster's space it takes, in percent.
    public var percentUsed: Double?
    /// The share of its rows that are unsorted, in percent; nil without a sort key.
    public var unsortedPercent: Double?
    /// How much faster its scans would be, at most, once VACUUM SORT has sorted it, in percent.
    public var vacuumSortBenefit: Double?
    /// How stale its statistics are: 0 is current, 100 out of date.
    public var statsOff: Double?
    /// The rows on the slice with the most over those on the slice with the fewest.
    public var rowSkew: Double?
    /// The size of its largest column that isn't in the sort key over the size of the first sort key column.
    public var sortKeySkew: Double?
    /// The size of its widest VARCHAR column.
    public var maxVarchar: Int?
    public var createTime: Date?
    /// SVV_TABLE_INFO's `risk_event` ("1|1107|2019-06-22 07:16:11.292952": a COPY with EXPLICIT_IDS ran); nil for none.
    public var riskEvent: String?

    public init(database: String, schema: String, name: String, tableID: Int64, distribution: RedshiftHealthDistribution = RedshiftHealthDistribution("EVEN"),
                sortKey: RedshiftHealthSortKey = RedshiftHealthSortKey(nil), isEncoded: Bool? = true, isAutoEncoded: Bool = false, rows: Int64? = nil,
                visibleRows: Int64? = nil, sizeMB: Int64? = nil, percentUsed: Double? = nil, unsortedPercent: Double? = nil,
                vacuumSortBenefit: Double? = nil, statsOff: Double? = nil, rowSkew: Double? = nil, sortKeySkew: Double? = nil, maxVarchar: Int? = nil,
                createTime: Date? = nil, riskEvent: String? = nil) {
        self.database = database
        self.schema = schema
        self.name = name
        self.tableID = tableID
        self.distribution = distribution
        self.sortKey = sortKey
        self.isEncoded = isEncoded
        self.isAutoEncoded = isAutoEncoded
        self.rows = rows
        self.visibleRows = visibleRows
        self.sizeMB = sizeMB
        self.percentUsed = percentUsed
        self.unsortedPercent = unsortedPercent
        self.vacuumSortBenefit = vacuumSortBenefit
        self.statsOff = statsOff
        self.rowSkew = rowSkew
        self.sortKeySkew = sortKeySkew
        self.maxVarchar = maxVarchar
        self.createTime = createTime
        self.riskEvent = riskEvent
    }

    public var id: Int64 { tableID }

    public var object: RelationalObjectRef { RelationalObjectRef(database: database, schema: schema, name: name) }

    /// Rows deleted but still stored, waiting for a vacuum: every row less the visible ones, estimated.
    public var deletedRows: Int64? {
        guard let rows, let visibleRows else { return nil }
        return max(rows - visibleRows, 0)
    }

    /// The share of its rows that are deleted but still stored, in percent.
    public var deletedPercent: Double? {
        guard let deleted = deletedRows, let rows, rows > 0 else { return nil }
        return Double(deleted) * 100 / Double(rows)
    }

    /// "Y", "N" or "Auto", as a list shows whether its columns are encoded.
    public var encodingTitle: String {
        if isAutoEncoded { return "Auto" }
        return switch isEncoded {
        case true?: "Yes"
        case false?: "No"
        case nil: ""
        }
    }

    /// What's wrong with it, worst first.
    public var problems: [RedshiftHealthProblem] {
        RedshiftHealthAdvice.problems(of: self)
    }

    /// Its worst problem's severity; nil when nothing's wrong.
    public var worstSeverity: RedshiftHealthProblem.Severity? {
        problems.map(\.severity).max()
    }
}

/// When Table Health calls something a problem, and what it says about it. The thresholds come from Redshift's own
/// rules where it has them: VACUUM sorts a table less than 95% sorted and reclaims deleted rows past 5%, and Redshift's
/// Advisor flags statistics more than 5 off. The rest are PuggleDB's: skew from 4 times, and only on tables of at least
/// 100,000 rows, where it costs something.
public enum RedshiftHealthAdvice {
    /// VACUUM's default threshold: it sorts a table less than 95% sorted, so more than 5% unsorted.
    public static let unsortedPercent = 5.0
    /// Without a sort benefit to go by, unsorted rows are a problem from this share.
    public static let unsortedWithoutBenefitPercent = 20.0
    /// Sorting is worth it when it would make scans at least this much faster.
    public static let sortBenefitPercent = 10.0
    /// Redshift's Advisor flags statistics more than 5 off.
    public static let statsOff = 5.0
    /// Deleted rows past 5% of a table are more than VACUUM's default threshold leaves.
    public static let deletedPercent = 5.0
    /// The fewest deleted rows worth reclaiming.
    public static let deletedRows: Int64 = 1_000
    /// Skew, of rows or of the sort key, from this ratio.
    public static let skew = 4.0
    /// Skew and encodings matter from this many rows.
    public static let largeTableRows: Int64 = 100_000

    static func problems(of table: RedshiftHealthTable) -> [RedshiftHealthProblem] {
        var problems: [RedshiftHealthProblem] = []
        let isLarge = (table.rows ?? 0) >= largeTableRows

        if let unsorted = table.unsortedPercent, unsorted > unsortedPercent {
            let percent = RedshiftHealthText.percent(unsorted)
            if let benefit = table.vacuumSortBenefit {
                if benefit >= sortBenefitPercent {
                    problems.append(RedshiftHealthProblem(
                        kind: .unsorted, severity: benefit >= 50 || unsorted >= 50 ? .warning : .advice,
                        finding: "\(percent) of its rows are unsorted, and sorting them would make its scans up to \(RedshiftHealthText.percent(benefit)) faster.",
                        advice: sortAdvice, fix: .vacuum(.sortOnly)))
                }
            } else if unsorted >= unsortedWithoutBenefitPercent {
                problems.append(RedshiftHealthProblem(kind: .unsorted, severity: unsorted >= 50 ? .warning : .advice,
                                                      finding: "\(percent) of its rows are unsorted.", advice: sortAdvice, fix: .vacuum(.sortOnly)))
            }
        }

        if let stale = table.statsOff, stale > statsOff {
            let finding = stale >= 100 ? "It has no statistics, or they’re entirely out of date."
                : "Its statistics are \(RedshiftHealthText.percent(stale)) stale."
            problems.append(RedshiftHealthProblem(kind: .staleStatistics, severity: stale >= 50 ? .warning : .advice, finding: finding,
                                                  advice: "ANALYZE reads them again, so the planner’s estimates for it follow its data.", fix: .analyze))
        }

        if let deleted = table.deletedRows, let share = table.deletedPercent, deleted >= deletedRows, share > deletedPercent {
            problems.append(RedshiftHealthProblem(
                kind: .deletedRows, severity: share >= 20 ? .warning : .advice,
                finding: "About \(deleted.formatted()) of its rows (\(RedshiftHealthText.percent(share))) are deleted but still stored.",
                advice: "VACUUM DELETE ONLY reclaims their space now. Redshift also reclaims it in the background when the cluster isn’t busy.",
                fix: .vacuum(.deleteOnly)))
        }

        if let skew = table.rowSkew, skew >= self.skew, isLarge {
            problems.append(RedshiftHealthProblem(
                kind: .rowSkew, severity: .warning,
                finding: "Its rows are spread unevenly: the slice with the most has \(RedshiftHealthText.ratio(skew)) times as many as the one with the fewest.",
                advice: skewAdvice(table.distribution)))
        }

        if table.isEncoded == false, !table.isAutoEncoded, isLarge {
            problems.append(RedshiftHealthProblem(
                kind: .notEncoded, severity: .advice, finding: "None of its columns are compressed.",
                advice: "ANALYZE COMPRESSION suggests an encoding for each column, and they can be changed in place. ENCODE AUTO lets Redshift choose them.",
                fix: .analyzeCompression))
        }

        if let skew = table.sortKeySkew, skew >= self.skew, isLarge, let column = table.sortKey.firstColumn, !table.sortKey.isFirstColumnRaw {
            problems.append(RedshiftHealthProblem(
                kind: .sortKeySkew, severity: .advice,
                finding: "Its other columns take up to \(RedshiftHealthText.ratio(skew)) times the space of its first sort key column, \(column), "
                    + "which is compressed (\(table.sortKey.firstColumnEncoding ?? "")).",
                advice: "Filters on \(column) still read many blocks of the other columns. Redshift advises against compressing sort key columns much more "
                    + "than the rest: ENCODE RAW on \(column) evens this out."))
        }

        if let risk = table.riskEvent, risk.hasPrefix("1|") {
            let parts = risk.split(separator: "|", omittingEmptySubsequences: false)
            let when = parts.count >= 3 ? " (\(parts[2].split(separator: ".").first ?? parts[2]))" : ""
            problems.append(RedshiftHealthProblem(
                kind: .identityRisk, severity: .advice,
                finding: "A COPY with EXPLICIT_IDS loaded it\(when), so Redshift no longer checks that its IDENTITY values are unique.",
                advice: "Check its IDENTITY column for repeated values."))
        }

        // Worst first; problems of one severity keep the order above.
        return problems.enumerated().sorted { $0.element.severity != $1.element.severity ? $0.element.severity > $1.element.severity : $0.offset < $1.offset }
            .map(\.element)
    }

    static let sortAdvice = "VACUUM SORT ONLY sorts them now. Redshift also sorts tables in the background when the cluster isn’t busy."

    static func skewAdvice(_ distribution: RedshiftHealthDistribution) -> String {
        let waits = "Every query on it waits for the slice with the most rows."
        switch distribution.style {
        case .key?:
            let key = distribution.key ?? "its distribution key"
            if distribution.isAutomatic {
                return waits + " Redshift chose \(key) itself (AUTO), and changes the key when it finds a better one."
            }
            return waits + " A distribution key with more distinct, evenly spread values than \(key), or EVEN or AUTO distribution, spreads them out."
        default:
            return waits + " See whether Recommendations has a distribution key for it."
        }
    }
}

/// Reading SVV_TABLE_INFO.
public enum RedshiftHealthTables {
    /// SVV_TABLE_INFO's rows for the connected database, biggest first: every table, a schema's, or one table's.
    public static func listSQL(schema: String? = nil, table: String? = nil) -> String {
        var conditions: [String] = []
        if let schema { conditions.append("\"schema\" = " + RedshiftLiterals.string(schema)) }
        if let table { conditions.append("\"table\" = " + RedshiftLiterals.string(table)) }
        return """
            SELECT "database", "schema", "table", table_id, diststyle, sortkey1, sortkey_num, sortkey1_enc, encoded, tbl_rows, \
            estimated_visible_rows, size, pct_used, unsorted, vacuum_sort_benefit, stats_off, skew_rows, skew_sortkey1, max_varchar, \
            create_time, risk_event
            FROM svv_table_info
            """ + (conditions.isEmpty ? "" : "\nWHERE " + conditions.joined(separator: " AND ")) + "\nORDER BY size DESC, \"schema\", \"table\""
    }

    /// The tables in SVV_TABLE_INFO's rows; rows without a table's name or ID are skipped.
    public static func tables(from result: RelationalResult) -> [RedshiftHealthTable] {
        RedshiftHealthRows(result).rows.compactMap(table(from:))
    }

    static func table(from row: RedshiftHealthRow) -> RedshiftHealthTable? {
        guard let name = row.text("table"), let id = row.int64("table_id") else { return nil }
        let encoded = row.text("encoded")?.uppercased()
        return RedshiftHealthTable(
            database: row.string("database"), schema: row.string("schema"), name: name, tableID: id,
            distribution: RedshiftHealthDistribution(row.string("diststyle")),
            sortKey: RedshiftHealthSortKey(row.text("sortkey1"), columnCount: row.int("sortkey_num") ?? 0, firstColumnEncoding: row.text("sortkey1_enc")),
            isEncoded: encoded.map { $0.hasPrefix("Y") }, isAutoEncoded: encoded?.contains("AUTO") ?? false,
            rows: row.int64("tbl_rows"), visibleRows: row.int64("estimated_visible_rows"), sizeMB: row.int64("size"), percentUsed: row.double("pct_used"),
            unsortedPercent: row.double("unsorted"), vacuumSortBenefit: row.double("vacuum_sort_benefit"), statsOff: row.double("stats_off"),
            rowSkew: row.double("skew_rows"), sortKeySkew: row.double("skew_sortkey1"), maxVarchar: row.int("max_varchar"),
            createTime: row.date("create_time"), riskEvent: row.text("risk_event"))
    }

    /// The tables of the connected database as SVV_TABLE_INFO has them.
    public static func list(schema: String? = nil, table: String? = nil, in database: String, on session: any RelationalSession) async throws
        -> [RedshiftHealthTable] {
        tables(from: try await session.query(listSQL(schema: schema, table: table), in: database))
    }
}

/// Whether the person signed in sees everything Redshift's health views hold. SVV_TABLE_INFO,
/// SVV_ALTER_TABLE_RECOMMENDATIONS, SYS_ANALYZE_HISTORY and the storage views show everything only to a superuser, and
/// SYS_VACUUM_HISTORY shows others only their own vacuums.
public struct RedshiftHealthAccess: Hashable, Sendable {
    public var user: String
    public var isSuperuser: Bool

    public init(user: String, isSuperuser: Bool) {
        self.user = user
        self.isSuperuser = isSuperuser
    }

    /// The signed-in user and whether it's a superuser. It reads only pg_user, on the leader node.
    public static let sql = "SELECT usename, usesuper FROM pg_user WHERE usename = CURRENT_USER"

    /// The user in the query's answer; nil when it has none.
    public static func access(from result: RelationalResult) -> RedshiftHealthAccess? {
        guard let row = RedshiftHealthRows(result).rows.first, let user = row.text("usename") else { return nil }
        return RedshiftHealthAccess(user: user, isSuperuser: row.flag("usesuper") ?? false)
    }

    public static func read(in database: String, on session: any RelationalSession) async throws -> RedshiftHealthAccess? {
        access(from: try await session.query(sql, in: database))
    }

    /// What Table Health's list may leave out for this user; nil for a superuser, who sees every table.
    public var tablesNote: String? {
        isSuperuser ? nil : "\(user) isn’t a superuser, so this list may leave tables out, or show none: SVV_TABLE_INFO shows every table only to "
            + "superusers, and to users granted SELECT on it."
    }

    /// What the other superuser-only views may leave out: recommendations, ANALYZE's history and storage.
    public var superuserViewsNote: String? {
        isSuperuser ? nil : "\(user) isn’t a superuser, so Redshift may show only part of this, or nothing."
    }

    /// What vacuum history leaves out for this user.
    public var vacuumHistoryNote: String? {
        isSuperuser ? nil : "Redshift shows \(user) only its own vacuums here: a superuser sees everyone’s."
    }
}

/// How Table Health writes numbers.
public enum RedshiftHealthText {
    /// "38%", "4.5%", "0.25%".
    public static func percent(_ value: Double) -> String {
        let rounded = value >= 10 ? value.rounded() : (value * 100).rounded() / 100
        return rounded.formatted(.number.precision(.fractionLength(0...2))) + "%"
    }

    /// "6.2", "12".
    public static func ratio(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }

    /// "512 MB", "1.2 GB", "3.4 TB", from 1 MB blocks.
    public static func megabytes(_ value: Int64) -> String {
        if value < 1_024 { return "\(value.formatted()) MB" }
        let gigabytes = Double(value) / 1_024
        if gigabytes < 1_024 { return gigabytes.formatted(.number.precision(.fractionLength(0...1))) + " GB" }
        return (gigabytes / 1_024).formatted(.number.precision(.fractionLength(0...1))) + " TB"
    }

    /// "1 table", "3 tables".
    static func count(_ number: Int, _ noun: String, _ plural: String? = nil) -> String {
        number == 1 ? "1 \(noun)" : "\(number.formatted()) \(plural ?? noun + "s")"
    }

    /// "45 s", "3 min 20 s", "2 h 5 min", from seconds.
    public static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(max(total, 0)) s" }
        let minutes = total / 60
        if minutes < 60 { return total % 60 == 0 ? "\(minutes) min" : "\(minutes) min \(total % 60) s" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

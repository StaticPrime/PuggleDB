import Foundation

/// What an ANALYZE COMPRESSION is to do: its table (or every table in the database), its columns and its sample.
public struct RedshiftHealthCompressionOptions: Hashable, Sendable {
    /// The table; nil analyzes every table in the connected database, one after another.
    public var table: RelationalObjectRef?
    /// The columns to analyze; empty for all of them.
    public var columns: [String]
    /// `COMPROWS`: how many rows to sample, from 1,000 to 1,000,000,000. Redshift raises fewer than 100,000 rows per
    /// slice to that, its default; nil keeps the default.
    public var sampleRows: Int?
    /// The table is a materialized view, which ANALYZE COMPRESSION doesn't take.
    public var isMaterializedView: Bool

    public init(table: RelationalObjectRef? = nil, columns: [String] = [], sampleRows: Int? = nil, isMaterializedView: Bool = false) {
        self.table = table
        self.columns = columns
        self.sampleRows = sampleRows
        self.isMaterializedView = isMaterializedView
    }
}

/// An encoding ANALYZE COMPRESSION suggests for a column, with the space Redshift estimates it saves compared with RAW.
public struct RedshiftHealthEncodingSuggestion: Hashable, Sendable, Identifiable {
    public var table: String
    public var column: String
    /// As Redshift writes it: "az64", "zstd", "raw".
    public var encoding: String
    /// The share of the column's space it saves compared with RAW, in percent.
    public var reductionPercent: Double?

    public init(table: String, column: String, encoding: String, reductionPercent: Double? = nil) {
        self.table = table
        self.column = column
        self.encoding = encoding
        self.reductionPercent = reductionPercent
    }

    public var id: String { table + "\u{1F}" + column }

    /// It names one of Redshift's encodings (rather than "N/A" or nothing).
    public var isEncoding: Bool { RedshiftHealthCompression.encodings.contains(encoding.uppercased()) }
}

/// A column as SVV_REDSHIFT_COLUMNS describes it: its encoding now, and whether it's in the sort or distribution key.
public struct RedshiftHealthColumn: Hashable, Sendable, Identifiable {
    public var name: String
    public var position: Int
    public var dataType: String
    /// "az64", "lzo", "none" (RAW); nil when the view didn't say.
    public var encoding: String?
    /// Its place in the sort key: 0 when it isn't in it; for an interleaved key, the places alternate in sign.
    public var sortKeyPosition: Int
    public var isDistributionKey: Bool

    public init(name: String, position: Int = 0, dataType: String = "", encoding: String? = nil, sortKeyPosition: Int = 0, isDistributionKey: Bool = false) {
        self.name = name
        self.position = position
        self.dataType = dataType
        self.encoding = encoding
        self.sortKeyPosition = sortKeyPosition
        self.isDistributionKey = isDistributionKey
    }

    public var id: String { name }

    public var isInSortKey: Bool { sortKeyPosition != 0 }

    /// Its encoding as ALTER COLUMN … ENCODE writes it ("AZ64", "RAW" for "none"); nil when unknown.
    public var encodingName: String? {
        encoding.map(RedshiftHealthCompression.normalized)
    }
}

/// The encoding changes that apply a set of suggestions, and the suggestions left out, each with why.
public struct RedshiftHealthEncodingPlan: Hashable, Sendable {
    public struct Skipped: Hashable, Sendable {
        public var column: String
        public var reason: String

        public init(column: String, reason: String) {
            self.column = column
            self.reason = reason
        }
    }

    public var changes: [RedshiftHealthAlteration]
    public var skipped: [Skipped]

    public init(changes: [RedshiftHealthAlteration], skipped: [Skipped]) {
        self.changes = changes
        self.skipped = skipped
    }
}

/// ANALYZE COMPRESSION: its statement, what's wrong with one before it runs, its review and its suggestions, and
/// applying them in place with ALTER COLUMN … ENCODE.
///
/// It takes an exclusive lock on each table while it samples it, and changes nothing itself.
public enum RedshiftHealthCompression {
    /// Redshift's encodings, as ALTER COLUMN … ENCODE takes them.
    public static let encodings = ["AZ64", "BYTEDICT", "DELTA", "DELTA32K", "LZO", "MOSTLY8", "MOSTLY16", "MOSTLY32", "RAW", "RUNLENGTH", "TEXT255",
                                   "TEXT32K", "ZSTD"]
    /// COMPROWS' range.
    public static let sampleRowsRange = 1_000...1_000_000_000

    /// `ANALYZE COMPRESSION public.sales (qtysold, commission) COMPROWS 1000000`, or `ANALYZE COMPRESSION` for the whole
    /// database.
    public static func statement(_ options: RedshiftHealthCompressionOptions, dialect: RedshiftDialect = RedshiftDialect()) -> String {
        var text = "ANALYZE COMPRESSION"
        if let table = options.table {
            text += " " + dialect.qualifiedName(RelationalObjectRef(database: "", schema: table.schema, name: table.name))
            if !options.columns.isEmpty { text += " (" + options.columns.map(dialect.quoteIdentifier).joined(separator: ", ") + ")" }
        }
        if let rows = options.sampleRows { text += " COMPROWS \(rows)" }
        return text
    }

    /// What keeps an ANALYZE COMPRESSION from running as it's set, a sentence each. On a read-only connection it doesn't
    /// run: it changes nothing, but its lock stops every other session's reads and writes.
    public static func problems(_ options: RedshiftHealthCompressionOptions, isReadOnly: Bool = false) -> [String] {
        var problems: [String] = []
        if isReadOnly {
            problems.append("This connection is read-only, and ANALYZE COMPRESSION locks the table against every other read and write while it "
                + "samples it, so PuggleDB doesn’t run it here.")
        }
        if options.isMaterializedView { problems.append("Redshift doesn’t run ANALYZE COMPRESSION on materialized views.") }
        if options.table == nil {
            if !options.columns.isEmpty { problems.append("Choose the table whose columns to analyze.") }
            if options.sampleRows != nil { problems.append("COMPROWS needs a table.") }
        }
        if let rows = options.sampleRows, !sampleRowsRange.contains(rows) {
            problems.append("COMPROWS is from 1,000 to 1,000,000,000 rows.")
        }
        return problems
    }

    /// The review of an ANALYZE COMPRESSION: its statement, the exclusive lock it takes, how long it may take, and what
    /// else to know first.
    public static func change(_ options: RedshiftHealthCompressionOptions, table: RedshiftHealthTable? = nil, deployment: RedshiftDeployment = .provisioned,
                              dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftHealthChange {
        let what = options.table == nil ? "each table in turn" : "the table"
        let locks = "ANALYZE COMPRESSION locks \(what) exclusively while it samples it: no other session can read or write it until it’s done. Run "
            + "it when the table is idle."
        var duration = "It samples 100,000 rows on each slice unless COMPROWS asks for more, so it takes longer on a big cluster and a wide table."
        if let table, let size = table.sizeMB { duration += " \(table.name) takes \(RedshiftHealthText.megabytes(size))." }
        if options.table == nil { duration += " With no table named, it analyzes every table in the database, one after another." }
        if deployment == .serverless { duration += " Serverless bills the compute it uses while it runs." }
        var notes = [
            "It only suggests encodings, with the space each would save compared with RAW; it changes nothing. Apply them afterwards, in place.",
            "It doesn’t analyze sort key columns: it gives their encodings as they are."
        ]
        if table?.isAutoEncoded == true {
            notes.append("Redshift chooses this table’s encodings itself (ENCODE AUTO). Applying a suggestion turns that off.")
        }
        notes.append("It runs on a connection of its own, outside any transaction.")
        return RedshiftHealthChange(statements: [statement(options, dialect: dialect)], locks: locks, duration: duration, notes: notes)
    }

    /// The suggestions in ANALYZE COMPRESSION's result sets (`Table`, `Column`, `Encoding`, `Est_reduction_pct`).
    public static func suggestions(from results: [RelationalResult]) -> [RedshiftHealthEncodingSuggestion] {
        results.flatMap { result in
            RedshiftHealthRows(result).rows.compactMap { row -> RedshiftHealthEncodingSuggestion? in
                guard let column = row.text("column") else { return nil }
                return RedshiftHealthEncodingSuggestion(table: row.string("table"), column: column, encoding: row.string("encoding"),
                                                        reductionPercent: row.double("est_reduction_pct"))
            }
        }
    }

    /// A table's columns from SVV_REDSHIFT_COLUMNS, in order, with their encodings and sort and distribution keys.
    public static func columnsSQL(of table: RelationalObjectRef) -> String {
        """
        SELECT column_name, ordinal_position, data_type, encoding, distkey, sortkey
        FROM svv_redshift_columns
        WHERE database_name = \(RedshiftLiterals.string(table.database)) AND schema_name = \(RedshiftLiterals.string(table.schema)) \
        AND table_name = \(RedshiftLiterals.string(table.name))
        ORDER BY ordinal_position
        """
    }

    public static func columns(from result: RelationalResult) -> [RedshiftHealthColumn] {
        RedshiftHealthRows(result).rows.compactMap { row in
            guard let name = row.text("column_name") else { return nil }
            return RedshiftHealthColumn(name: name, position: row.int("ordinal_position") ?? 0, dataType: row.string("data_type"),
                                        encoding: row.text("encoding"), sortKeyPosition: row.int("sortkey") ?? 0,
                                        isDistributionKey: row.flag("distkey") ?? false)
        }
    }

    public static func columns(of table: RelationalObjectRef, on session: any RelationalSession) async throws -> [RedshiftHealthColumn] {
        columns(from: try await session.query(columnsSQL(of: table), in: table.database))
    }

    /// Whether the columns make an interleaved sort key: some place in it is negative.
    public static func hasInterleavedSortKey(_ columns: [RedshiftHealthColumn]) -> Bool {
        columns.contains { $0.sortKeyPosition < 0 }
    }

    /// The changes that apply the suggestions to a table whose columns are `columns`, leaving out each suggestion that
    /// names no encoding, a column the table doesn't have, or the encoding the column has already (which Redshift
    /// refuses to set again). With no columns to go by, every suggestion with an encoding is kept.
    public static func plan(_ suggestions: [RedshiftHealthEncodingSuggestion], columns: [RedshiftHealthColumn]) -> RedshiftHealthEncodingPlan {
        var changes: [RedshiftHealthAlteration] = []
        var skipped: [RedshiftHealthEncodingPlan.Skipped] = []
        var seen: Set<String> = []
        for suggestion in suggestions {
            let encoding = normalized(suggestion.encoding)
            guard suggestion.isEncoding else {
                skipped.append(.init(column: suggestion.column, reason: "Redshift suggested no encoding for it."))
                continue
            }
            guard seen.insert(suggestion.column).inserted else { continue }
            if !columns.isEmpty {
                guard let column = columns.first(where: { $0.name == suggestion.column }) else {
                    skipped.append(.init(column: suggestion.column, reason: "The table has no such column now."))
                    continue
                }
                if column.encodingName == encoding {
                    skipped.append(.init(column: suggestion.column, reason: "It’s \(encoding) already."))
                    continue
                }
            }
            changes.append(.encoding(column: suggestion.column, encoding: encoding))
        }
        return RedshiftHealthEncodingPlan(changes: changes, skipped: skipped)
    }

    /// The review that applies suggested encodings to `table` in place, written by `writer`. Throws a sentence when
    /// Redshift can't do it in place (an interleaved sort key), when no suggestion changes anything, or when the writer
    /// can't write it.
    public static func change(applying suggestions: [RedshiftHealthEncodingSuggestion], to table: RelationalObjectRef, columns: [RedshiftHealthColumn],
                              tableInfo: RedshiftHealthTable? = nil, writer: any RedshiftHealthAlterWriting) throws -> RedshiftHealthChange {
        if hasInterleavedSortKey(columns) || tableInfo?.sortKey.isInterleaved == true {
            throw DatabaseError.invalidWrite(message: "Redshift can’t change the encodings of a table with an interleaved sort key in place. Rebuild "
                + "the table with the new encodings instead.")
        }
        let plan = plan(suggestions, columns: columns)
        guard !plan.changes.isEmpty else {
            throw DatabaseError.invalidWrite(message: "None of these suggestions changes an encoding: each column has its suggested encoding already, "
                + "or Redshift suggested none.")
        }
        let statements = writer.statements(altering: table, with: plan.changes)
        guard !statements.isEmpty else {
            throw DatabaseError.invalidWrite(message: "PuggleDB can’t change these encodings in place.")
        }
        let locks = "Redshift changes the encodings in place: the table stays available to queries while it does, though it locks the table at times."
        var duration = "It rewrites each column it changes, which takes a while on a big table and uses the cluster’s resources."
        if let size = tableInfo?.sizeMB { duration += " \(table.name) takes \(RedshiftHealthText.megabytes(size))." }
        var notes: [String] = []
        switch tableInfo?.isAutoEncoded {
        case true?: notes.append("Setting a column’s encoding turns the table’s ENCODE AUTO off: Redshift stops choosing its encodings.")
        case nil: notes.append("If Redshift chooses the table’s encodings (ENCODE AUTO), setting one turns that off.")
        case false?: break
        }
        notes += plan.skipped.map { "Left out: \($0.column). \($0.reason)" }
        return RedshiftHealthChange(statements: statements, locks: locks, duration: duration, notes: notes)
    }

    /// An encoding as ALTER COLUMN … ENCODE writes it: upper case, with SVV_REDSHIFT_COLUMNS' "none" as RAW.
    static func normalized(_ encoding: String) -> String {
        let upper = encoding.trimmingCharacters(in: .whitespaces).uppercased()
        return upper == "NONE" ? "RAW" : upper
    }
}

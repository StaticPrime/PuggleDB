import Foundation

/// One of Redshift's Advisor recommendations for a table, from SVV_ALTER_TABLE_RECOMMENDATIONS: a distribution, sort key
/// or encoding change, the ALTER TABLE statement Redshift wrote for it, its group, and whether automatic table
/// optimization will apply it on its own.
///
/// Redshift adds recommendations twice a day and drops one from the view once it's applied, by Redshift or by anyone.
public struct RedshiftHealthRecommendation: Hashable, Sendable, Identifiable {
    /// What it changes.
    public enum Kind: Hashable, Sendable {
        case distribution
        case sortKey
        case encoding
        /// A type Redshift names otherwise.
        case other(String)

        /// The view's `type` ("distkey", "diststyle", "sortkey", "encode"); AWS's page lists one set of words and its
        /// example shows another, so any word naming the change will do.
        public init(type: String) {
            let type = type.lowercased()
            if type.contains("dist") {
                self = .distribution
            } else if type.contains("sort") {
                self = .sortKey
            } else if type.contains("enc") {
                self = .encoding
            } else {
                self = .other(type)
            }
        }

        /// "Distribution", "Sort Key", "Encoding".
        public var title: String {
            switch self {
            case .distribution: "Distribution"
            case .sortKey: "Sort Key"
            case .encoding: "Encoding"
            case .other(let type): type.isEmpty ? "Other" : type.prefix(1).uppercased() + type.dropFirst()
            }
        }
    }

    /// The view's `type`, as it gave it.
    public var type: String
    public var database: String
    public var tableID: Int64
    /// The group of recommendations it belongs to, all of which should be applied together: -1 for a sort key's, more
    /// than 0 for a distribution's.
    public var groupID: Int
    /// The ALTER TABLE statement that applies it, as Redshift wrote it; empty when it gave none.
    public var ddl: String
    /// Automatic table optimization may apply it on its own.
    public var isAutoEligible: Bool

    public init(type: String, database: String, tableID: Int64, groupID: Int, ddl: String, isAutoEligible: Bool) {
        self.type = type
        self.database = database
        self.tableID = tableID
        self.groupID = groupID
        self.ddl = ddl
        self.isAutoEligible = isAutoEligible
    }

    public var id: String { "\(tableID)/\(type)/\(groupID)/\(ddl)" }

    public var kind: Kind { Kind(type: type) }

    /// The statement as PuggleDB reads it; nil when it isn't an ALTER TABLE statement PuggleDB can read.
    public var statement: RedshiftHealthAlterStatement? {
        RedshiftHealthDDLReader.read(ddl, database: database)
    }

    /// The table it's for, read from its statement; nil when that can't be read (`tableID` still names it).
    public var table: RelationalObjectRef? { statement?.table }

    /// What it changes, in words: "Distribute the rows by customer_id (KEY); sort by dateid"; empty when PuggleDB can't
    /// read its statement.
    public var changeSentence: String {
        let sentences = statement?.changes.map(\.sentence) ?? []
        guard let first = sentences.first else { return "" }
        return ([first] + sentences.dropFirst().map { $0.prefix(1).lowercased() + $0.dropFirst() }).joined(separator: "; ")
    }

    /// Why Redshift recommends it, in its Advisor's terms.
    public var reason: String {
        switch kind {
        case .distribution:
            "Redshift’s Advisor studied the queries run here and found a distribution key that’s often joined on and spreads rows evenly: tables "
                + "joined on their distribution keys join without moving rows between nodes."
        case .sortKey:
            "Redshift’s Advisor studied the queries run here over several days and found a sort key that lets them read fewer blocks, above all "
                + "those that filter on ranges of its values."
        case .encoding:
            "Redshift’s Advisor found encodings that store these columns in less space, so queries read less from disk."
        case .other:
            "Redshift’s Advisor recommends this change."
        }
    }

    /// Whether automatic table optimization will apply it anyway, in a sentence.
    public var automaticSentence: String {
        isAutoEligible
            ? "Redshift will apply it on its own: automatic table optimization starts an eligible recommendation within an hour, when the cluster "
                + "isn’t busy."
            : "Redshift won’t apply it on its own: automatic table optimization applies recommendations only to tables it manages."
    }
}

/// Reading Redshift's Advisor recommendations, and applying one.
public enum RedshiftHealthRecommendations {
    /// Every recommendation for the connected database's tables. SVV_ALTER_TABLE_RECOMMENDATIONS shows them only to
    /// superusers.
    public static let listSQL = """
        SELECT type, database, table_id, group_id, ddl, auto_eligible
        FROM svv_alter_table_recommendations
        ORDER BY table_id, group_id, type
        """

    public static func recommendations(from result: RelationalResult) -> [RedshiftHealthRecommendation] {
        RedshiftHealthRows(result).rows.compactMap { row in
            guard let tableID = row.int64("table_id") else { return nil }
            return RedshiftHealthRecommendation(type: row.string("type"), database: row.string("database"), tableID: tableID,
                                                groupID: row.int("group_id") ?? 0, ddl: row.string("ddl"), isAutoEligible: row.flag("auto_eligible") ?? false)
        }
    }

    public static func list(in database: String, on session: any RelationalSession) async throws -> [RedshiftHealthRecommendation] {
        recommendations(from: try await session.query(listSQL, in: database))
    }

    /// The others in a recommendation's group, which Redshift's Advisor says to apply with it; none for a sort key's
    /// (group -1), which stands alone.
    public static func groupMates(of recommendation: RedshiftHealthRecommendation, in all: [RedshiftHealthRecommendation]) -> [RedshiftHealthRecommendation] {
        guard recommendation.groupID > 0 else { return [] }
        return all.filter { $0.groupID == recommendation.groupID && $0.database == recommendation.database && $0.id != recommendation.id }
    }

    /// The change that applies a recommendation: Redshift's own statement, run as it's written, when it's one ALTER
    /// TABLE statement and nothing else. When that statement names the table without its schema, and `table` is the
    /// recommendation's table (by its ID), `writer` writes the same changes with the schema, so the search path can't
    /// send them to another table. Throws a sentence when the statement is missing, or isn't one ALTER TABLE statement.
    public static func change(applying recommendation: RedshiftHealthRecommendation, groupSize: Int = 1, table: RedshiftHealthTable? = nil,
                              writer: (any RedshiftHealthAlterWriting)? = nil) throws -> RedshiftHealthChange {
        guard let statement = recommendation.statement, statement.isSingleStatement else {
            throw DatabaseError.invalidWrite(message: recommendation.ddl.isEmpty
                ? "Redshift gave no statement for this recommendation, so there’s nothing to apply."
                : "PuggleDB can’t read Redshift’s statement for this recommendation as one ALTER TABLE statement, so it won’t run it. Copy it into a "
                    + "console to look at it first.")
        }
        let changes = statement.changes
        var statements = [cleaned(recommendation.ddl)]
        var notes = [recommendation.reason]
        if statement.table.schema.isEmpty {
            let known = table.flatMap { $0.tableID == recommendation.tableID && !$0.schema.isEmpty ? $0 : nil }
            let written = known.flatMap { changes.isEmpty ? nil : writer?.statements(altering: $0.object, with: changes) } ?? []
            if let known, !written.isEmpty {
                statements = written
                notes.append("Redshift’s statement names the table without its schema, so PuggleDB writes it with its schema, \(known.schema), to be "
                    + "sure it changes this table.")
            } else {
                notes.append("Redshift’s statement names the table without its schema, so Redshift finds it on the search path.")
            }
        }
        if changes.isEmpty { notes.append("PuggleDB runs this statement as Redshift wrote it.") }
        if groupSize > 1 {
            notes.append("It’s one of \(groupSize) recommendations in group \(recommendation.groupID): Redshift’s Advisor says to apply a group’s "
                + "recommendations together for the full benefit.")
        }
        notes.append(recommendation.automaticSentence)
        let leavesAuto = changes.contains { change in
            switch change {
            case .distributionKey, .distributionStyle(.even?), .distributionStyle(.all?): table?.distribution.isAutomatic ?? recommendation.isAutoEligible
            case .sortKey, .sortKeyNone: table?.sortKey.isAutomatic ?? recommendation.isAutoEligible
            default: false
            }
        }
        if leavesAuto {
            notes.append("Applied here, the key is set explicitly, so Redshift stops managing it: the table leaves automatic table optimization.")
        }
        if changes.contains(where: { if case .sortKey = $0 { true } else { false } }) {
            notes.append("Redshift stores a new sort key’s columns uncompressed (RAW), which can make the table bigger, and re-sorts its rows.")
        }
        if changes.contains(where: { if case .encoding = $0 { true } else { false } }), table?.isAutoEncoded == true {
            notes.append("Setting a column’s encoding turns the table’s ENCODE AUTO off: Redshift stops choosing its encodings.")
        }
        return RedshiftHealthChange(statements: statements, locks: locks(for: recommendation.kind, changes: changes),
                                    duration: duration(for: recommendation.kind, table: table), notes: notes)
    }

    /// A statement without the white space around it and its closing semicolons, as a review shows it.
    static func cleaned(_ ddl: String) -> String {
        var text = ddl.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return text
    }

    static func locks(for kind: RedshiftHealthRecommendation.Kind, changes: [RedshiftHealthAlteration]) -> String {
        let moves = changes.contains(where: \.movesRows) || kind == .distribution || kind == .sortKey
        if moves {
            return "Redshift locks the table at times while it redistributes or re-sorts it, and a VACUUM can’t run on it meanwhile: if one is "
                + "running on the table now, the change fails."
        }
        return "Redshift locks the table at times while it changes the encodings, but it stays available to query."
    }

    static func duration(for kind: RedshiftHealthRecommendation.Kind, table: RedshiftHealthTable?) -> String {
        let size = table?.sizeMB.map { " \(table?.name ?? "The table") takes \(RedshiftHealthText.megabytes($0))." } ?? ""
        switch kind {
        case .distribution:
            return "Redistributing a big table uses the cluster’s resources for a while: apply it when the workload is light." + size
        case .sortKey:
            return "Re-sorting a big table uses the cluster’s resources for a while: apply it when the workload is moderate." + size
        default:
            return "Rewriting the columns uses the cluster’s resources for a while: apply it when the workload is light." + size
        }
    }
}

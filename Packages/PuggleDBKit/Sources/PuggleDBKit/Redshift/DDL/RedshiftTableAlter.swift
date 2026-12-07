import Foundation

/// Amazon Redshift's ALTER TABLE statements for one table, each making one change, as Redshift takes them
/// (dg/r_ALTER_TABLE.html): the table's distribution, sort key and encodings, changed in place while the table stays
/// readable (what table recommendations apply); its columns, keys, name and owner. A materialized view's distribution
/// and sort key change the same way with ALTER MATERIALIZED VIEW, which also turns its automatic refresh on and off
/// (dg/r_ALTER_MATERIALIZED_VIEW.html).
///
/// Every statement here can run in a transaction block except `widen(_:to:)`, which Redshift runs only on its own
/// (`RedshiftDDLTransactions`). Columns and constraints are named as Redshift keeps them; a new column's or name's typed
/// name is folded as Redshift folds it (`RedshiftDDLNames.newName`).
public struct RedshiftTableAlter: Hashable, Sendable {
    public let table: RelationalObjectRef
    /// `.table`, or `.materializedView` for a materialized view.
    public let kind: RelationalObjectKind
    public let names: RedshiftDDLNames

    public init(_ table: RelationalObjectRef, kind: RelationalObjectKind = .table, names: RedshiftDDLNames = RedshiftDDLNames()) {
        self.table = table
        self.kind = kind
        self.names = names
    }

    /// The statements a dialect's session writes for the table.
    public init(_ table: RelationalObjectRef, kind: RelationalObjectKind = .table, dialect: RedshiftDialect) {
        self.init(table, kind: kind, names: RedshiftDDLNames(dialect))
    }

    /// `ALTER TABLE schema.name` (or `ALTER MATERIALIZED VIEW schema.name`).
    public var prefix: String {
        "ALTER " + (kind == .materializedView ? "MATERIALIZED VIEW " : "TABLE ") + names.qualified(table)
    }

    // MARK: Layout

    /// `ALTER DISTSTYLE ALL|EVEN|AUTO`, or `ALTER DISTSTYLE KEY DISTKEY column`. Redshift redistributes the rows while
    /// the table stays readable; it refuses this for a table with an interleaved sort key, and ALL or EVEN for a
    /// temporary table (`RedshiftTableLayout.problem(distributingBy:columns:isTemporary:)`). Leaving AUTO takes the
    /// table out of Redshift's automatic optimization.
    public func distribution(_ distribution: RedshiftDistribution) -> String {
        switch distribution {
        case .key(let column): prefix + " ALTER DISTSTYLE KEY DISTKEY " + names.quoted(column)
        default: prefix + " ALTER DISTSTYLE " + distribution.style
        }
    }

    /// `ALTER DISTKEY column`: the rows go by another column.
    public func distributionKey(_ column: String) -> String {
        prefix + " ALTER DISTKEY " + names.quoted(column)
    }

    /// `ALTER [COMPOUND] SORTKEY (…)`, `ALTER SORTKEY AUTO` or `ALTER SORTKEY NONE`; nil for an interleaved key, which
    /// only a new table can have. Redshift sorts the rows again, and makes the new key's columns RAW.
    public func sortKey(_ key: RedshiftSortKey) -> String? {
        switch key {
        case .auto: prefix + " ALTER SORTKEY AUTO"
        case .none: prefix + " ALTER SORTKEY NONE"
        case .compound(let columns): columns.isEmpty ? nil : prefix + " ALTER COMPOUND SORTKEY (" + columns.map(names.quoted).joined(separator: ", ") + ")"
        case .interleaved: nil
        }
    }

    /// The sort key and the distribution in one statement, where a table takes them together: a compound key with a
    /// distribution key (`ALTER COMPOUND SORTKEY (…), ALTER DISTKEY c`) or with ALL (`…, ALTER DISTSTYLE ALL`). Nil for
    /// any other pair, and for a materialized view: run `sortKey(_:)` and `distribution(_:)` one after the other.
    public func sortKeyAndDistribution(_ key: RedshiftSortKey, _ distribution: RedshiftDistribution) -> String? {
        guard kind != .materializedView, case .compound(let columns) = key, !columns.isEmpty else { return nil }
        let sort = "ALTER COMPOUND SORTKEY (" + columns.map(names.quoted).joined(separator: ", ") + ")"
        switch distribution {
        case .key(let column): return prefix + " " + sort + ", ALTER DISTKEY " + names.quoted(column)
        case .all: return prefix + " " + sort + ", ALTER DISTSTYLE ALL"
        case .auto, .even: return nil
        }
    }

    /// `ALTER COLUMN a ENCODE AZ64, ALTER COLUMN b ENCODE ZSTD`: columns' encodings in one statement, each column once
    /// (the last one given wins); nil for none, and for a materialized view, which takes none. The table stays readable
    /// while it changes, and stops being ENCODE AUTO (`encodeAutomatically()` turns it back on).
    public func encodings(_ changes: [(column: String, encoding: RedshiftEncoding)]) -> String? {
        guard kind != .materializedView else { return nil }
        var order: [String] = []
        var chosen: [ScalarName: (column: String, encoding: RedshiftEncoding)] = [:]
        for change in changes {
            let key = ScalarName(change.column)
            if chosen[key] == nil { order.append(change.column) }
            chosen[key] = change
        }
        guard !order.isEmpty else { return nil }
        return prefix + " " + order.compactMap { chosen[ScalarName($0)] }
            .map { "ALTER COLUMN " + names.quoted($0.column) + " ENCODE " + $0.encoding.keyword }.joined(separator: ", ")
    }

    /// One column's encoding: `ALTER COLUMN c ENCODE e`.
    public func encoding(_ column: String, _ encoding: RedshiftEncoding) -> String? {
        encodings([(column, encoding)])
    }

    /// `ALTER ENCODE AUTO`: Redshift manages every column's encoding again.
    public func encodeAutomatically() -> String {
        prefix + " ALTER ENCODE AUTO"
    }

    /// The statements that take a table from one layout to another in place, in an order Redshift takes them: the sort
    /// key and the distribution (in one statement where it can, and the sort key first when it was interleaved, since
    /// an interleaved key keeps the distribution and encodings from changing), then encodings, then ENCODE AUTO. Nil when
    /// a change can't be made in place: a new interleaved key, or a distribution or encodings changed under one.
    /// Redshift has no way to turn ENCODE AUTO off but to set a column's encoding.
    public func layoutChanges(from old: RedshiftTableLayout, to new: RedshiftTableLayout) -> [String]? {
        var statements: [String] = []
        let sortChanges = old.sortKey != new.sortKey
        let distributionChanges = old.distribution != new.distribution
        let wasInterleaved = if case .interleaved = old.sortKey { true } else { false }
        let isInterleaved = if case .interleaved = new.sortKey { true } else { false }
        if sortChanges, isInterleaved { return nil }
        if distributionChanges {
            if isInterleaved { return nil }
            if sortChanges, !wasInterleaved, let both = sortKeyAndDistribution(new.sortKey, new.distribution) {
                statements.append(both)
            } else {
                if sortChanges {
                    guard let sort = sortKey(new.sortKey) else { return nil }
                    statements.append(sort)
                }
                if case .key(let column) = new.distribution, case .key = old.distribution {
                    statements.append(distributionKey(column))
                } else {
                    statements.append(distribution(new.distribution))
                }
            }
        } else if sortChanges {
            guard let sort = sortKey(new.sortKey) else { return nil }
            statements.append(sort)
        }
        guard kind != .materializedView else { return statements }
        let changed = new.encodings.filter { column, encoding in old.encoding(of: column) != encoding }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        let turnsAuto = new.encodesAutomatically && (!old.encodesAutomatically || !changed.isEmpty)
        if (!changed.isEmpty || turnsAuto) && isInterleaved { return nil }
        if let encodings = encodings(changed.map { ($0.key, $0.value) }) { statements.append(encodings) }
        if turnsAuto { statements.append(encodeAutomatically()) }
        return statements
    }

    // MARK: Columns

    /// `ADD COLUMN name type [DEFAULT …] [ENCODE …] [NOT NULL] [COLLATE …]`. Redshift adds one column a statement, and
    /// takes no identity, key or constraint on it: a NOT NULL column needs a DEFAULT for the rows already there.
    public func addColumn(_ draft: RelationalColumnDraft, encoding: RedshiftEncoding? = nil) -> String {
        prefix + " ADD COLUMN " + RedshiftDDL.column(draft, names: names, encoding: encoding, isAdded: true)
    }

    /// `DROP COLUMN name [CASCADE]`: not the last column, the distribution key or a sort key's column. RESTRICT, the
    /// default, refuses while a view or a key uses it; CASCADE drops those with it.
    public func dropColumn(_ name: String, cascade: Bool = false) -> String {
        prefix + " DROP COLUMN " + names.quoted(name) + (cascade ? " CASCADE" : "")
    }

    /// `RENAME COLUMN old TO new`.
    public func renameColumn(_ name: String, to newName: String) -> String {
        prefix + " RENAME COLUMN " + names.quoted(name) + " TO " + names.quotedNew(newName)
    }

    /// `ALTER COLUMN c TYPE varchar(n)`: a VARCHAR made longer, the only type change Redshift makes in place; not for a
    /// column with a default, in a key, or encoded BYTEDICT, RUNLENGTH, TEXT255 or TEXT32K. **Redshift refuses it inside
    /// a transaction block: send it on its own.**
    public func widen(_ column: String, to type: String) -> String {
        prefix + " ALTER COLUMN " + names.quoted(column) + " TYPE " + RedshiftDDL.typeText(type)
    }

    // MARK: Keys, name and owner

    /// `ADD [CONSTRAINT name] PRIMARY KEY|UNIQUE|FOREIGN KEY …`: informational keys Redshift records but doesn't
    /// enforce. A primary key's columns must be NOT NULL already. Nil for kinds Redshift doesn't have.
    public func addConstraint(_ draft: RelationalConstraintDraft) -> String? {
        RedshiftDDL.constraint(draft, names: names).map { prefix + " ADD " + $0 }
    }

    /// `DROP CONSTRAINT name [CASCADE]`.
    public func dropConstraint(_ name: String, cascade: Bool = false) -> String {
        prefix + " DROP CONSTRAINT " + names.quoted(name) + (cascade ? " CASCADE" : "")
    }

    /// `RENAME TO new`, in the same schema. Redshift renames views this way too, but not external tables or materialized
    /// views.
    public func rename(to newName: String) -> String {
        "ALTER TABLE " + names.qualified(table) + " RENAME TO " + names.quotedNew(newName)
    }

    /// `OWNER TO user`: views change owners this way too.
    public func owner(_ owner: String) -> String {
        "ALTER TABLE " + names.qualified(table) + " OWNER TO " + names.quoted(owner)
    }

    // MARK: Materialized views

    /// The range AUTO REFRESH's INTERVAL takes, in seconds.
    public static let refreshIntervals = 60...86_400

    /// `ALTER MATERIALIZED VIEW mv AUTO REFRESH YES [INTERVAL seconds]` or `… AUTO REFRESH NO`. Without an interval,
    /// Redshift refreshes a stale view at the cluster's default interval (300 seconds unless changed); an interval is
    /// kept within 60 to 86,400 seconds.
    public func autoRefresh(_ isOn: Bool, interval: Int? = nil) -> String {
        let view = "ALTER MATERIALIZED VIEW " + names.qualified(table)
        guard isOn else { return view + " AUTO REFRESH NO" }
        guard let interval else { return view + " AUTO REFRESH YES" }
        return view + " AUTO REFRESH YES INTERVAL \(min(max(interval, Self.refreshIntervals.lowerBound), Self.refreshIntervals.upperBound))"
    }
}

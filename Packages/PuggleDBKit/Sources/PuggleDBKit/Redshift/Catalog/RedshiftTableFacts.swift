import Foundation

/// The titles of the facts a Redshift table's details carry in `RelationalTableDetails.properties`, which the
/// structure tab and the details pane list as they are, and which `RedshiftTableFacts(details:)` reads back: rebuilds
/// and ALTERs that get only the details still know the table's keys and encodings.
///
/// Distribution Style, Sort Key, Encoding and Backup are also the titles DDL's table layout reads its facts by
/// (`RedshiftTableLayout.Property`), in the words written here: SHOW TABLE never writes SORTKEY AUTO or ENCODE AUTO,
/// so only these tell a rebuild to keep them.
public enum RedshiftTableProperties {
    /// "Late-Binding View" or "Temporary Table"; left out when the shared kind says it all.
    public static let kind = "Redshift Kind"
    /// "Datashare" or "External"; left out for a local object.
    public static let origin = "Origin"
    /// The distribution as SVV_TABLE_INFO writes it: "EVEN", "ALL", "KEY(customer_id)", "AUTO", "AUTO(ALL)",
    /// "AUTO(KEY(customer_id))" (`RedshiftCatalogDistribution.description`).
    public static let distributionStyle = "Distribution Style"
    /// "COMPOUND(a, b)", "INTERLEAVED(a, b)", "NONE", "AUTO" or "AUTO(SORTKEY(a))" with the columns Redshift picked
    /// (`RedshiftCatalogSortKey.description`); left out when Redshift doesn't say, as for a table whose AUTO key has
    /// no columns yet when SVV_TABLE_INFO isn't read or has no row for it.
    public static let sortKey = "Sort Key"
    /// "AUTO" when Redshift picks the columns' encodings (ENCODE AUTO), "By column" when they're set by hand; left
    /// out when Redshift doesn't say.
    public static let encoding = "Encoding"
    /// Each column's encoding: `id az64, name lzo` (names that need quotes have them).
    public static let columnEncodings = "Column Encodings"
    /// "Yes", or "No" for BACKUP NO; left out when Redshift doesn't say.
    public static let backup = "Backup"
    /// A materialized view's refresh: "Incremental" or "Full recompute", or why it can't be refreshed.
    public static let refresh = "Refresh"
    /// A materialized view's auto refresh: "Yes" or "No".
    public static let autoRefresh = "Auto Refresh"
    /// A materialized view's rows are out of date: "Yes" or "No".
    public static let stale = "Stale"
}

/// Everything Redshift says about one table or view: what its structure tab shows, and what a rebuild must keep.
///
/// Read with `RedshiftCatalogReader.tableFacts(of:session:)`. A fact Redshift didn't give is nil (and noted in `notes`
/// when it was asked for and refused), never a guess: SORTKEY AUTO and ENCODE AUTO, for instance, are known only from
/// SVV_TABLE_INFO, which only superusers read whole, or when SHOW TABLE states them.
public struct RedshiftTableFacts: Hashable, Sendable, Codable {
    public var object: RedshiftCatalogObject
    public var columns: [RedshiftColumnFacts]
    /// DISTSTYLE and DISTKEY; nil for views and external tables, and when Redshift doesn't say.
    public var distribution: RedshiftCatalogDistribution?
    /// The sort key: `.none` without one; nil for views and external tables, and when Redshift doesn't say (a table
    /// none of whose columns is in a key has SORTKEY AUTO with no columns picked yet, or none at all, and only
    /// SVV_TABLE_INFO tells which).
    public var sortKey: RedshiftCatalogSortKey?
    /// True when Redshift picks the columns' encodings (ENCODE AUTO), false when they're set by hand; nil when
    /// Redshift doesn't say.
    public var encodesAutomatically: Bool?
    /// False for BACKUP NO (the table is left out of snapshots), true for BACKUP YES; nil when Redshift doesn't say,
    /// which for a table it can read SHOW TABLE of means YES.
    public var isBackedUp: Bool?
    /// Primary, unique and foreign keys. Redshift doesn't enforce them, so none is `isTrusted`; the planner takes them
    /// as true.
    public var constraints: [RelationalConstraint]
    /// Foreign keys in other tables that point at this one.
    public var referencedBy: [RelationalConstraintReference]
    /// A view's query; nil for a table.
    public var viewDefinition: String?
    /// The statement that makes the object, as Redshift writes it (SHOW TABLE's CREATE TABLE, a view's CREATE VIEW),
    /// ending with ";\n"; nil when Redshift wouldn't give it.
    public var definition: String?
    /// A materialized view's state.
    public var materializedView: RedshiftMaterializedViewInfo?
    /// The table's rows and its size in bytes, when SVV_TABLE_INFO gave them.
    public var rowCount: Int64?
    public var size: Int64?
    /// What couldn't be read, and the warnings Redshift sent while reading, in sentences.
    public var notes: [String]

    public init(object: RedshiftCatalogObject, columns: [RedshiftColumnFacts], distribution: RedshiftCatalogDistribution? = nil, sortKey: RedshiftCatalogSortKey? = nil,
                encodesAutomatically: Bool? = nil, isBackedUp: Bool? = nil, constraints: [RelationalConstraint] = [],
                referencedBy: [RelationalConstraintReference] = [], viewDefinition: String? = nil, definition: String? = nil,
                materializedView: RedshiftMaterializedViewInfo? = nil, rowCount: Int64? = nil, size: Int64? = nil, notes: [String] = []) {
        self.object = object
        self.columns = columns
        self.distribution = distribution
        self.sortKey = sortKey
        self.encodesAutomatically = encodesAutomatically
        self.isBackedUp = isBackedUp
        self.constraints = constraints
        self.referencedBy = referencedBy
        self.viewDefinition = viewDefinition
        self.definition = definition
        self.materializedView = materializedView
        self.rowCount = rowCount
        self.size = size
        self.notes = notes
    }

    public var ref: RelationalObjectRef { object.ref }
    public var kind: RedshiftObjectKind { object.kind }
    public var owner: String { object.object.owner }
    public var comment: String? { object.object.comment }

    /// The column with this name, scalar by scalar.
    public func column(named name: String) -> RedshiftColumnFacts? {
        columns.first { ScalarName.same($0.name, name) }
    }

    // MARK: The shared model

    /// The facts as the shared model's details: the columns with their keys, the constraints, and Redshift's facts in
    /// `properties` under `RedshiftTableProperties`' titles.
    public var details: RelationalTableDetails {
        var relational = object.object
        relational.kind = object.kind.relationalKind
        if let rowCount { relational.estimatedRows = rowCount }
        if let size { relational.totalSize = size }
        var properties: [String: String] = [:]
        if object.kind != .table, object.kind.displayName != object.kind.relationalKind.displayName {
            properties[RedshiftTableProperties.kind] = object.kind.displayName
        }
        if object.origin != .local { properties[RedshiftTableProperties.origin] = object.origin.displayName }
        if let distribution { properties[RedshiftTableProperties.distributionStyle] = distribution.description }
        if let sortKey, !object.kind.isView, object.kind != .externalTable {
            properties[RedshiftTableProperties.sortKey] = sortKey.description
        }
        if let encodesAutomatically { properties[RedshiftTableProperties.encoding] = encodesAutomatically ? "AUTO" : "By column" }
        let encodings = columns.compactMap { column in column.encoding.map { RedshiftCatalogNames.quotedIfNeeded(column.name) + " " + $0 } }
        if !encodings.isEmpty { properties[RedshiftTableProperties.columnEncodings] = encodings.joined(separator: ", ") }
        if let isBackedUp { properties[RedshiftTableProperties.backup] = isBackedUp ? "Yes" : "No" }
        if let materializedView {
            if let refresh = materializedView.refreshProblem ?? materializedView.refreshMethod { properties[RedshiftTableProperties.refresh] = refresh }
            properties[RedshiftTableProperties.autoRefresh] = materializedView.autoRefresh ? "Yes" : "No"
            if let stale = materializedView.isStale { properties[RedshiftTableProperties.stale] = stale ? "Yes" : "No" }
        }
        return RelationalTableDetails(object: relational, columns: columns.map(\.column), constraints: constraints, referencedBy: referencedBy,
                                      viewDefinition: viewDefinition, tableSize: size, properties: properties, definition: definition)
    }

    /// The facts the details carry, read back: the kind, origin, distribution, sort key and encodings from
    /// `properties`, each column's place in the keys from them, and the rest from the details themselves.
    public init(details: RelationalTableDetails) {
        let properties = details.properties
        var kind = RedshiftObjectKind(relational: details.object.kind)
        if let text = properties[RedshiftTableProperties.kind], let named = RedshiftObjectKind.allCases.first(where: { $0.displayName == text }) {
            kind = named
        }
        let origin: RedshiftObjectOrigin = switch properties[RedshiftTableProperties.origin] {
        case RedshiftObjectOrigin.datashare.displayName: .datashare
        case RedshiftObjectOrigin.external.displayName: .external
        default: details.object.traits.contains(.external) ? .external : .local
        }
        let distribution = properties[RedshiftTableProperties.distributionStyle].flatMap(RedshiftCatalogDistribution.init)
        let sortKey = properties[RedshiftTableProperties.sortKey].flatMap(RedshiftCatalogSortKey.init)
        var encodings: [ScalarName: String] = [:]
        for pair in RedshiftCatalogNames.pairs(properties[RedshiftTableProperties.columnEncodings] ?? "") where encodings[ScalarName(pair.name)] == nil {
            encodings[ScalarName(pair.name)] = pair.word
        }
        let columns = details.columns.map { column in
            RedshiftColumnFacts(column: column, encoding: encodings[ScalarName(column.name)],
                                isDistributionKey: distribution?.key.map { ScalarName.same($0, column.name) } ?? false,
                                sortKeyPosition: sortKey?.position(of: column.name))
        }
        let encoding = properties[RedshiftTableProperties.encoding].map { $0.uppercased().contains("AUTO") }
        let backup = properties[RedshiftTableProperties.backup].map { !["NO", "N", "FALSE", "F", "0"].contains($0.uppercased()) }
        let object = RedshiftCatalogObject(object: details.object, kind: kind, origin: origin, distribution: distribution)
        self.init(object: object, columns: columns, distribution: distribution, sortKey: sortKey, encodesAutomatically: encoding, isBackedUp: backup,
                  constraints: details.constraints, referencedBy: details.referencedBy, viewDefinition: details.viewDefinition,
                  definition: details.definition, size: details.tableSize)
    }
}

extension RedshiftObjectKind {
    /// The Redshift kind a shared kind stands for when nothing says more: a view is a regular view.
    public init(relational kind: RelationalObjectKind) {
        switch kind {
        case .view: self = .view
        case .materializedView: self = .materializedView
        case .externalTable, .foreignTable: self = .externalTable
        default: self = .table
        }
    }
}

import Foundation

// What Amazon Redshift says about its databases, schemas, tables and views beyond the shared relational model: where an
// object's data lives, its own kind, and a table's distribution and sort keys. Other areas read these through
// `RedshiftCatalogReader`'s calls (`tableFacts(of:session:)`, `catalogObjects(in:database:session:)`…).

/// Where an object's data lives.
public enum RedshiftObjectOrigin: String, Hashable, Sendable, Codable, CaseIterable {
    /// In this cluster or workgroup.
    case local
    /// In another cluster, workgroup or account that shares it through a datashare: read here, and written only when the
    /// producer grants writes to the datashare and this namespace's association allows them (multi-warehouse writes).
    case datashare
    /// Outside Redshift: an external schema's tables, whose data is in S3 or another database.
    case external

    /// What the explorer calls it: "Local", "Datashare", "External".
    public var displayName: String {
        switch self {
        case .local: "Local"
        case .datashare: "Datashare"
        case .external: "External"
        }
    }

    /// Reads a database's or schema's type as SHOW DATABASES, SHOW SCHEMAS and the SVV views write it: "local",
    /// "shared" (made from a datashare), "EXTERNAL", "auto mounted catalog". Anything else is local.
    public init(type: String?) {
        let text = (type ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if text.contains("shar") {
            self = .datashare
        } else if text.contains("external") || text.contains("catalog") {
            self = .external
        } else {
            self = .local
        }
    }
}

/// What kind of table-like object Redshift says an object is: SHOW TABLES' `table_type` and `table_subtype`.
public enum RedshiftObjectKind: String, Hashable, Sendable, Codable, CaseIterable {
    case table
    /// A table that lasts as long as the session that made it.
    case temporaryTable
    case view
    /// A view made WITH NO SCHEMA BINDING: Redshift checks what it reads only when it runs, records no dependencies for
    /// it, and doesn't stop what it reads from being dropped.
    case lateBindingView
    case materializedView
    /// A table in an external schema, whose data is in S3 or another database.
    case externalTable

    /// Reads SHOW TABLES' `table_type` ("TABLE", "VIEW", "EXTERNAL TABLE", "LOCAL TEMPORARY") and `table_subtype`
    /// ("REGULAR TABLE", "TEMPORARY TABLE", "REGULAR VIEW", "LATE BINDING VIEW", "MATERIALIZED VIEW", "ICEBERG
    /// MATERIALIZED VIEW"); the subtype wins when it says. A temporary table is one when either says so. Without
    /// either, a table.
    public init(tableType: String?, subtype: String?) {
        let type = (tableType ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        let sub = (subtype ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        if sub.contains("MATERIALIZED") {
            self = .materializedView
        } else if sub.contains("LATE BINDING") {
            self = .lateBindingView
        } else if sub.contains("VIEW") {
            self = .view
        } else if type.contains("EXTERNAL") {
            self = .externalTable
        } else if type.contains("TEMP") || sub.contains("TEMP") {
            self = .temporaryTable
        } else if type.contains("VIEW") {
            self = .view
        } else {
            self = .table
        }
    }

    /// The shared model's kind: a late-binding view is a view, a temporary table a table.
    public var relationalKind: RelationalObjectKind {
        switch self {
        case .table, .temporaryTable: .table
        case .view, .lateBindingView: .view
        case .materializedView: .materializedView
        case .externalTable: .externalTable
        }
    }

    /// What the explorer and menus call it: "Table", "Late-Binding View".
    public var displayName: String {
        switch self {
        case .table: "Table"
        case .temporaryTable: "Temporary Table"
        case .view: "View"
        case .lateBindingView: "Late-Binding View"
        case .materializedView: "Materialized View"
        case .externalTable: "External Table"
        }
    }

    /// A view of any kind.
    public var isView: Bool { self == .view || self == .lateBindingView || self == .materializedView }
}

/// A database as SHOW DATABASES lists it.
public struct RedshiftDatabaseInfo: Hashable, Sendable, Codable, Identifiable {
    public var name: String
    /// The owner's user ID as Redshift gives it ("100"); empty when it doesn't say.
    public var ownerID: String
    /// Redshift's words for its type: "local", "shared" (made from a datashare), "auto mounted catalog".
    public var type: String
    /// Its privileges as Redshift writes them; nil when none were granted.
    public var acl: String?
    /// "Snapshot Isolation" or "Serializable"; nil when Redshift doesn't say.
    public var isolationLevel: String?
    /// Redshift's own text about it (a datashare database's producer); nil without one.
    public var parameters: String?

    public init(name: String, ownerID: String = "", type: String = "local", acl: String? = nil, isolationLevel: String? = nil, parameters: String? = nil) {
        self.name = name
        self.ownerID = ownerID
        self.type = type
        self.acl = acl
        self.isolationLevel = isolationLevel
        self.parameters = parameters
    }

    public var id: String { name }

    /// Local, made from a datashare, or external (the data catalog Redshift mounts).
    public var origin: RedshiftObjectOrigin { RedshiftObjectOrigin(type: type) }

    /// Redshift's own databases, which no one works in: the templates and the one it keeps its own data in.
    public var isSystem: Bool { RedshiftDatabaseInfo.systemNames.contains(name) }

    static let systemNames: Set<String> = ["template0", "template1", "padb_harvest"]
}

/// A schema as SHOW SCHEMAS lists it.
public struct RedshiftSchemaInfo: Hashable, Sendable, Codable, Identifiable {
    public var database: String
    public var name: String
    /// The owner's user ID as Redshift gives it ("100"); empty when it doesn't say.
    public var ownerID: String
    /// Redshift's words for its type: "local", "EXTERNAL", "shared".
    public var type: String
    /// Its privileges as Redshift writes them; nil when none were granted.
    public var acl: String?
    /// The database an external or shared schema maps; nil for a local one.
    public var sourceDatabase: String?
    /// An external schema's options as Redshift writes them (its IAM role, its region); nil without any.
    public var options: String?

    public init(database: String, name: String, ownerID: String = "", type: String = "local", acl: String? = nil, sourceDatabase: String? = nil,
                options: String? = nil) {
        self.database = database
        self.name = name
        self.ownerID = ownerID
        self.type = type
        self.acl = acl
        self.sourceDatabase = sourceDatabase
        self.options = options
    }

    public var id: String { database + "\u{0}" + name }

    /// Local, shared from a datashare, or external.
    public var origin: RedshiftObjectOrigin { RedshiftObjectOrigin(type: type) }

    /// Redshift's own: `pg_catalog`, `information_schema`, `pg_automv`, `pg_internal`, `catalog_history` and the
    /// temporary schemas.
    public var isSystem: Bool { RedshiftSchemaInfo.isSystem(name) }

    /// The shared model's schema. Its owner is left empty: SHOW SCHEMAS gives only the owner's ID.
    public var relational: RelationalSchema { RelationalSchema(name: name, isSystem: isSystem) }

    /// Whether a schema of this name is Redshift's own.
    public static func isSystem(_ name: String) -> Bool {
        ["pg_catalog", "information_schema", "pg_automv", "pg_internal", "pg_toast", "catalog_history"].contains(name)
            || name.hasPrefix("pg_temp_") || name.hasPrefix("pg_toast_temp_")
    }
}

/// How a table's rows are spread across the cluster's slices, as the catalog shows it: DISTSTYLE and DISTKEY, with
/// what Redshift chose for an AUTO table when it says.
public struct RedshiftCatalogDistribution: Hashable, Sendable, Codable, CustomStringConvertible {
    /// A distribution style.
    public enum Style: String, Hashable, Sendable, Codable, CaseIterable {
        /// Redshift picks ALL, EVEN or KEY and changes it as the table grows.
        case auto = "AUTO"
        case even = "EVEN"
        case key = "KEY"
        case all = "ALL"
    }

    public var style: Style
    /// What Redshift chose for an AUTO table (ALL, EVEN or KEY); nil when it doesn't say, and for other styles.
    public var effectiveStyle: Style?
    /// The distribution key's column: a KEY table's, or the one Redshift chose for AUTO (KEY) when it says.
    public var key: String?

    public init(style: Style, effectiveStyle: Style? = nil, key: String? = nil) {
        self.style = style
        self.effectiveStyle = style == .auto ? effectiveStyle : nil
        self.key = key
    }

    /// Reads Redshift's words for it, as SHOW TABLES, SVV_TABLE_INFO and `description` write them: "EVEN", "ALL",
    /// "KEY", "KEY(id)", "KEY (id)", "AUTO", "AUTO (ALL)", "AUTO(EVEN)", "AUTO (KEY)", "AUTO(KEY(id))". Nil for empty
    /// text and anything else.
    public init?(_ text: String) {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let style = Self.word(&rest) else { return nil }
        if style == .auto {
            guard let inner = Self.parenthesized(&rest) else {
                guard rest.isEmpty else { return nil }
                self.init(style: .auto)
                return
            }
            var innerRest = Substring(inner)
            guard let effective = Self.word(&innerRest), effective != .auto else { return nil }
            let key = Self.parenthesized(&innerRest).map(RedshiftCatalogNames.unquoted)
            guard innerRest.isEmpty, rest.isEmpty else { return nil }
            self.init(style: .auto, effectiveStyle: effective, key: effective == .key ? key : nil)
        } else {
            let key = Self.parenthesized(&rest).map(RedshiftCatalogNames.unquoted)
            guard rest.isEmpty, key == nil || style == .key else { return nil }
            self.init(style: style, key: key)
        }
    }

    /// Reads `pg_class`'s numbers, as PG_CLASS_INFO gives them: `reldiststyle` 0 EVEN, 1 KEY, 8 ALL, 9 AUTO, and
    /// `releffectivediststyle` 10 AUTO (ALL), 11 AUTO (EVEN), 12 AUTO (KEY). Nil for other numbers.
    public init?(classStyle: Int, effectiveStyle: Int? = nil, key: String? = nil) {
        switch classStyle {
        case 0: self.init(style: .even)
        case 1: self.init(style: .key, key: key)
        case 8: self.init(style: .all)
        case 9:
            let effective: Style? = switch effectiveStyle {
            case 10: .all
            case 11: .even
            case 12: .key
            default: nil
            }
            self.init(style: .auto, effectiveStyle: effective, key: effective == .key ? key : nil)
        default: return nil
        }
    }

    /// The style with what Redshift chose for an AUTO table, for a badge: "AUTO (KEY)", "EVEN".
    public var styleDescription: String {
        effectiveStyle.map { style.rawValue + " (" + $0.rawValue + ")" } ?? style.rawValue
    }

    /// As SVV_TABLE_INFO's `diststyle` writes it: "EVEN", "ALL", "KEY(id)", "AUTO", "AUTO(ALL)", "AUTO(EVEN)",
    /// "AUTO(KEY(id))"; a key that needs quotes has them.
    public var description: String {
        let keyText = key.map { "(" + RedshiftCatalogNames.quotedIfNeeded($0) + ")" } ?? ""
        if let effectiveStyle {
            return style.rawValue + "(" + effectiveStyle.rawValue + (effectiveStyle == .key ? keyText : "") + ")"
        }
        return style.rawValue + (style == .key ? keyText : "")
    }

    private static func word(_ text: inout Substring) -> Style? {
        text = text.drop { $0 == " " }
        for style in Style.allCases where text.uppercased().hasPrefix(style.rawValue) {
            let after = text.dropFirst(style.rawValue.count)
            guard after.first.map({ $0 == " " || $0 == "(" }) ?? true else { continue }
            text = after.drop { $0 == " " }
            return style
        }
        return nil
    }

    /// The text inside a leading pair of parentheses (nested ones kept, quoted names read whole); nil without one.
    private static func parenthesized(_ text: inout Substring) -> String? {
        text = text.drop { $0 == " " }
        guard text.first == "(" else { return nil }
        var depth = 0
        var inQuotes = false
        for index in text.indices {
            let character = text[index]
            if character == "\"" { inQuotes.toggle() }
            guard !inQuotes else { continue }
            if character == "(" { depth += 1 }
            if character == ")" {
                depth -= 1
                if depth == 0 {
                    let inner = text[text.index(after: text.startIndex)..<index].trimmingCharacters(in: .whitespaces)
                    text = text[text.index(after: index)...].drop { $0 == " " }
                    return inner
                }
            }
        }
        return nil
    }
}

/// A table's sort key: SORTKEY, COMPOUND SORTKEY, INTERLEAVED SORTKEY or SORTKEY AUTO.
public struct RedshiftCatalogSortKey: Hashable, Sendable, Codable, CustomStringConvertible {
    /// How the key sorts.
    public enum Style: String, Hashable, Sendable, Codable, CaseIterable {
        /// No sort key.
        case none = "NONE"
        case compound = "COMPOUND"
        case interleaved = "INTERLEAVED"
        /// Redshift picks the key (SORTKEY AUTO), and may not have picked one yet.
        case auto = "AUTO"
    }

    public var style: Style
    /// The key's columns in order; for AUTO, the ones Redshift picked so far.
    public var columns: [String]

    public init(style: Style, columns: [String] = []) {
        self.style = columns.isEmpty && (style == .compound || style == .interleaved) ? .none : style
        self.columns = style == .none ? [] : columns
    }

    /// No sort key.
    public static let none = RedshiftCatalogSortKey(style: .none)

    /// From each column's place in the key, as SHOW COLUMNS' `sort_key` and `pg_attribute.attsortkeyord` give it: 0
    /// for a column outside the key, its place from 1 in a compound key, and in an interleaved key its place with signs
    /// that alternate. `type` is SHOW COLUMNS' `sort_key_type` ("COMPOUND", "INTERLEAVED"), when it says.
    public init(positions: [(column: String, position: Int)], type: String? = nil) {
        let keyed = positions.filter { $0.position != 0 }.sorted { abs($0.position) < abs($1.position) }
        let typeText = (type ?? "").uppercased()
        let interleaved = typeText.contains("INTERLEAVED") || (!typeText.contains("COMPOUND") && keyed.contains { $0.position < 0 })
        self.init(style: keyed.isEmpty ? .none : interleaved ? .interleaved : .compound, columns: keyed.map(\.column))
    }

    /// Reads `description`'s words, and SVV_TABLE_INFO's for an AUTO key: "COMPOUND(a, b)", "INTERLEAVED(a)",
    /// "NONE", "AUTO", "AUTO(SORTKEY)", "AUTO(SORTKEY(a))", in any case, with or without a space before the
    /// parenthesis. Nil for anything else.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        guard let style = Style.allCases.first(where: { upper.hasPrefix($0.rawValue) }) else { return nil }
        var rest = trimmed.dropFirst(style.rawValue.count).trimmingCharacters(in: .whitespaces)
        if rest.isEmpty {
            guard style == .none || style == .auto else { return nil }
            self.init(style: style)
            return
        }
        guard style != .none, rest.hasPrefix("("), rest.hasSuffix(")") else { return nil }
        rest = String(rest.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if style == .auto, rest.uppercased().hasPrefix("SORTKEY") {
            // SVV_TABLE_INFO's AUTO(SORTKEY) and AUTO(SORTKEY(a)).
            rest = String(rest.dropFirst("SORTKEY".count)).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                self.init(style: .auto)
                return
            }
            guard rest.hasPrefix("("), rest.hasSuffix(")") else { return nil }
            rest = String(rest.dropFirst().dropLast())
        }
        let columns = RedshiftCatalogNames.list(rest)
        guard !columns.isEmpty else { return nil }
        self.init(style: style, columns: columns)
    }

    /// As Redshift's words write it: "COMPOUND(a, b)", "INTERLEAVED(a, b)", "NONE", and for AUTO "AUTO", or
    /// "AUTO(SORTKEY(a))" with the columns Redshift picked, as SVV_TABLE_INFO writes it; names that need quotes have
    /// them.
    public var description: String {
        guard !columns.isEmpty else { return style.rawValue }
        let list = columns.map(RedshiftCatalogNames.quotedIfNeeded).joined(separator: ", ")
        return style == .auto ? "AUTO(SORTKEY(" + list + "))" : style.rawValue + "(" + list + ")"
    }

    /// A column's place in the key, from 1; nil when it isn't in it.
    public func position(of column: String) -> Int? {
        columns.firstIndex { ScalarName.same($0, column) }.map { $0 + 1 }
    }
}

/// A column with what Redshift adds to it: its compression encoding and its place in the distribution and sort keys.
/// Its identity (`IDENTITY(seed, step)` is `.always`, `GENERATED BY DEFAULT AS IDENTITY` is `.byDefault`), with the
/// seed and step, is the shared column's.
public struct RedshiftColumnFacts: Hashable, Sendable, Codable, Identifiable {
    public var column: RelationalColumnInfo
    /// Its compression encoding as Redshift writes it ("az64", "lzo", "zstd", "raw", "bytedict"); nil when Redshift
    /// doesn't say (a view's column, an external table's).
    public var encoding: String?
    /// The table's distribution key.
    public var isDistributionKey: Bool
    /// Its place in the sort key, from 1; nil when it isn't in it.
    public var sortKeyPosition: Int?

    public init(column: RelationalColumnInfo, encoding: String? = nil, isDistributionKey: Bool = false, sortKeyPosition: Int? = nil) {
        self.column = column
        self.encoding = encoding
        self.isDistributionKey = isDistributionKey
        self.sortKeyPosition = sortKeyPosition
    }

    public var name: String { column.name }
    public var id: String { column.name }
}

/// A materialized view's state, as SVV_MV_INFO gives it.
public struct RedshiftMaterializedViewInfo: Hashable, Sendable, Codable {
    public var ref: RelationalObjectRef
    /// The user who owns it.
    public var owner: String
    /// Its rows are out of date: a base table changed since it was last refreshed. Nil when Redshift doesn't know (one
    /// over external tables, or after a restart before a refresh).
    public var isStale: Bool?
    /// SVV_MV_INFO's state: 0 refreshes by recomputing, 1 incrementally, 101 to 105 can't be refreshed.
    public var state: Int?
    /// Redshift refreshes it on its own (AUTO REFRESH YES).
    public var autoRefresh: Bool
    /// The auto refresh's interval in seconds, when it has one of its own.
    public var autoRefreshInterval: Int?
    /// Redshift may answer queries from it that don't name it.
    public var autoRewrite: Bool

    public init(ref: RelationalObjectRef, owner: String = "", isStale: Bool? = nil, state: Int? = nil, autoRefresh: Bool = false,
                autoRefreshInterval: Int? = nil, autoRewrite: Bool = false) {
        self.ref = ref
        self.owner = owner
        self.isStale = isStale
        self.state = state
        self.autoRefresh = autoRefresh
        self.autoRefreshInterval = autoRefreshInterval
        self.autoRewrite = autoRewrite
    }

    /// How a refresh brings it up to date: "Incremental" or "Full recompute"; nil when it can't be refreshed or Redshift
    /// doesn't say.
    public var refreshMethod: String? {
        switch state {
        case 0: "Full recompute"
        case 1: "Incremental"
        default: nil
        }
    }

    /// Why it can't be refreshed, in Redshift's terms; nil when it can.
    public var refreshProblem: String? {
        switch state {
        case 101: "It can’t be refreshed: a column of a table it reads was dropped."
        case 102: "It can’t be refreshed: the type of a column of a table it reads changed."
        case 103: "It can’t be refreshed: a table it reads was renamed."
        case 104: "It can’t be refreshed: a column of a table it reads was renamed."
        case 105: "It can’t be refreshed: a schema it reads from was renamed."
        case let state? where state > 100: "It can’t be refreshed (state \(state))."
        default: nil
        }
    }
}

/// A view or materialized view that reads an object, directly or through others: what a rebuild of the object drops
/// and makes again, in order. Late-binding views aren't among them: Redshift records nothing for them, and they keep
/// working when what they read is made again under the same name.
public struct RedshiftDependentObject: Hashable, Sendable, Codable {
    public var ref: RelationalObjectRef
    public var kind: RedshiftObjectKind
    /// The user who owns it, to give it back after it's made again.
    public var owner: String
    /// The statement that makes it again, ending with ";\n"; empty when Redshift wouldn't give it.
    public var definition: String
    /// 1 for an object that reads the object itself, 2 for one that reads one of those, and so on.
    public var depth: Int

    public init(ref: RelationalObjectRef, kind: RedshiftObjectKind, owner: String = "", definition: String = "", depth: Int = 1) {
        self.ref = ref
        self.kind = kind
        self.owner = owner
        self.definition = definition
        self.depth = depth
    }
}

/// A table or view as SHOW TABLES lists it, with what Redshift adds to the shared model's object.
public struct RedshiftCatalogObject: Hashable, Sendable, Codable, Identifiable {
    /// The shared model's object: its name, kind, owner and comment, `.external` for an external table, `.system` in a
    /// system schema.
    public var object: RelationalObject
    public var kind: RedshiftObjectKind
    public var origin: RedshiftObjectOrigin
    /// A table's distribution style, as SHOW TABLES gives it; nil for views and external tables, and when Redshift
    /// doesn't say.
    public var distribution: RedshiftCatalogDistribution?
    /// Its privileges as Redshift writes them; nil when none were granted.
    public var acl: String?
    /// When its structure last changed, and when its rows last changed, as Redshift writes the times; nil when it
    /// doesn't say.
    public var lastAltered: String?
    public var lastModified: String?

    public init(object: RelationalObject, kind: RedshiftObjectKind, origin: RedshiftObjectOrigin = .local, distribution: RedshiftCatalogDistribution? = nil,
                acl: String? = nil, lastAltered: String? = nil, lastModified: String? = nil) {
        self.object = object
        self.kind = kind
        self.origin = origin
        self.distribution = distribution
        self.acl = acl
        self.lastAltered = lastAltered
        self.lastModified = lastModified
    }

    public var ref: RelationalObjectRef { object.ref }
    public var id: RelationalObjectRef { object.ref }
}

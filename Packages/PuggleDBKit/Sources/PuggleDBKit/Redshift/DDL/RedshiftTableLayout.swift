import Foundation

/// How Amazon Redshift spreads a table's rows over the slices of its compute nodes (dg/r_CREATE_TABLE_NEW.html,
/// DISTSTYLE).
public enum RedshiftDistribution: Hashable, Sendable, Codable {
    /// Redshift picks ALL, EVEN or KEY itself and changes it as the table grows: the default for a new table.
    case auto
    /// Rows go round the slices in turn.
    case even
    /// Every node keeps a copy of every row.
    case all
    /// Rows go by one column's values: the distribution key.
    case key(String)

    /// The style's word: AUTO, EVEN, ALL or KEY.
    public var style: String {
        switch self {
        case .auto: "AUTO"
        case .even: "EVEN"
        case .all: "ALL"
        case .key: "KEY"
        }
    }

    /// The distribution key's column; nil for the other styles.
    public var keyColumn: String? {
        if case .key(let column) = self { column } else { nil }
    }

    /// The distribution as Redshift shows it: SVV_TABLE_INFO's `diststyle` ("EVEN", "ALL", "KEY(customer_id)", and
    /// "AUTO(ALL)", "AUTO(EVEN)" or "AUTO(KEY(customer_id))" for a table whose style Redshift picks), or a style's word
    /// with its key column given apart (`key`). Nil for text it doesn't know, and for KEY without a column.
    public init?(shown: String, key: String? = nil) {
        let text = shown.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = text.uppercased()
        if upper == "AUTO" || upper.hasPrefix("AUTO(") {
            self = .auto
        } else if upper == "EVEN" {
            self = .even
        } else if upper == "ALL" {
            self = .all
        } else if upper == "KEY" {
            guard let key = RedshiftDDLText.nonEmpty(key) else { return nil }
            self = .key(key)
        } else if upper.hasPrefix("KEY("), text.hasSuffix(")") {
            let inside = String(text.dropFirst(4).dropLast())
            guard let column = RedshiftDDLText.nonEmpty(RedshiftDDLText.unquoted(inside.trimmingCharacters(in: .whitespaces))) else { return nil }
            self = .key(column)
        } else {
            return nil
        }
    }
}

/// How a table's rows are ordered on disk: its sort key (dg/r_CREATE_TABLE_NEW.html, SORTKEY).
public enum RedshiftSortKey: Hashable, Sendable, Codable {
    /// Redshift picks the sort key itself, and may change it: the default for a new table.
    case auto
    /// No sort key. Only ALTER SORTKEY NONE leaves a table without one: a new table that names none sorts by AUTO.
    case none
    /// Rows sorted by the columns in their order (COMPOUND, the default kind): at most 400 columns.
    case compound([String])
    /// Each column weighted the same (INTERLEAVED): at most eight columns, and only a new table can have one.
    case interleaved([String])

    /// The most columns a compound sort key has.
    public static let maxCompoundColumns = 400
    /// The most columns an interleaved sort key has.
    public static let maxInterleavedColumns = 8

    /// The key's columns, in order; none for AUTO and NONE.
    public var columns: [String] {
        switch self {
        case .compound(let columns), .interleaved(let columns): columns
        case .auto, .none: []
        }
    }

    /// The key without the column named `name`: AUTO when it was the only one.
    func removing(_ name: String) -> RedshiftSortKey {
        switch self {
        case .compound(let columns):
            let kept = columns.filter { !ScalarName.same($0, name) }
            return kept.isEmpty ? .auto : .compound(kept)
        case .interleaved(let columns):
            let kept = columns.filter { !ScalarName.same($0, name) }
            return kept.isEmpty ? .auto : .interleaved(kept)
        case .auto, .none:
            return self
        }
    }

    /// The key with a column's new name.
    func renaming(_ name: String, to newName: String) -> RedshiftSortKey {
        switch self {
        case .compound(let columns): .compound(columns.map { ScalarName.same($0, name) ? newName : $0 })
        case .interleaved(let columns): .interleaved(columns.map { ScalarName.same($0, name) ? newName : $0 })
        case .auto, .none: self
        }
    }
}

/// A column's compression encoding (dg/c_Compression_encodings.html), by its keyword in lower case: "az64", "zstd".
/// Encodings Redshift adds later are kept by name, so a table that has one is still written as it is.
public struct RedshiftEncoding: Hashable, Sendable, Codable, CustomStringConvertible {
    /// The keyword in lower case.
    public let name: String

    /// An encoding by its keyword, in any case.
    public init(_ name: String) {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static let raw = RedshiftEncoding("raw")
    public static let az64 = RedshiftEncoding("az64")
    public static let bytedict = RedshiftEncoding("bytedict")
    public static let delta = RedshiftEncoding("delta")
    public static let delta32k = RedshiftEncoding("delta32k")
    public static let lzo = RedshiftEncoding("lzo")
    public static let mostly8 = RedshiftEncoding("mostly8")
    public static let mostly16 = RedshiftEncoding("mostly16")
    public static let mostly32 = RedshiftEncoding("mostly32")
    public static let runlength = RedshiftEncoding("runlength")
    public static let text255 = RedshiftEncoding("text255")
    public static let text32k = RedshiftEncoding("text32k")
    public static let zstd = RedshiftEncoding("zstd")

    /// Every encoding Redshift documents, in its documentation's order.
    public static let all: [RedshiftEncoding] = [.raw, .az64, .bytedict, .delta, .delta32k, .lzo, .mostly8, .mostly16, .mostly32, .runlength, .text255,
                                                 .text32k, .zstd]

    /// The keyword as SQL writes it: AZ64.
    public var keyword: String { name.uppercased() }

    public var description: String { keyword }

    /// Whether it's one Redshift documents.
    public var isKnown: Bool { Self.all.contains(self) }

    /// Whether ALTER COLUMN … TYPE can widen a VARCHAR with this encoding: not BYTEDICT, RUNLENGTH, TEXT255 or TEXT32K
    /// (dg/r_ALTER_TABLE.html).
    public var allowsWidening: Bool { ![.bytedict, .runlength, .text255, .text32k].contains(self) }

    /// Whether a column of the type can have this encoding, by AWS's table of encodings and the types each takes. Types
    /// the table doesn't list take RAW and the encoding Redshift gives them itself (AZ64 for TIME and TIMETZ; LZO and
    /// ZSTD for VARBYTE); an encoding Redshift doesn't document is left to the server.
    public func fits(_ typeName: String) -> Bool {
        guard isKnown else { return true }
        if self == .raw { return true }
        let base = RedshiftDDLType(typeName).base
        switch self {
        case .az64: return [.smallint, .integer, .bigint, .decimal, .date, .time, .timetz, .timestamp, .timestamptz].contains(base)
        case .bytedict: return [.smallint, .integer, .bigint, .decimal, .real, .double, .char, .varchar, .date, .timestamp, .timestamptz].contains(base)
        case .delta: return [.smallint, .integer, .bigint, .decimal, .date, .timestamp].contains(base)
        case .delta32k: return [.integer, .bigint, .decimal, .date, .timestamp].contains(base)
        case .lzo: return [.smallint, .integer, .bigint, .decimal, .char, .varchar, .date, .timestamp, .timestamptz, .superType, .varbyte].contains(base)
        case .mostly8: return [.smallint, .integer, .bigint, .decimal].contains(base)
        case .mostly16: return [.integer, .bigint, .decimal].contains(base)
        case .mostly32: return [.bigint, .decimal].contains(base)
        case .runlength:
            return [.smallint, .integer, .bigint, .decimal, .real, .double, .boolean, .char, .varchar, .date, .timestamp, .timestamptz].contains(base)
        case .text255, .text32k: return base == .varchar
        case .zstd:
            return [.smallint, .integer, .bigint, .decimal, .real, .double, .boolean, .char, .varchar, .date, .timestamp, .timestamptz, .superType, .varbyte]
                .contains(base)
        default: return true
        }
    }

    /// The encodings a column of the type can have, RAW first.
    public static func choices(for typeName: String) -> [RedshiftEncoding] {
        all.filter { $0.fits(typeName) }
    }

    /// The encoding Redshift gives a column that names none, in a table that isn't ENCODE AUTO: RAW for a sort key's
    /// columns, a temporary table's, and BOOLEAN, REAL, DOUBLE PRECISION, GEOMETRY and GEOGRAPHY; AZ64 for numbers, dates
    /// and times; LZO for CHAR, VARCHAR and VARBYTE (dg/r_CREATE_TABLE_NEW.html, ENCODE). RAW for anything else.
    public static func initial(for typeName: String, isSortKey: Bool = false, isTemporary: Bool = false) -> RedshiftEncoding {
        if isSortKey || isTemporary { return .raw }
        switch RedshiftDDLType(typeName).base {
        case .smallint, .integer, .bigint, .decimal, .date, .time, .timetz, .timestamp, .timestamptz: return .az64
        case .char, .varchar, .varbyte: return .lzo
        default: return .raw
        }
    }
}

/// A table's layout: how Redshift distributes, sorts, compresses and backs it up, beyond its columns and keys. A
/// rebuild makes the new table with it, and the structure tab's Redshift settings change it in place
/// (`RedshiftTableAlter`).
public struct RedshiftTableLayout: Hashable, Sendable, Codable {
    public var distribution: RedshiftDistribution
    public var sortKey: RedshiftSortKey
    /// Each column's encoding, by its name; a column that isn't here has the encoding Redshift picked.
    public var encodings: [String: RedshiftEncoding]
    /// Redshift manages every column's encoding (ENCODE AUTO): the default for a table none of whose columns names one.
    public var encodesAutomatically: Bool
    /// Snapshots include the table (BACKUP YES), the default. BACKUP NO matters only on DC2 nodes: RA3 nodes and
    /// Serverless back every table up.
    public var isBackedUp: Bool

    /// A new table's layout, unless it names another: AUTO distribution and sort key, ENCODE AUTO, backed up.
    public init(distribution: RedshiftDistribution = .auto, sortKey: RedshiftSortKey = .auto, encodings: [String: RedshiftEncoding] = [:],
                encodesAutomatically: Bool = true, isBackedUp: Bool = true) {
        self.distribution = distribution
        self.sortKey = sortKey
        self.encodings = encodings
        self.encodesAutomatically = encodesAutomatically
        self.isBackedUp = isBackedUp
    }

    /// A column's encoding, its name compared scalar by scalar; nil when the layout doesn't say.
    public func encoding(of column: String) -> RedshiftEncoding? {
        if let encoding = encodings[column] { return encoding }
        return encodings.first { ScalarName.same($0.key, column) }?.value
    }

    /// Whether the column is the distribution key.
    public func isDistributionKey(_ column: String) -> Bool {
        distribution.keyColumn.map { ScalarName.same($0, column) } ?? false
    }

    /// Whether the column is one of the sort key's.
    public func isSortKey(_ column: String) -> Bool {
        sortKey.columns.contains { ScalarName.same($0, column) }
    }

    /// The layout with a column's new name.
    func renaming(_ name: String, to newName: String) -> RedshiftTableLayout {
        var layout = self
        if isDistributionKey(name) { layout.distribution = .key(newName) }
        layout.sortKey = sortKey.renaming(name, to: newName)
        if let key = encodings.keys.first(where: { ScalarName.same($0, name) }), let encoding = encodings[key] {
            layout.encodings[key] = nil
            layout.encodings[newName] = encoding
        }
        return layout
    }

    // MARK: Read from a table's details

    /// The titles of the facts a table's details carry about its layout (`RelationalTableDetails.properties`), the
    /// catalog's (`RedshiftTableProperties`).
    public enum Property {
        /// The distribution as SVV_TABLE_INFO shows it: "EVEN", "KEY(customer_id)", "AUTO(ALL)".
        public static let distribution = RedshiftTableProperties.distributionStyle
        /// The sort key: "AUTO", "NONE", "COMPOUND(order_date, customer_id)" or "INTERLEAVED(region, day)"; bare
        /// columns ("order_date, customer_id") are a compound key.
        public static let sortKey = RedshiftTableProperties.sortKey
        /// "AUTO" when Redshift manages the columns' encodings; anything else when it doesn't.
        public static let encoding = RedshiftTableProperties.encoding
        /// "NO" for a table snapshots leave out.
        public static let backup = RedshiftTableProperties.backup
        /// Each column's encoding: `id az64, "Order Date" raw`.
        public static let columnEncodings = RedshiftTableProperties.columnEncodings
    }

    /// What a table's details say of its layout: its definition's (SHOW TABLE's CREATE TABLE, when `definition` holds
    /// one), with what its properties say (`Property`) over it: the distribution as Redshift shows it, an AUTO or NONE
    /// sort key (a definition writes the key it has now), ENCODE AUTO and BACKUP, and the columns' encodings the
    /// definition doesn't give. Nil when they say nothing.
    public init?(details: RelationalTableDetails) {
        let definition = details.definition.flatMap { RedshiftTableDefinition($0) }
        let properties = details.properties
        let distribution = properties[Property.distribution].flatMap { RedshiftDistribution(shown: $0) }
        let sortKey = properties[Property.sortKey].flatMap(Self.sortKey(shown:))
        let encoding = RedshiftDDLText.nonEmpty(properties[Property.encoding])
        let backup = RedshiftDDLText.nonEmpty(properties[Property.backup])
        let encodings = Self.encodings(shown: properties[Property.columnEncodings] ?? "")
        guard definition != nil || distribution != nil || sortKey != nil || encoding != nil || backup != nil || !encodings.isEmpty else { return nil }
        var layout = definition?.layout ?? RedshiftTableLayout()
        if let distribution { layout.distribution = distribution }
        if let sortKey, definition == nil || sortKey == .auto || sortKey == RedshiftSortKey.none { layout.sortKey = sortKey }
        if let encoding { layout.encodesAutomatically = encoding.uppercased().contains("AUTO") }
        if let backup { layout.isBackedUp = !["NO", "N", "FALSE", "F", "0"].contains(backup.uppercased()) }
        for (column, encoding) in encodings where layout.encoding(of: column) == nil { layout.encodings[column] = encoding }
        self = layout
    }

    /// Columns' encodings as the Column Encodings property lists them (`id az64, "Order Date" raw`), by column.
    static func encodings(shown: String) -> [String: RedshiftEncoding] {
        var encodings: [String: RedshiftEncoding] = [:]
        for pair in RedshiftDDLText.splitTopLevel(shown) {
            guard let space = pair.lastIndex(of: " ") else { continue }
            let name = RedshiftDDLText.unquoted(String(pair[..<space]))
            let encoding = pair[pair.index(after: space)...].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty, !encoding.isEmpty else { continue }
            encodings[name] = RedshiftEncoding(encoding)
        }
        return encodings
    }

    /// A sort key as the Sort Key property writes it.
    static func sortKey(shown: String) -> RedshiftSortKey? {
        let text = shown.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = text.uppercased()
        if upper.isEmpty { return nil }
        if upper == "AUTO" || upper.hasPrefix("AUTO(") { return .auto }
        if upper == "NONE" { return RedshiftSortKey.none }
        func columns(_ inside: Substring) -> [String] {
            RedshiftDDLText.splitTopLevel(String(inside)).compactMap { RedshiftDDLText.nonEmpty(RedshiftDDLText.unquoted($0)) }
        }
        for (word, make) in [("INTERLEAVED(", RedshiftSortKey.interleaved), ("COMPOUND(", RedshiftSortKey.compound)] where upper.hasPrefix(word) {
            guard text.hasSuffix(")") else { return nil }
            let found = columns(text.dropFirst(word.count).dropLast())
            return found.isEmpty ? nil : make(found)
        }
        let found = columns(Substring(text))
        return found.isEmpty ? nil : .compound(found)
    }

    // MARK: What Redshift refuses in place

    /// Why Redshift wouldn't change the table's distribution in place to `new`, in a sentence; nil when it would
    /// (dg/r_ALTER_TABLE.html): not with an interleaved sort key, ALL and EVEN not for a temporary table, and a key
    /// must be a column of a type a key can have.
    public func problem(distributingBy new: RedshiftDistribution, columns: [RelationalColumnInfo], isTemporary: Bool = false) -> String? {
        if case .interleaved = sortKey {
            return "A table with an interleaved sort key can’t change its distribution in place: change its sort key first, or rebuild it."
        }
        switch new {
        case .all, .even:
            if isTemporary { return "A temporary table can’t change to \(new.style) distribution." }
        case .key(let column):
            if let problem = Self.keyProblem(column, columns: columns, what: "distribution key") { return problem }
        case .auto:
            break
        }
        return nil
    }

    /// Why Redshift wouldn't change the table's sort key in place to `new`, in a sentence; nil when it would: only a new
    /// table takes an interleaved key, a temporary table's can't change, and a compound key has at most 400 columns of
    /// types a key can have.
    public func problem(sortingBy new: RedshiftSortKey, columns: [RelationalColumnInfo], isTemporary: Bool = false) -> String? {
        if isTemporary { return "A temporary table’s sort key can’t change." }
        switch new {
        case .interleaved:
            return "Only a new table can have an interleaved sort key: the table is rebuilt with it."
        case .compound(let keys):
            if keys.isEmpty { return "A compound sort key needs at least one column." }
            if keys.count > RedshiftSortKey.maxCompoundColumns { return "A sort key has at most \(RedshiftSortKey.maxCompoundColumns) columns." }
            if Set(keys.map { ScalarName($0) }).count < keys.count { return "A sort key names each column once." }
            for key in keys {
                if let problem = Self.keyProblem(key, columns: columns, what: "sort key") { return problem }
            }
        case .auto, .none:
            break
        }
        return nil
    }

    /// Why Redshift wouldn't change a column's encoding in place to `encoding`, in a sentence; nil when it would: not in a
    /// table with an interleaved sort key, not to the encoding it has, and only to one its type takes.
    public func problem(encoding column: String, as encoding: RedshiftEncoding, columns: [RelationalColumnInfo]) -> String? {
        if case .interleaved = sortKey { return "A table with an interleaved sort key can’t change its columns’ encodings in place." }
        guard let info = columns.first(where: { ScalarName.same($0.name, column) }) else { return "The table has no column “\(column)”." }
        if let current = self.encoding(of: column), current == encoding { return "“\(column)” is already \(encoding.keyword)." }
        if !encoding.fits(info.type.name) { return "A \(info.type.name) column can’t be \(encoding.keyword)." }
        return nil
    }

    /// Why a column can't be a key: it isn't there, or its type can't be one.
    static func keyProblem(_ column: String, columns: [RelationalColumnInfo], what: String) -> String? {
        guard let info = columns.first(where: { ScalarName.same($0.name, column) }) else { return "The table has no column “\(column)”." }
        if !RedshiftDDLType(info.type.name).canBeKey { return "“\(column)” is \(info.type.name), which can’t be a \(what)." }
        return nil
    }
}

/// What DDL needs to know of a column's type, from its name as SQL writes it: its kind, and a CHAR's or VARCHAR's
/// length or a DECIMAL's precision and scale, with Redshift's defaults filled in (dg/c_Supported_data_types.html).
struct RedshiftDDLType: Hashable, Sendable {
    enum Base: Hashable, Sendable {
        case smallint, integer, bigint, decimal, real, double, boolean, char, varchar, date, time, timetz, timestamp, timestamptz
        case intervalYearToMonth, intervalDayToSecond, superType, varbyte, geometry, geography, hllsketch, other
    }

    let base: Base
    /// A CHAR's, VARCHAR's or VARBYTE's length in bytes: 1 for CHAR, 256 for VARCHAR (and TEXT) and 64,000 for VARBYTE
    /// when it names none, and MAX's 4,096 or 65,535.
    let length: Int?
    /// A DECIMAL's precision and scale: (18, 0) when it names none.
    let precision: Int?
    let scale: Int?
    /// The words of a type it doesn't know, in lower case, so two of them compare.
    let other: String

    init(_ typeName: String) {
        var text = typeName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("pg_catalog.") { text = String(text.dropFirst("pg_catalog.".count)) }
        var arguments: [String] = []
        if let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close {
            arguments = text[text.index(after: open)..<close].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            text = String(text[..<open]) + String(text[text.index(after: close)...])
        }
        let words = text.replacingOccurrences(of: "\"", with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let base: Base
        switch words {
        case "smallint", "int2": base = .smallint
        case "integer", "int", "int4": base = .integer
        case "bigint", "int8": base = .bigint
        case "decimal", "numeric": base = .decimal
        case "real", "float4": base = .real
        case "double precision", "float8", "float": base = .double
        case "boolean", "bool": base = .boolean
        case "char", "character", "nchar", "bpchar": base = .char
        case "varchar", "character varying", "nvarchar", "text": base = .varchar
        case "date": base = .date
        case "time", "time without time zone": base = .time
        case "timetz", "time with time zone": base = .timetz
        case "timestamp", "timestamp without time zone": base = .timestamp
        case "timestamptz", "timestamp with time zone": base = .timestamptz
        case "interval year to month": base = .intervalYearToMonth
        case "interval day to second": base = .intervalDayToSecond
        case "super": base = .superType
        case "varbyte", "varbinary", "binary varying": base = .varbyte
        case "geometry": base = .geometry
        case "geography": base = .geography
        case "hllsketch": base = .hllsketch
        default: base = .other
        }
        self.base = base
        other = base == .other ? words + (arguments.isEmpty ? "" : "(" + arguments.joined(separator: ",") + ")") : ""
        let first = arguments.first.flatMap { $0 == "max" ? nil : Int($0) }
        switch base {
        case .char:
            length = arguments.first == "max" ? 4096 : first ?? 1
        case .varchar:
            length = words == "text" ? 256 : arguments.first == "max" ? 65535 : first ?? 256
        case .varbyte:
            length = arguments.first == "max" ? 1_024_000 : first ?? 64000
        default:
            length = nil
        }
        if base == .decimal {
            precision = first ?? 18
            scale = arguments.count > 1 ? Int(arguments[1]) ?? 0 : 0
        } else {
            precision = nil
            scale = nil
        }
    }

    /// Whether a column of the type can be a distribution or sort key: BOOLEAN, REAL, DOUBLE PRECISION, SMALLINT,
    /// INTEGER, BIGINT, DECIMAL, DATE, TIME, TIMETZ, TIMESTAMP, TIMESTAMPTZ, CHAR and VARCHAR; a type it doesn't know is
    /// left to the server.
    var canBeKey: Bool {
        switch base {
        case .superType, .varbyte, .geometry, .geography, .hllsketch, .intervalYearToMonth, .intervalDayToSecond: false
        default: true
        }
    }

    /// Whether the change from `old` is one Redshift makes in place: a VARCHAR made longer.
    func widens(_ old: RedshiftDDLType) -> Bool {
        base == .varchar && old.base == .varchar && (length ?? 0) > (old.length ?? 0)
    }

    /// Whether an identity can number the column: INTEGER or BIGINT (dg/r_CREATE_TABLE_NEW.html, IDENTITY).
    var canBeIdentity: Bool { base == .integer || base == .bigint }
}

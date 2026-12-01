import Foundation
import PuggleDBKit

/// What a kind adds to the shared structure area (structure tabs, New Object and Properties sheets, diagrams): change
/// plans read from the server, how its changes run, the facts and settings its Storage and Options sections show,
/// statistics, index settings, its other kinds of new object and templates, script targets, and diagrams read at once.
/// A dialect that has it is found with `connection.dialect as? any RelationalStructureDialect` (`RelationalStructureKind`
/// does that); without it the area uses the dialect’s own DDL writers and reads the catalog object by object.
///
/// SQL Server’s dialect conforms in `SQLServer/Structure/`. Every member reads or writes plain data, so the shared views
/// show any kind’s the same way.
nonisolated protocol RelationalStructureDialect: Sendable {
    /// The statements that make a table’s edits: in place where the kind can, else a rebuild that keeps the rows, with
    /// what the table’s details don’t say (permissions, storage, other tables’ foreign keys) read from the server first,
    /// so whatever is dropped comes back exactly.
    func structurePlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalChangePlan

    /// The change that runs statements the kind’s way: together in a transaction, or each on its own.
    func structureChange(_ statements: [String], together: Bool, database: String) -> RelationalChange

    /// What the Storage and Options sections show about a table or view, and the settings they can change.
    func structureSettings(of table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalStructureSettings

    /// Whether the kind keeps statistics the person can see and make.
    var structureHasStatistics: Bool { get }

    /// A table’s or view’s statistics, by name.
    func structureStatistics(of table: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalStatisticInfo]

    /// One statistic with its histogram and density.
    func structureStatistic(_ name: String, of table: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalStatisticDetails

    /// The statements that make, update or drop statistics.
    func structureStatisticsStatements(_ action: RelationalStatisticsAction, on table: RelationalObjectRef) -> [String]

    /// An index’s facts (in `storage` and `options`) and settings (each choice with the statements that make it), for its
    /// Properties sheet.
    func structureIndexSettings(_ index: RelationalIndex, of table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalStructureSettings

    /// The statements that turn a trigger on or off; nil when the kind can’t.
    func structureTriggerStatements(_ trigger: String, of table: RelationalObjectRef, enable: Bool) -> [String]?

    /// The other kinds of object New Object ▸ makes with a sheet of its own (sequences, synonyms, types), by
    /// `RelationalNewObjectKind` ID.
    var structureNewObjectKinds: Set<String> { get }

    /// The statements that make a new sequence, synonym or type. Throws a sentence for what the kind can’t make.
    func structureNewObjectStatements(_ draft: RelationalNewObjectDraft) throws -> [String]

    /// A template for a new procedure, function, trigger or view (“procedure”, “function”, “trigger”, “view”), its
    /// schema and table filled in and the rest left as `<name, type, default>` parameters; nil when the kind has none.
    func structureTemplate(_ kind: String, schema: String, table: RelationalObjectRef?) -> String?

    /// The servers a script can be written for, newest first (nil: the connected server’s own), for a DDL tab’s
    /// options.
    var structureScriptTargets: [RelationalScriptTarget] { get }

    /// A database’s diagram (one schema’s, when one is given): its tables, their columns and the foreign keys between
    /// them, read at once.
    func structureDiagram(database: String, schema: String?, session: any RelationalSession) async throws -> RelationalDiagramData
}

// MARK: Storage and options

/// A fact the Storage or Options section lists about a table: “Filegroup: PRIMARY”, “History table: sales.InvoicesHistory”.
nonisolated struct RelationalStructureFact: Hashable, Sendable, Identifiable {
    /// The group it’s listed under: “Storage”, “System Versioning”, “Ledger”.
    var group: String
    var title: String
    var value: String
    /// More about it, for its tooltip.
    var help: String?

    var id: String { group + "\u{0}" + title }

    init(group: String, title: String, value: String, help: String? = nil) {
        self.group = group
        self.title = title
        self.value = value
        self.help = help
    }
}

/// A setting the Storage or Options section (or an index’s Properties sheet) can change, with the statements each
/// choice makes: lock escalation, compression, change tracking, a temporal table’s history retention.
nonisolated struct RelationalStructureSetting: Hashable, Sendable, Identifiable {
    /// Where it shows.
    enum Place: Hashable, Sendable {
        case storage
        case options
    }

    /// One value it can take, and what choosing it runs.
    struct Choice: Hashable, Sendable, Identifiable {
        var id: String
        var title: String
        var statements: [String]

        init(id: String, title: String, statements: [String] = []) {
            self.id = id
            self.title = title
            self.statements = statements
        }
    }

    var id: String
    var place: Place
    var group: String
    var title: String
    var help: String?
    /// The ID of the choice it has now.
    var current: String
    var choices: [Choice]
    /// Changing it runs its statements each on its own, outside a transaction (what the kind won’t run in one).
    var runsAlone: Bool
    /// What to know before changing it, in a sentence (“It rebuilds the table’s storage, which takes a while for big
    /// tables.”).
    var note: String?

    init(id: String, place: Place = .options, group: String, title: String, help: String? = nil, current: String, choices: [Choice],
         runsAlone: Bool = false, note: String? = nil) {
        self.id = id
        self.place = place
        self.group = group
        self.title = title
        self.help = help
        self.current = current
        self.choices = choices
        self.runsAlone = runsAlone
        self.note = note
    }

    /// The choice it has now.
    var currentChoice: Choice? { choices.first { $0.id == current } }
}

/// What a table’s Storage and Options sections show.
nonisolated struct RelationalStructureSettings: Hashable, Sendable {
    var storage: [RelationalStructureFact]
    var options: [RelationalStructureFact]
    /// The settings the two sections can change, each in its place.
    var settings: [RelationalStructureSetting]

    init(storage: [RelationalStructureFact] = [], options: [RelationalStructureFact] = [], settings: [RelationalStructureSetting] = []) {
        self.storage = storage
        self.options = options
        self.settings = settings
    }
}

// MARK: Statistics

/// A statistic on a table or view, as the structure tab lists it.
nonisolated struct RelationalStatisticInfo: Hashable, Sendable, Identifiable {
    /// Who made it.
    enum Origin: String, Hashable, Sendable {
        /// An index’s own, made and dropped with it.
        case index = "Index"
        /// Made by the server when a query needed it.
        case automatic = "Automatic"
        /// Made by someone.
        case user = "User"
    }

    var name: String
    var columns: [String]
    var origin: Origin
    /// A filtered statistic’s condition.
    var filter: String?
    /// The server doesn’t update it when the data changes.
    var noRecompute: Bool
    /// Kept per partition.
    var isIncremental: Bool
    /// When it was last updated, as the server writes it; nil when it never was.
    var lastUpdated: String?
    var rows: Int64?
    var rowsSampled: Int64?
    var steps: Int?
    /// Changes to its leading column since it was last updated.
    var modifications: Int64?

    var id: String { name }

    init(name: String, columns: [String], origin: Origin, filter: String? = nil, noRecompute: Bool = false, isIncremental: Bool = false,
         lastUpdated: String? = nil, rows: Int64? = nil, rowsSampled: Int64? = nil, steps: Int? = nil, modifications: Int64? = nil) {
        self.name = name
        self.columns = columns
        self.origin = origin
        self.filter = filter
        self.noRecompute = noRecompute
        self.isIncremental = isIncremental
        self.lastUpdated = lastUpdated
        self.rows = rows
        self.rowsSampled = rowsSampled
        self.steps = steps
        self.modifications = modifications
    }

    /// “2,310 of 5,418 rows”, when it was sampled.
    var sampledText: String? {
        guard let rows, let rowsSampled else { return nil }
        return rowsSampled == rows ? "All \(rows.formatted()) rows" : "\(rowsSampled.formatted()) of \(rows.formatted()) rows"
    }
}

/// One step of a statistic’s histogram: the values up to its high key.
nonisolated struct RelationalHistogramStep: Hashable, Sendable {
    var rangeHighKey: String?
    /// Rows with values between the previous step’s key and this one’s, and rows equal to this one’s.
    var rangeRows: Double
    var equalRows: Double
    var distinctRangeRows: Double
    var averageRangeRows: Double

    init(rangeHighKey: String?, rangeRows: Double, equalRows: Double, distinctRangeRows: Double, averageRangeRows: Double) {
        self.rangeHighKey = rangeHighKey
        self.rangeRows = rangeRows
        self.equalRows = equalRows
        self.distinctRangeRows = distinctRangeRows
        self.averageRangeRows = averageRangeRows
    }
}

/// How distinct a statistic’s leading columns are.
nonisolated struct RelationalStatisticDensity: Hashable, Sendable {
    var columns: String
    var density: Double?
    var averageLength: Double?

    init(columns: String, density: Double?, averageLength: Double?) {
        self.columns = columns
        self.density = density
        self.averageLength = averageLength
    }
}

/// A statistic with its histogram and density vector.
nonisolated struct RelationalStatisticDetails: Hashable, Sendable {
    var statistic: RelationalStatisticInfo
    var histogram: [RelationalHistogramStep]
    var density: [RelationalStatisticDensity]
    /// What couldn’t be read, in a sentence.
    var note: String?

    init(statistic: RelationalStatisticInfo, histogram: [RelationalHistogramStep] = [], density: [RelationalStatisticDensity] = [], note: String? = nil) {
        self.statistic = statistic
        self.histogram = histogram
        self.density = density
        self.note = note
    }
}

/// How statistics read the rows when they’re made or updated.
nonisolated enum RelationalStatisticsSampling: Hashable, Sendable {
    /// The server’s choice.
    case automatic
    /// Every row.
    case fullScan
    /// A percentage of the rows.
    case percent(Double)
}

/// New statistics, as the New Statistics sheet describes them.
nonisolated struct RelationalStatisticsDraft: Hashable, Sendable {
    var name: String
    var columns: [String]
    var filter: String
    var sampling: RelationalStatisticsSampling
    var noRecompute: Bool
    var isIncremental: Bool

    init(name: String = "", columns: [String] = [], filter: String = "", sampling: RelationalStatisticsSampling = .automatic, noRecompute: Bool = false,
         isIncremental: Bool = false) {
        self.name = name
        self.columns = columns
        self.filter = filter
        self.sampling = sampling
        self.noRecompute = noRecompute
        self.isIncremental = isIncremental
    }
}

/// What a statistics sheet does.
nonisolated enum RelationalStatisticsAction: Hashable, Sendable {
    case create(RelationalStatisticsDraft)
    /// Updates one statistic, or all of the table’s (nil).
    case update(String?, RelationalStatisticsSampling)
    case drop(String)
}

// MARK: New objects

/// A kind of object New Object ▸ makes: its ID (the menu item’s `representedObject`), and whether it’s made on a
/// table, in a schema, or from a template in a console.
nonisolated enum RelationalNewObjectKind {
    /// Kinds made on the selected table or view.
    static let onTable: Set<String> = ["index", "statistics", "trigger"]
    /// Kinds whose sheet comes from the kind’s structure dialect (`RelationalStructureDialect.structureNewObjectKinds`).
    static let fromDialect: Set<String> = ["sequence", "synonym", "type", "statistics"]
    /// Kinds that open a template in a console.
    static let fromTemplate: Set<String> = ["procedure", "function", "trigger"]
}

/// A new sequence.
nonisolated struct RelationalSequenceDraft: Hashable, Sendable {
    var schema: String
    var name: String
    var type: String
    var start: String
    var increment: String
    /// Empty for the type’s own limits.
    var minimum: String
    var maximum: String
    var cycles: Bool
    /// Numbers kept ready in memory: empty for the server’s choice, “0” for none.
    var cache: String

    init(schema: String, name: String = "", type: String = "bigint", start: String = "1", increment: String = "1", minimum: String = "", maximum: String = "",
         cycles: Bool = false, cache: String = "") {
        self.schema = schema
        self.name = name
        self.type = type
        self.start = start
        self.increment = increment
        self.minimum = minimum
        self.maximum = maximum
        self.cycles = cycles
        self.cache = cache
    }
}

/// A new synonym: another name for an object, maybe in another database or on another server.
nonisolated struct RelationalSynonymDraft: Hashable, Sendable {
    var schema: String
    var name: String
    /// The object it names, as one to four parts: “dbo.Orders”, “archive.dbo.Orders”.
    var target: String

    init(schema: String, name: String = "", target: String = "") {
        self.schema = schema
        self.name = name
        self.target = target
    }
}

/// A new alias type: a base type with a name of its own.
nonisolated struct RelationalTypeDraft: Hashable, Sendable {
    var schema: String
    var name: String
    var baseType: String
    var isNullable: Bool

    init(schema: String, name: String = "", baseType: String = "nvarchar(50)", isNullable: Bool = true) {
        self.schema = schema
        self.name = name
        self.baseType = baseType
        self.isNullable = isNullable
    }
}

/// A new object a kind’s structure dialect writes the statements for.
nonisolated enum RelationalNewObjectDraft: Hashable, Sendable {
    case sequence(RelationalSequenceDraft)
    case synonym(RelationalSynonymDraft)
    case type(RelationalTypeDraft)
}

/// A server a script can be written for: a version (nil for the connected server’s own) and its name.
nonisolated struct RelationalScriptTarget: Hashable, Sendable, Identifiable {
    var version: Int?
    var title: String

    var id: String { version.map(String.init) ?? "server" }

    init(version: Int?, title: String) {
        self.version = version
        self.title = title
    }
}

// MARK: Diagrams

/// What an entity-relationship diagram draws: tables with their columns, and the foreign keys between them.
nonisolated struct RelationalDiagramData: Hashable, Sendable {
    /// A column as the diagram shows it.
    struct Column: Hashable, Sendable, Identifiable {
        var name: String
        var typeName: String
        var isNullable: Bool
        var isPrimaryKey: Bool
        var isForeignKey: Bool
        var isIdentity: Bool
        var isComputed: Bool

        var id: String { name }

        init(name: String, typeName: String, isNullable: Bool = true, isPrimaryKey: Bool = false, isForeignKey: Bool = false, isIdentity: Bool = false,
             isComputed: Bool = false) {
            self.name = name
            self.typeName = typeName
            self.isNullable = isNullable
            self.isPrimaryKey = isPrimaryKey
            self.isForeignKey = isForeignKey
            self.isIdentity = isIdentity
            self.isComputed = isComputed
        }
    }

    /// A table as the diagram shows it.
    struct Table: Hashable, Sendable, Identifiable {
        var ref: RelationalObjectRef
        /// Short words for what kind of table it is: “System-Versioned”, “Ledger”, “Node”.
        var badges: [String]
        var columns: [Column]
        /// The server’s row estimate; -1 when it has none.
        var estimatedRows: Int64
        var comment: String?
        /// Shown only because a table in the diagram’s scope has a foreign key to or from it.
        var isNeighbor: Bool

        var id: RelationalObjectRef { ref }

        init(ref: RelationalObjectRef, badges: [String] = [], columns: [Column] = [], estimatedRows: Int64 = -1, comment: String? = nil,
             isNeighbor: Bool = false) {
            self.ref = ref
            self.badges = badges
            self.columns = columns
            self.estimatedRows = estimatedRows
            self.comment = comment
            self.isNeighbor = isNeighbor
        }
    }

    /// A foreign key, drawn from the referencing table to the referenced one.
    struct Relationship: Hashable, Sendable, Identifiable {
        var name: String
        var from: RelationalObjectRef
        var fromColumns: [String]
        var to: RelationalObjectRef
        var toColumns: [String]
        /// Many referencing rows can point at one referenced row (else at most one: a one-to-one key).
        var fromIsMany: Bool
        /// The referencing columns may be NULL, so a row may point at nothing.
        var toIsOptional: Bool
        /// Checked on writes (drawn solid); a disabled key is drawn dashed.
        var isEnforced: Bool
        var onDelete: RelationalConstraint.Action

        var id: String { from.schema + "\u{0}" + from.name + "\u{0}" + name }

        init(name: String, from: RelationalObjectRef, fromColumns: [String], to: RelationalObjectRef, toColumns: [String], fromIsMany: Bool = true,
             toIsOptional: Bool = false, isEnforced: Bool = true, onDelete: RelationalConstraint.Action = .noAction) {
            self.name = name
            self.from = from
            self.fromColumns = fromColumns
            self.to = to
            self.toColumns = toColumns
            self.fromIsMany = fromIsMany
            self.toIsOptional = toIsOptional
            self.isEnforced = isEnforced
            self.onDelete = onDelete
        }
    }

    var database: String
    /// The schema it shows; nil for every schema.
    var schema: String?
    var tables: [Table]
    var relationships: [Relationship]

    init(database: String, schema: String? = nil, tables: [Table] = [], relationships: [Relationship] = []) {
        self.database = database
        self.schema = schema
        self.tables = tables
        self.relationships = relationships
    }

    /// The diagram of tables’ details, for a kind without a diagram reader of its own (and the sample server): their
    /// columns, and each foreign key whose two tables are both drawn.
    static func from(_ details: [RelationalTableDetails], database: String, schema: String?) -> RelationalDiagramData {
        let drawn = Set(details.map(\.object.ref))
        var tables: [Table] = []
        var relationships: [Relationship] = []
        for table in details {
            let foreignColumns = Set(table.constraints.filter { $0.kind == .foreignKey }.flatMap(\.columns))
            let columns = table.columns.sorted { $0.position < $1.position }.map { column in
                Column(name: column.name, typeName: column.type.name, isNullable: column.isNullable, isPrimaryKey: column.isPrimaryKey,
                       isForeignKey: foreignColumns.contains(column.name) || column.references != nil, isIdentity: column.identity != .none,
                       isComputed: column.computedExpression != nil)
            }
            tables.append(Table(ref: table.object.ref, badges: badges(of: table.object.traits), columns: columns, estimatedRows: table.object.estimatedRows,
                                comment: table.object.comment))
            let notNull = Set(table.columns.filter { !$0.isNullable }.map(\.name))
            let uniqueSets = table.constraints.filter { $0.kind == .primaryKey || $0.kind == .unique }.map { Set($0.columns) }
                + table.indexes.filter { $0.isUnique && $0.predicate == nil }.map { Set($0.keys.map(\.column)) }
            for key in table.constraints where key.kind == .foreignKey {
                guard let target = key.foreignKey, drawn.contains(target.table) else { continue }
                relationships.append(Relationship(name: key.name, from: table.object.ref, fromColumns: key.columns, to: target.table, toColumns: target.columns,
                                                  fromIsMany: !uniqueSets.contains(Set(key.columns)),
                                                  toIsOptional: !key.columns.allSatisfy(notNull.contains), isEnforced: key.isEnabled,
                                                  onDelete: key.onDelete ?? .noAction))
            }
        }
        return RelationalDiagramData(database: database, schema: schema, tables: tables.sorted { $0.ref.displayName < $1.ref.displayName },
                                     relationships: relationships)
    }

    /// The words a diagram puts on a table of these traits.
    static func badges(of traits: RelationalObjectTraits) -> [String] {
        var badges: [String] = []
        if traits.contains(.temporal) { badges.append("System-Versioned") }
        if traits.contains(.historyTable) { badges.append("History") }
        if traits.contains(.ledger) { badges.append("Ledger") }
        if traits.contains(.graphNode) { badges.append("Node") }
        if traits.contains(.graphEdge) { badges.append("Edge") }
        if traits.contains(.memoryOptimized) { badges.append("Memory-Optimized") }
        if traits.contains(.fileTable) { badges.append("FileTable") }
        if traits.contains(.external) { badges.append("External") }
        if traits.contains(.partitioned) { badges.append("Partitioned") }
        return badges
    }
}

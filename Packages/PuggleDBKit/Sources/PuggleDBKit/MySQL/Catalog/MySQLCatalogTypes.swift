import Foundation

// MARK: Tables

/// A table’s options as MySQL keeps them: its engine, row format, default character set and collation, comment, the
/// next AUTO_INCREMENT value, and the storage options `CREATE TABLE` takes. Nil means the server’s default.
public struct MySQLTableOptions: Hashable, Sendable, Codable {
    /// "InnoDB", "MyISAM", "MEMORY"…
    public var engine: String?
    /// "DYNAMIC", "COMPACT", "COMPRESSED", "REDUNDANT", as `ROW_FORMAT=` takes it.
    public var rowFormat: String?
    /// The table’s default character set: "utf8mb4".
    public var characterSet: String?
    /// The table’s default collation: "utf8mb4_0900_ai_ci".
    public var collation: String?
    /// The table’s comment; empty for none.
    public var comment: String
    /// The value the next row’s AUTO_INCREMENT column gets.
    public var autoIncrement: UInt64?
    /// `KEY_BLOCK_SIZE` (compressed InnoDB tables), in KB.
    public var keyBlockSize: Int?
    /// `STATS_PERSISTENT`, `STATS_AUTO_RECALC` and `STATS_SAMPLE_PAGES` as written: "0", "1", "DEFAULT", a number.
    public var statsPersistent: String?
    public var statsAutoRecalc: String?
    public var statsSamplePages: String?
    /// `COMPRESSION` (page compression): "zlib", "lz4", "None".
    public var compression: String?
    /// `ENCRYPTION`: "Y" or "N".
    public var encryption: String?
    /// The tablespace it’s in, when it isn’t its own file.
    public var tablespace: String?
    /// The other options `CREATE TABLE` was given (`MAX_ROWS`, `PACK_KEYS`, `CHECKSUM`…), by their upper-case names.
    public var otherOptions: [String: String]

    public init(engine: String? = nil, rowFormat: String? = nil, characterSet: String? = nil, collation: String? = nil, comment: String = "",
                autoIncrement: UInt64? = nil, keyBlockSize: Int? = nil, statsPersistent: String? = nil, statsAutoRecalc: String? = nil,
                statsSamplePages: String? = nil, compression: String? = nil, encryption: String? = nil, tablespace: String? = nil,
                otherOptions: [String: String] = [:]) {
        self.engine = engine
        self.rowFormat = rowFormat
        self.characterSet = characterSet
        self.collation = collation
        self.comment = comment
        self.autoIncrement = autoIncrement
        self.keyBlockSize = keyBlockSize
        self.statsPersistent = statsPersistent
        self.statsAutoRecalc = statsAutoRecalc
        self.statsSamplePages = statsSamplePages
        self.compression = compression
        self.encryption = encryption
        self.tablespace = tablespace
        self.otherOptions = otherOptions
    }

    /// Whether the engine is InnoDB (or unknown, which on MySQL 8 means InnoDB): the only engine whose changes can be
    /// instant or in place without blocking writes.
    public var isInnoDB: Bool { engine.map { $0.caseInsensitiveCompare("InnoDB") == .orderedSame } ?? true }
}

/// What MySQL adds about a column to `RelationalColumnInfo`.
///
/// The shared column info carries MySQL’s facts this way: AUTO_INCREMENT is identity `.byDefault`, INVISIBLE is
/// `isHidden`, generated columns are `computedExpression` (STORED is `isPersisted`), a spatial column’s SRID is part of
/// its type’s name ("point SRID 4326"), and `ON UPDATE` follows the default in `defaultExpression`
/// ("CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP"), so a column’s whole definition travels with the shared types.
public struct MySQLColumnFacts: Hashable, Sendable, Codable {
    /// How a generated column’s values are kept.
    public enum Generation: String, Hashable, Sendable, Codable {
        /// Worked out when read.
        case virtual = "VIRTUAL"
        /// Written with the row.
        case stored = "STORED"
    }

    /// Which end of a MariaDB system-versioned row’s life a period column holds (`GENERATED ALWAYS AS ROW START`).
    public enum SystemTime: String, Hashable, Sendable, Codable {
        case rowStart = "ROW START"
        case rowEnd = "ROW END"
    }

    public var name: String
    /// `DATA_TYPE`: "varchar", "int", "enum".
    public var dataType: String
    /// `COLUMN_TYPE`: "varchar(40)", "int unsigned", "enum('a','b')".
    public var columnType: String
    /// The column’s character set, for character columns: "utf8mb4".
    public var characterSet: String?
    public var isUnsigned: Bool
    public var isZerofill: Bool
    public var isAutoIncrement: Bool
    /// Left out of `SELECT *` (8.0.23).
    public var isInvisible: Bool
    /// How a generated column is kept; nil for a stored one.
    public var generation: Generation?
    /// The default as `information_schema` keeps it (an expression’s escaping taken off); nil without one.
    public var defaultValue: String?
    /// The default is an expression (`DEFAULT (…)` or `CURRENT_TIMESTAMP`) rather than a literal.
    public var hasExpressionDefault: Bool
    /// What `ON UPDATE` sets the column to: "CURRENT_TIMESTAMP(3)"; nil without it.
    public var onUpdate: String?
    /// A spatial column’s spatial reference system.
    public var srid: UInt32?
    /// `COLUMN_KEY`: "PRI", "UNI", "MUL" or "".
    public var key: String
    /// `EXTRA` as MySQL writes it: "auto_increment", "DEFAULT_GENERATED on update CURRENT_TIMESTAMP".
    public var extra: String
    /// A MariaDB system-versioned table’s period column: when each row version began or ended. The server writes it;
    /// nil for other columns.
    public var systemTime: SystemTime?

    public init(name: String, dataType: String, columnType: String, characterSet: String? = nil, isUnsigned: Bool = false, isZerofill: Bool = false,
                isAutoIncrement: Bool = false, isInvisible: Bool = false, generation: Generation? = nil, defaultValue: String? = nil,
                hasExpressionDefault: Bool = false, onUpdate: String? = nil, srid: UInt32? = nil, key: String = "", extra: String = "",
                systemTime: SystemTime? = nil) {
        self.name = name
        self.dataType = dataType
        self.columnType = columnType
        self.characterSet = characterSet
        self.isUnsigned = isUnsigned
        self.isZerofill = isZerofill
        self.isAutoIncrement = isAutoIncrement
        self.isInvisible = isInvisible
        self.generation = generation
        self.defaultValue = defaultValue
        self.hasExpressionDefault = hasExpressionDefault
        self.onUpdate = onUpdate
        self.srid = srid
        self.key = key
        self.extra = extra
        self.systemTime = systemTime
    }
}

/// What MySQL adds about an index to `RelationalIndex`: its kind, visibility and each part’s prefix length or
/// expression.
///
/// In the shared index, a part with a prefix is an expression key written as MySQL writes it (`` `body`(100) ``), and an
/// expression part is an expression key without its parentheses (``lower(`email`)``), so copies and edits keep them.
public struct MySQLIndexFacts: Hashable, Sendable, Codable {
    /// One part of the index.
    public struct Part: Hashable, Sendable, Codable {
        /// The column; nil for an expression.
        public var column: String?
        /// The expression of a functional part (8.0.13), as MySQL writes it.
        public var expression: String?
        /// How many leading characters (or bytes) of the column the index holds; nil for all of it.
        public var prefixLength: Int?
        public var isDescending: Bool
        /// The server’s estimate of distinct values up to this part.
        public var cardinality: Int64?

        public init(column: String? = nil, expression: String? = nil, prefixLength: Int? = nil, isDescending: Bool = false, cardinality: Int64? = nil) {
            self.column = column
            self.expression = expression
            self.prefixLength = prefixLength
            self.isDescending = isDescending
            self.cardinality = cardinality
        }
    }

    public var name: String
    /// "BTREE", "FULLTEXT", "SPATIAL" or "HASH".
    public var type: String
    public var isUnique: Bool
    /// The optimizer uses it; an INVISIBLE index is kept up to date but not used (8.0).
    public var isVisible: Bool
    public var parts: [Part]
    public var comment: String?

    public init(name: String, type: String = "BTREE", isUnique: Bool = false, isVisible: Bool = true, parts: [Part] = [], comment: String? = nil) {
        self.name = name
        self.type = type
        self.isUnique = isUnique
        self.isVisible = isVisible
        self.parts = parts
        self.comment = comment
    }

    public var isPrimary: Bool { name == "PRIMARY" }
    public var isFullText: Bool { type.caseInsensitiveCompare("FULLTEXT") == .orderedSame }
    public var isSpatial: Bool { type.caseInsensitiveCompare("SPATIAL") == .orderedSame }
}

/// One partition of a partitioned table, with its subpartitions.
public struct MySQLPartition: Hashable, Sendable, Codable, Identifiable {
    public var name: String
    /// Its place, from 1.
    public var position: Int
    /// What it holds: "2020" (VALUES LESS THAN), "MAXVALUE", "1,2,3" (VALUES IN); nil for HASH and KEY.
    public var description: String?
    public var estimatedRows: Int64?
    public var dataLength: Int64?
    public var indexLength: Int64?
    public var comment: String?
    public var subpartitions: [MySQLPartition]

    public var id: String { name }

    public init(name: String, position: Int, description: String? = nil, estimatedRows: Int64? = nil, dataLength: Int64? = nil, indexLength: Int64? = nil,
                comment: String? = nil, subpartitions: [MySQLPartition] = []) {
        self.name = name
        self.position = position
        self.description = description
        self.estimatedRows = estimatedRows
        self.dataLength = dataLength
        self.indexLength = indexLength
        self.comment = comment
        self.subpartitions = subpartitions
    }
}

/// How a table is partitioned.
public struct MySQLPartitioning: Hashable, Sendable, Codable {
    /// "RANGE", "LIST", "HASH", "KEY", "LINEAR HASH", "LINEAR KEY", "RANGE COLUMNS", "LIST COLUMNS".
    public var method: String
    /// What rows are partitioned by: "`yr`", "year(`made`)".
    public var expression: String
    public var subpartitionMethod: String?
    public var subpartitionExpression: String?
    public var partitions: [MySQLPartition]
    /// The `PARTITION BY` clause as `SHOW CREATE TABLE` writes it (without its version comment); empty when unknown.
    public var clause: String

    public init(method: String, expression: String, subpartitionMethod: String? = nil, subpartitionExpression: String? = nil,
                partitions: [MySQLPartition] = [], clause: String = "") {
        self.method = method
        self.expression = expression
        self.subpartitionMethod = subpartitionMethod
        self.subpartitionExpression = subpartitionExpression
        self.partitions = partitions
        self.clause = clause
    }

    /// "RANGE (`yr`)", "HASH (`id`) · 4 partitions".
    public var summary: String {
        let main = method + " (" + expression + ")"
        guard let subpartitionMethod else { return main }
        return main + " SUBPARTITION BY " + subpartitionMethod + " (" + (subpartitionExpression ?? "") + ")"
    }
}

/// A view’s facts: how it’s run, whose rights it runs with, and its query.
public struct MySQLViewInfo: Hashable, Sendable, Codable {
    /// "UNDEFINED", "MERGE" or "TEMPTABLE".
    public var algorithm: String
    /// The account it runs as with `SQL SECURITY DEFINER`: "admin@%".
    public var definer: String
    /// "DEFINER" or "INVOKER".
    public var securityType: String
    /// "NONE", "LOCAL" or "CASCADED".
    public var checkOption: String
    /// Rows can be changed through it.
    public var isUpdatable: Bool
    /// Its SELECT as `SHOW CREATE VIEW` writes it, names in its own database unqualified.
    public var query: String

    public init(algorithm: String = "UNDEFINED", definer: String = "", securityType: String = "DEFINER", checkOption: String = "NONE", isUpdatable: Bool = true,
                query: String = "") {
        self.algorithm = algorithm
        self.definer = definer
        self.securityType = securityType
        self.checkOption = checkOption
        self.isUpdatable = isUpdatable
        self.query = query
    }
}

/// A trigger on a table.
public struct MySQLTriggerInfo: Hashable, Sendable, Codable, Identifiable {
    public var database: String
    public var name: String
    /// The table it fires on.
    public var table: String
    /// "BEFORE" or "AFTER".
    public var timing: String
    /// "INSERT", "UPDATE" or "DELETE".
    public var event: String
    /// Its place among the table’s triggers for the same timing and event, from 1 (`FOLLOWS`/`PRECEDES`).
    public var order: Int
    /// What it runs, as written.
    public var body: String
    /// "admin@%".
    public var definer: String
    /// The `sql_mode` it was made under, which it runs with.
    public var sqlMode: String
    public var created: String?

    public var id: String { name }

    public init(database: String, name: String, table: String, timing: String, event: String, order: Int = 1, body: String = "", definer: String = "",
                sqlMode: String = "", created: String? = nil) {
        self.database = database
        self.name = name
        self.table = table
        self.timing = timing
        self.event = event
        self.order = order
        self.body = body
        self.definer = definer
        self.sqlMode = sqlMode
        self.created = created
    }

    /// The table it fires on.
    public var tableRef: RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: table) }
}

/// Everything about one table or view at once: the shared details, and what MySQL adds (options, each column’s and
/// index’s facts, partitions, the view’s facts, triggers, sizes and `SHOW CREATE`’s text).
public struct MySQLTableDetails: Hashable, Sendable {
    /// The most instant column changes an InnoDB table takes before it must be rebuilt (8.0.29).
    public static let maximumRowVersions = 64

    public var details: RelationalTableDetails
    public var options: MySQLTableOptions
    public var columnFacts: [MySQLColumnFacts]
    public var indexFacts: [MySQLIndexFacts]
    public var partitioning: MySQLPartitioning?
    /// A view’s facts; nil for a table.
    public var view: MySQLViewInfo?
    public var triggers: [MySQLTriggerInfo]
    /// `SHOW CREATE TABLE` (or `SHOW CREATE VIEW`) as the server wrote it; empty when the account may not see it.
    public var createStatement: String
    /// The server’s statistics: row estimate, sizes in bytes, and when the table was made and last written.
    public var estimatedRows: Int64?
    public var averageRowLength: Int64?
    public var dataLength: Int64?
    public var indexLength: Int64?
    public var dataFree: Int64?
    public var createTime: String?
    public var updateTime: String?
    /// The instant column changes made since the table was last rebuilt (8.0.29; `INNODB_TABLES.TOTAL_ROW_VERSIONS`);
    /// nil when unknown.
    public var rowVersions: Int?
    /// How a MariaDB system-versioned table keeps its history; nil for other tables.
    public var systemVersioning: MySQLSystemVersioning?
    /// A MariaDB sequence’s settings, for a sequence’s details (which have no columns); nil for tables and views.
    public var sequence: MySQLSequenceInfo?

    public init(details: RelationalTableDetails, options: MySQLTableOptions = MySQLTableOptions(), columnFacts: [MySQLColumnFacts] = [],
                indexFacts: [MySQLIndexFacts] = [], partitioning: MySQLPartitioning? = nil, view: MySQLViewInfo? = nil, triggers: [MySQLTriggerInfo] = [],
                createStatement: String = "", estimatedRows: Int64? = nil, averageRowLength: Int64? = nil, dataLength: Int64? = nil, indexLength: Int64? = nil,
                dataFree: Int64? = nil, createTime: String? = nil, updateTime: String? = nil, rowVersions: Int? = nil,
                systemVersioning: MySQLSystemVersioning? = nil, sequence: MySQLSequenceInfo? = nil) {
        self.details = details
        self.options = options
        self.columnFacts = columnFacts
        self.indexFacts = indexFacts
        self.partitioning = partitioning
        self.view = view
        self.triggers = triggers
        self.createStatement = createStatement
        self.estimatedRows = estimatedRows
        self.averageRowLength = averageRowLength
        self.dataLength = dataLength
        self.indexLength = indexLength
        self.dataFree = dataFree
        self.createTime = createTime
        self.updateTime = updateTime
        self.rowVersions = rowVersions
        self.systemVersioning = systemVersioning
        self.sequence = sequence
    }

    /// A column’s facts, by name (MySQL compares column names ignoring case).
    public func facts(of column: String) -> MySQLColumnFacts? {
        columnFacts.first { MySQLQuoting.isSameName($0.name, column) }
    }

    /// An index’s facts, by name.
    public func facts(ofIndex name: String) -> MySQLIndexFacts? {
        indexFacts.first { MySQLQuoting.isSameName($0.name, name) }
    }

    /// The table has a FULLTEXT index, which keeps column changes from being instant and rebuilds from running in place.
    public var hasFullTextIndex: Bool { indexFacts.contains(where: \.isFullText) }

    /// The columns that identify a row for editing: the primary key’s, else a unique key’s on NOT NULL columns; empty
    /// when there’s neither.
    public var rowIdentity: [String] { details.rowIdentity }

    /// Why rows can’t be changed or deleted one at a time, in a sentence; nil when the table has a row identity (or is
    /// a view that isn’t updatable, which says so itself).
    public var rowIdentityProblem: String? {
        guard rowIdentity.isEmpty else { return nil }
        if let view, !view.isUpdatable { return "This view can’t be updated, so its rows can’t be changed here." }
        return "This table has no primary key and no unique key on columns that can’t be NULL, so PuggleDB finds a row by all of its values and changes or deletes one row at a time: of two identical rows, only one changes. Add a primary key to tell its rows apart."
    }
}

// MARK: Routines and events

/// A parameter of a procedure or function, or a function’s return value (position 0).
public struct MySQLRoutineParameter: Hashable, Sendable, Codable, Identifiable {
    /// Its place, from 1; 0 for a function’s return value.
    public var position: Int
    /// "IN", "OUT" or "INOUT"; nil for a return value.
    public var mode: String?
    /// Its name; nil for a return value.
    public var name: String?
    /// Its type as MySQL writes it: "int", "varchar(20)", "decimal(10,2) unsigned".
    public var type: String

    public var id: Int { position }

    public init(position: Int, mode: String? = nil, name: String? = nil, type: String) {
        self.position = position
        self.mode = mode
        self.name = name
        self.type = type
    }

    /// The return value of a function.
    public var isReturnValue: Bool { position == 0 }

    /// Its value comes back after a CALL (OUT or INOUT).
    public var isOutput: Bool { mode == "OUT" || mode == "INOUT" }
}

/// A procedure or function with what MySQL keeps about it.
public struct MySQLRoutineInfo: Hashable, Sendable, Codable, Identifiable {
    public var routine: RelationalRoutine
    /// Its parameters in order, without a function’s return value.
    public var parameters: [MySQLRoutineParameter]
    /// What a function returns; nil for a procedure.
    public var returns: String?
    /// "admin@%".
    public var definer: String
    /// "DEFINER" or "INVOKER".
    public var securityType: String
    /// "CONTAINS SQL", "NO SQL", "READS SQL DATA" or "MODIFIES SQL DATA".
    public var dataAccess: String
    public var isDeterministic: Bool
    /// The `sql_mode` it was made under, which it runs with.
    public var sqlMode: String
    public var created: String?
    public var lastAltered: String?

    public var id: String { routine.id }

    public init(routine: RelationalRoutine, parameters: [MySQLRoutineParameter] = [], returns: String? = nil, definer: String = "",
                securityType: String = "DEFINER", dataAccess: String = "CONTAINS SQL", isDeterministic: Bool = false, sqlMode: String = "",
                created: String? = nil, lastAltered: String? = nil) {
        self.routine = routine
        self.parameters = parameters
        self.returns = returns
        self.definer = definer
        self.securityType = securityType
        self.dataAccess = dataAccess
        self.isDeterministic = isDeterministic
        self.sqlMode = sqlMode
        self.created = created
        self.lastAltered = lastAltered
    }
}

/// When an event runs.
public enum MySQLEventSchedule: Hashable, Sendable, Codable {
    /// Once, at a moment (`AT '2030-01-01 00:00:00'`).
    case at(String)
    /// Again and again (`EVERY 1 DAY`), between optional moments.
    case every(value: String, field: String, starts: String?, ends: String?)

    /// The schedule as `ON SCHEDULE` takes it: "EVERY 1 DAY STARTS '2030-01-01 00:00:00'".
    public var clause: String {
        switch self {
        case .at(let moment): return "AT " + MySQLCatalogText.scriptLiteral(moment)
        case .every(let value, let field, let starts, let ends):
            var text = "EVERY " + value + " " + field
            if let starts { text += " STARTS " + MySQLCatalogText.scriptLiteral(starts) }
            if let ends { text += " ENDS " + MySQLCatalogText.scriptLiteral(ends) }
            return text
        }
    }

    /// The schedule in words: “Every 1 day”, “Once at 2030-01-01 00:00:00”.
    public var summary: String {
        switch self {
        case .at(let moment): return "Once at " + moment
        case .every(let value, let field, _, _):
            let unit = field.replacingOccurrences(of: "_", with: " ").lowercased()
            return "Every " + value + " " + unit
        }
    }
}

/// A scheduled event (MySQL’s event scheduler). The explorer names one as `.other(kind: "event", database:, schema: nil,
/// name:, parent: nil)`.
public struct MySQLEventInfo: Hashable, Sendable, Codable, Identifiable {
    public var database: String
    public var name: String
    /// "admin@%".
    public var definer: String
    /// The time zone its schedule is in: "SYSTEM", "+00:00".
    public var timeZone: String
    public var schedule: MySQLEventSchedule
    /// "ENABLED", "DISABLED", or "REPLICA_SIDE_DISABLED" ("SLAVESIDE_DISABLED" before 8.4).
    public var status: String
    /// It stays after its last run (`ON COMPLETION PRESERVE`).
    public var preservesOnCompletion: Bool
    public var comment: String?
    /// What it runs, as written.
    public var body: String
    public var lastExecuted: String?
    /// The `sql_mode` it was made under, which it runs with.
    public var sqlMode: String

    public var id: String { name }

    public init(database: String, name: String, definer: String = "", timeZone: String = "SYSTEM", schedule: MySQLEventSchedule,
                status: String = "ENABLED", preservesOnCompletion: Bool = false, comment: String? = nil, body: String = "", lastExecuted: String? = nil,
                sqlMode: String = "") {
        self.database = database
        self.name = name
        self.definer = definer
        self.timeZone = timeZone
        self.schedule = schedule
        self.status = status
        self.preservesOnCompletion = preservesOnCompletion
        self.comment = comment
        self.body = body
        self.lastExecuted = lastExecuted
        self.sqlMode = sqlMode
    }

    /// It runs when its schedule says.
    public var isEnabled: Bool { status == "ENABLED" }

    /// What the explorer and scripts name it as.
    public var target: RelationalDefinitionTarget {
        .other(kind: MySQLExplorerKind.event.rawValue, database: database, schema: nil, name: name, parent: nil)
    }
}

// MARK: Databases

/// A database (what MySQL also calls a schema) with its defaults.
public struct MySQLDatabaseInfo: Hashable, Sendable, Codable, Identifiable {
    public var name: String
    /// Its default character set: "utf8mb4".
    public var characterSet: String
    /// Its default collation: "utf8mb4_0900_ai_ci".
    public var collation: String
    /// `DEFAULT ENCRYPTION` (8.0.16): "Y" or "N"; nil when the server doesn’t say.
    public var encryption: String?
    /// The system’s own: `mysql`, `information_schema`, `performance_schema`, `sys`.
    public var isSystem: Bool

    public var id: String { name }

    public init(name: String, characterSet: String = "utf8mb4", collation: String = "utf8mb4_0900_ai_ci", encryption: String? = nil, isSystem: Bool = false) {
        self.name = name
        self.characterSet = characterSet
        self.collation = collation
        self.encryption = encryption
        self.isSystem = isSystem
    }

    /// The databases MySQL itself keeps, hidden unless the profile shows system databases.
    public static let systemNames: Set<String> = ["mysql", "information_schema", "performance_schema", "sys"]

    /// Whether a database is the system’s own.
    public static func isSystemDatabase(_ name: String) -> Bool {
        systemNames.contains(name.lowercased())
    }
}

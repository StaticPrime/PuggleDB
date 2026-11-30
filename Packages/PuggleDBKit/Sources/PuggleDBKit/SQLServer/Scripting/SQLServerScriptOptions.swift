import Foundation

// MARK: Targets

/// The server a script is written for: an installed SQL Server of a major version, or Azure SQL Database. Scripts leave
/// out what the target can’t run: `CREATE OR ALTER` before SQL Server 2017, `DROP … IF EXISTS` before 2016, options
/// newer than the target, and on Azure SQL Database `USE`, filegroups and FILESTREAM.
///
/// It travels in `RelationalScriptOptions.targetVersion` as its major version: 13 for SQL Server 2016 up to 17 for
/// SQL Server 2025, and 12 for Azure SQL Database, which reports version 12.
public struct SQLServerScriptTarget: Hashable, Sendable, Codable {
    /// The major version: 13 (SQL Server 2016) to 17 (SQL Server 2025), or 12 for Azure SQL Database.
    public var majorVersion: Int

    /// The target of a major version (12 for Azure SQL Database).
    public init(majorVersion: Int) {
        self.majorVersion = majorVersion
    }

    /// The target for scripts read from `server` when no other is chosen: the server itself. Azure SQL Database stays
    /// Azure SQL Database; a Managed Instance runs what the newest SQL Server runs.
    public init(server: SQLServerServerInfo?) {
        guard let server else {
            majorVersion = Self.newest.majorVersion
            return
        }
        if server.isAzureSQLDatabase {
            majorVersion = Self.azureSQLDatabase.majorVersion
        } else if server.engineEdition.isCloud || server.majorVersion <= 0 {
            majorVersion = Self.newest.majorVersion
        } else {
            majorVersion = server.majorVersion
        }
    }

    /// The target the options name (`targetVersion`), else the server’s own.
    public init(options: RelationalScriptOptions, server: SQLServerServerInfo?) {
        if let version = options.targetVersion {
            self.init(majorVersion: version)
        } else {
            self.init(server: server)
        }
    }

    /// Azure SQL Database, which reports version 12.
    public static let azureSQLDatabase = SQLServerScriptTarget(majorVersion: 12)
    /// SQL Server 2016 to 2025, by their major versions.
    public static let sqlServer2016 = SQLServerScriptTarget(majorVersion: 13)
    public static let sqlServer2017 = SQLServerScriptTarget(majorVersion: 14)
    public static let sqlServer2019 = SQLServerScriptTarget(majorVersion: 15)
    public static let sqlServer2022 = SQLServerScriptTarget(majorVersion: 16)
    public static let sqlServer2025 = SQLServerScriptTarget(majorVersion: 17)
    /// The newest SQL Server PuggleDB knows.
    public static let newest = sqlServer2025

    /// The targets a script options sheet offers, newest first, Azure SQL Database last.
    public static let choices: [SQLServerScriptTarget] = [.sqlServer2025, .sqlServer2022, .sqlServer2019, .sqlServer2017, .sqlServer2016, .azureSQLDatabase]

    /// "SQL Server 2022", "Azure SQL Database".
    public var displayName: String {
        isAzureSQLDatabase ? "Azure SQL Database" : SQLServerServerInfo.productName(majorVersion)
    }

    /// Azure SQL Database: one database per connection, so no `USE`, no filegroups, no FILESTREAM and no CLR.
    public var isAzureSQLDatabase: Bool { majorVersion == 12 }

    /// `CREATE OR ALTER`. SQL Server 2016 has it only from SP1, so a 2016 target gets the older pattern.
    var hasCreateOrAlter: Bool { isAzureSQLDatabase || majorVersion >= 14 }
    /// `DROP … IF EXISTS`.
    var hasDropIfExists: Bool { isAzureSQLDatabase || majorVersion >= 13 }
    /// `OPTIMIZE_FOR_SEQUENTIAL_KEY`.
    var hasSequentialKey: Bool { isAzureSQLDatabase || majorVersion >= 15 }
    /// `XML_COMPRESSION`, ledger tables and ordered columnstore indexes.
    var hasSQLServer2022Features: Bool { isAzureSQLDatabase || majorVersion >= 16 }
    /// A temporal table’s history retention.
    var hasHistoryRetention: Bool { isAzureSQLDatabase || majorVersion >= 14 }
    /// `USE`, filegroups, partition schemes on filegroups other than PRIMARY, FILESTREAM and assemblies.
    var hasFilegroups: Bool { !isAzureSQLDatabase }
}

// MARK: Presets

/// Ready-made choices for Generate Scripts, applied over the person’s other options (the target version among them).
public enum SQLServerScriptPreset: String, Hashable, Sendable, Codable, CaseIterable {
    /// Definitions only.
    case schemaOnly
    /// Definitions, then every table’s rows.
    case schemaAndData
    /// Rows only, as INSERTs.
    case dataOnly
    /// Definitions that run again over what’s already there: `CREATE OR ALTER`, `IF NOT EXISTS` and
    /// `DROP … IF EXISTS`.
    case rerunnable

    /// What the options sheet calls it.
    public var displayName: String {
        switch self {
        case .schemaOnly: "Schema Only"
        case .schemaAndData: "Schema and Data"
        case .dataOnly: "Data Only"
        case .rerunnable: "Re-runnable"
        }
    }

    /// The options with the preset’s choices made.
    public func applied(to options: RelationalScriptOptions) -> RelationalScriptOptions {
        var options = options
        switch self {
        case .schemaOnly:
            options.data = .none
            options.checkExistence = false
        case .schemaAndData:
            options.data = .schemaAndData
        case .dataOnly:
            options.data = .dataOnly
        case .rerunnable:
            options.data = .none
            options.checkExistence = true
        }
        return options
    }

    /// The preset the options match, if any.
    public init?(options: RelationalScriptOptions) {
        switch options.data {
        case .dataOnly: self = .dataOnly
        case .schemaAndData: self = .schemaAndData
        case .none: self = options.checkExistence ? .rerunnable : .schemaOnly
        }
    }
}

// MARK: Target kinds

/// The words SQL Server’s scripting takes in `RelationalDefinitionTarget.other(kind:…)`, for objects the shared targets
/// don’t name. Reading a kind ignores case, spaces, hyphens and underscores, and takes common other names
/// ("database role", "UDDT", "table type", "foreign key"…).
public enum SQLServerScriptTargetKind: String, Hashable, Sendable, CaseIterable {
    case database
    case login
    case serverRole
    /// A trigger on the server (`ON ALL SERVER`).
    case serverTrigger
    case user
    /// A database role.
    case role
    case applicationRole
    /// An alias type, a table type or a CLR type: which one is read from the catalog.
    case type
    case xmlSchemaCollection
    case partitionFunction
    case partitionScheme
    case assembly
    /// A rule, the old kind of check bound to columns and types.
    case rule
    /// A default object, the old kind of default bound to columns and types (`parent` nil). With a `parent` it reads as
    /// a default constraint.
    case `default`
    /// A trigger on the database (`ON DATABASE`).
    case databaseTrigger
    /// Statistics on a table or view (`parent`).
    case statistics
    /// A table’s primary key, unique, foreign key, check or default constraint (`parent`): which one is read from the
    /// catalog.
    case constraint
    /// A table’s column (`parent`).
    case column
    /// An index of a table or view (`parent`), of any kind.
    case index
    /// A schema, by its name.
    case schema
    /// A table, view, procedure, function, sequence or synonym, by name: which one is read from the catalog.
    case object

    /// The kind a target’s word names, or nil for one SQL Server’s scripting doesn’t know.
    public init?(word: String, hasParent: Bool = false) {
        let key = word.lowercased().filter { $0.isLetter || $0.isNumber }
        switch key {
        case "database": self = .database
        case "login", "serverlogin": self = .login
        case "serverrole": self = .serverRole
        case "servertrigger", "serverddltrigger": self = .serverTrigger
        case "user", "databaseuser": self = .user
        case "role", "databaserole": self = .role
        case "applicationrole", "approle": self = .applicationRole
        case "type", "aliastype", "uddt", "userdefineddatatype", "tabletype", "userdefinedtabletype", "clrtype", "userdefinedtype", "assemblytype",
             "datatype":
            self = .type
        case "xmlschemacollection", "xmlschema": self = .xmlSchemaCollection
        case "partitionfunction": self = .partitionFunction
        case "partitionscheme": self = .partitionScheme
        case "assembly": self = .assembly
        case "rule": self = .rule
        case "default": self = hasParent ? .constraint : .default
        case "databasetrigger", "ddltrigger", "databaseddltrigger": self = .databaseTrigger
        case "statistics", "statistic", "stats": self = .statistics
        case "constraint", "key", "primarykey", "uniquekey", "uniqueconstraint", "foreignkey", "check", "checkconstraint", "defaultconstraint":
            self = .constraint
        case "column": self = .column
        case "index", "xmlindex", "spatialindex", "columnstoreindex", "vectorindex", "jsonindex", "fulltextindex": self = .index
        case "schema": self = .schema
        case "object", "table", "view", "procedure", "storedprocedure", "function", "scalarfunction", "tablefunction", "tablevaluedfunction",
             "aggregate", "sequence", "synonym", "externaltable":
            self = .object
        case "trigger", "dmltrigger": self = hasParent ? .object : .databaseTrigger
        default: return nil
        }
    }

    /// A target of this kind, as the scripting reads it.
    public func target(database: String?, schema: String? = nil, name: String, parent: RelationalObjectRef? = nil) -> RelationalDefinitionTarget {
        .other(kind: rawValue, database: database, schema: schema, name: name, parent: parent)
    }
}

// MARK: Errors

/// Why scripting couldn’t write a script, in a sentence.
public struct SQLServerScriptingError: LocalizedError, Hashable, Sendable {
    /// What went wrong.
    public enum Reason: String, Hashable, Sendable {
        /// The object isn’t in the database (any more).
        case notFound
        /// The object can’t be scripted this way: an encrypted module, a built-in principal, ALTER for a table.
        case notScriptable
        /// The server or the target can’t do it: CREATE OR ALTER before SQL Server 2016 SP1, assemblies on Azure SQL
        /// Database.
        case unavailable
    }

    /// What went wrong.
    public var reason: Reason
    /// The sentence the app shows.
    public var message: String

    /// An error with its reason and sentence.
    public init(_ reason: Reason, _ message: String) {
        self.reason = reason
        self.message = message
    }

    /// The sentence.
    public var errorDescription: String? { message }

    /// “The table “dbo.Orders” isn’t in the database “shop”.”
    static func notFound(_ what: String, database: String?) -> SQLServerScriptingError {
        let place = database.map { " in the database “\($0)”" } ?? " on the server"
        return SQLServerScriptingError(.notFound, "\(what) isn’t\(place) any more. Refresh the explorer and try again.")
    }
}

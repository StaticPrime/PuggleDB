import Foundation

// MARK: Sessions and connections

/// A connected SQL Server, Azure SQL Database or Managed Instance: everything a `RelationalSession` does, with SQL
/// Server’s facts and its own kind of connection.
public protocol SQLServerSession: RelationalSession {
    var profile: SQLServerProfile { get }
    /// What the server said about itself after signing in.
    var server: SQLServerServerInfo { get }

    /// A connection of its own, outside the pool, to `database` (nil: the login’s default database), for the caller to
    /// keep and close: a console, an import, a restore. `openConnection(to:)` gives the same connection as a
    /// `RelationalConnection`.
    func openConnection(database: String?) async throws -> any SQLServerConnection
}

/// One connection to SQL Server, with what SQL Server adds to a `RelationalConnection`: its session ID, procedure calls
/// with output parameters, bulk loads and SET options.
public protocol SQLServerConnection: RelationalConnection {
    /// The server’s session ID for the connection (`@@SPID`), for the activity list and KILL.
    var processID: Int { get }
    /// The database it works in now: `USE` in a batch changes it.
    var currentDatabase: String { get async }

    /// Calls a procedure (`dbo.usp_orders`, `sp_who2`) with typed parameters, and streams what it sends: its result
    /// sets and messages, then `.outputParameters` and `.returnStatus`.
    func callProcedure(_ name: String, parameters: [SQLServerParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error>

    /// Loads rows into a table with SQL Server’s bulk load, far faster than INSERTs, and returns how many went in. Each
    /// row holds the columns' values as canonical text (nil for NULL), in `columns`' order. A throw from `rows` stops
    /// the load, and what the current batch held isn’t kept.
    func bulkLoad(into table: RelationalObjectRef, columns: [SQLServerBulkColumn], rows: AsyncThrowingStream<[RelationalRow], any Error>,
                  options: SQLServerBulkLoadOptions) async throws -> Int

    /// Sends the SET options (`SQLServerSessionOptions.setStatements`), which stay with the connection until it’s reset.
    func apply(_ options: SQLServerSessionOptions) async throws

    /// Resets the connection to how it was after signing in: temporary tables, SET options and an open transaction go
    /// (the transaction is rolled back).
    func reset() async throws

    /// What the connection has sent and received since it signed in (packets, bytes, round trips, times), for the
    /// console’s Client Statistics. Connections without counters report zeros.
    var clientStatistics: SQLServerClientStatistics { get async }
}

// MARK: The server

/// Which engine a server runs, as `SERVERPROPERTY('EngineEdition')` reports it.
public enum SQLServerEngineEdition: Hashable, Sendable, Codable {
    /// Personal or Desktop Engine (1); not in any version PuggleDB supports.
    case personal
    /// Standard, Web or Business Intelligence (2).
    case standard
    /// Enterprise, Developer or Evaluation (3).
    case enterprise
    /// Express (4).
    case express
    /// Azure SQL Database (5).
    case sqlDatabase
    /// An Azure Synapse Analytics dedicated SQL pool (6).
    case synapseDedicatedPool
    /// Azure SQL Managed Instance (8).
    case managedInstance
    /// Azure SQL Edge (9), retired in 2025.
    case sqlEdge
    /// An Azure Synapse serverless SQL pool, or a Microsoft Fabric SQL analytics endpoint or warehouse (11).
    case synapseServerless
    /// A Microsoft Fabric SQL database (12).
    case fabricSQLDatabase
    /// A value PuggleDB doesn’t know.
    case unknown(Int)

    /// The edition for `SERVERPROPERTY('EngineEdition')`'s value.
    public init(rawValue: Int) {
        switch rawValue {
        case 1: self = .personal
        case 2: self = .standard
        case 3: self = .enterprise
        case 4: self = .express
        case 5: self = .sqlDatabase
        case 6: self = .synapseDedicatedPool
        case 8: self = .managedInstance
        case 9: self = .sqlEdge
        case 11: self = .synapseServerless
        case 12: self = .fabricSQLDatabase
        default: self = .unknown(rawValue)
        }
    }

    /// `SERVERPROPERTY('EngineEdition')`'s value.
    public var rawValue: Int {
        switch self {
        case .personal: 1
        case .standard: 2
        case .enterprise: 3
        case .express: 4
        case .sqlDatabase: 5
        case .synapseDedicatedPool: 6
        case .managedInstance: 8
        case .sqlEdge: 9
        case .synapseServerless: 11
        case .fabricSQLDatabase: 12
        case .unknown(let value): value
        }
    }

    /// What PuggleDB calls it: "Enterprise", "Azure SQL Database".
    public var displayName: String {
        switch self {
        case .personal: "Personal"
        case .standard: "Standard"
        case .enterprise: "Enterprise"
        case .express: "Express"
        case .sqlDatabase: "Azure SQL Database"
        case .synapseDedicatedPool: "Azure Synapse Analytics"
        case .managedInstance: "Azure SQL Managed Instance"
        case .sqlEdge: "Azure SQL Edge"
        case .synapseServerless: "Azure Synapse Serverless SQL"
        case .fabricSQLDatabase: "Microsoft Fabric SQL Database"
        case .unknown(let value): "Engine Edition \(value)"
        }
    }

    /// A service in Azure or Microsoft Fabric rather than a SQL Server someone installed. These report version 12,
    /// which is newer than any installed version, so version checks treat them apart.
    public var isCloud: Bool {
        switch self {
        case .sqlDatabase, .synapseDedicatedPool, .managedInstance, .synapseServerless, .fabricSQLDatabase: true
        case .personal, .standard, .enterprise, .express, .sqlEdge, .unknown: false
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(Int.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// What a server said about itself after signing in: its identity, version, edition and the session’s facts. Features
/// that depend on the version are computed from it.
public struct SQLServerServerInfo: Hashable, Sendable, Codable {
    /// `SERVERPROPERTY('ServerName')`: "DBHOST\SQLEXPRESS".
    public var serverName: String
    /// A named instance’s name; nil for the default instance.
    public var instanceName: String?
    /// `SERVERPROPERTY('ProductVersion')`: "16.0.4135.4".
    public var productVersion: String
    /// The major version: 14 for 2017, 15 for 2019, 16 for 2022, 17 for 2025; Azure services report 12.
    public var majorVersion: Int
    /// `SERVERPROPERTY('ProductLevel')`: "RTM", "SP1".
    public var productLevel: String
    /// `SERVERPROPERTY('ProductUpdateLevel')`: "CU28"; nil without one.
    public var updateLevel: String?
    /// `SERVERPROPERTY('Edition')`: "Developer Edition (64-bit)".
    public var edition: String
    public var engineEdition: SQLServerEngineEdition
    /// The server’s collation: "SQL_Latin1_General_CP1_CI_AS".
    public var collation: String
    /// The login the session signed in as (`SUSER_SNAME()`).
    public var login: String
    /// The database the login opens when none is named.
    public var defaultDatabase: String
    /// The TDS version the session speaks: "7.4", "8.0".
    public var tdsVersion: String
    /// The connection is encrypted.
    public var isEncrypted: Bool
    /// "Windows" or "Linux".
    public var hostPlatform: String

    public init(serverName: String = "", instanceName: String? = nil, productVersion: String = "", majorVersion: Int = 0, productLevel: String = "",
                updateLevel: String? = nil, edition: String = "", engineEdition: SQLServerEngineEdition = .enterprise, collation: String = "",
                login: String = "", defaultDatabase: String = "master", tdsVersion: String = "7.4", isEncrypted: Bool = false,
                hostPlatform: String = "Linux") {
        self.serverName = serverName
        self.instanceName = instanceName
        self.productVersion = productVersion
        self.majorVersion = majorVersion
        self.productLevel = productLevel
        self.updateLevel = updateLevel
        self.edition = edition
        self.engineEdition = engineEdition
        self.collation = collation
        self.login = login
        self.defaultDatabase = defaultDatabase
        self.tdsVersion = tdsVersion
        self.isEncrypted = isEncrypted
        self.hostPlatform = hostPlatform
    }

    /// Azure SQL Database: one database per connection, no `USE`, no SQL Server Agent.
    public var isAzureSQLDatabase: Bool { engineEdition == .sqlDatabase }

    /// Azure SQL Managed Instance.
    public var isManagedInstance: Bool { engineEdition == .managedInstance }

    /// UTF-8 collations (`…_UTF8`): SQL Server 2019 and later, and Azure.
    public var supportsUTF8Collations: Bool { majorVersion >= 15 || engineEdition.isCloud }

    /// The `json` type: SQL Server 2025 and later, and Azure SQL Database.
    public var supportsJSONType: Bool { (!engineEdition.isCloud && majorVersion >= 17) || isAzureSQLDatabase }

    /// The `vector` type: SQL Server 2025 and later, and Azure SQL Database.
    public var supportsVectorType: Bool { (!engineEdition.isCloud && majorVersion >= 17) || isAzureSQLDatabase }

    /// `CREATE OR ALTER`: SQL Server 2016 SP1 and later, and Azure.
    public var supportsCreateOrAlter: Bool {
        engineEdition.isCloud || majorVersion > 13 || (majorVersion == 13 && !productLevel.isEmpty && productLevel != "RTM")
    }

    /// Strict encryption (TDS 8.0): SQL Server 2022 and later, and Azure.
    public var supportsStrictEncryption: Bool { majorVersion >= 16 || engineEdition.isCloud }

    /// SQL Server Agent: every installed edition but Express, and Managed Instance.
    public var hasAgent: Bool {
        switch engineEdition {
        case .standard, .enterprise, .managedInstance: true
        case .personal, .express, .sqlDatabase, .synapseDedicatedPool, .sqlEdge, .synapseServerless, .fabricSQLDatabase, .unknown: false
        }
    }

    /// The server in a line: "SQL Server 2022 (16.0.4135.4), Developer Edition (64-bit)", "Azure SQL Database (12.0.2000.8)".
    public var serverDescription: String {
        let name = engineEdition.isCloud ? engineEdition.displayName : Self.productName(majorVersion)
        let version = productVersion.isEmpty ? "" : " (" + productVersion + ")"
        return name + version + (engineEdition.isCloud || edition.isEmpty ? "" : ", " + edition)
    }

    /// "SQL Server 2022" for a major version.
    static func productName(_ major: Int) -> String {
        switch major {
        case 13: "SQL Server 2016"
        case 14: "SQL Server 2017"
        case 15: "SQL Server 2019"
        case 16: "SQL Server 2022"
        case 17: "SQL Server 2025"
        default: major > 0 ? "SQL Server \(major)" : "SQL Server"
        }
    }
}

// MARK: Calls and loads

/// A procedure’s parameter: its name, SQL type and value as canonical text.
public struct SQLServerParameter: Hashable, Sendable {
    /// The name as the procedure declares it: "@customer_id".
    public var name: String
    /// The type as T-SQL writes it: "int", "nvarchar(max)", "decimal(10,2)".
    public var typeName: String
    /// The value as canonical text, nil for NULL (or no value for an output parameter).
    public var value: String?
    /// An OUTPUT parameter, whose value comes back in `.outputParameters`.
    public var isOutput: Bool

    public init(name: String, typeName: String, value: String?, isOutput: Bool = false) {
        self.name = name
        self.typeName = typeName
        self.value = value
        self.isOutput = isOutput
    }
}

/// A column a bulk load writes.
public struct SQLServerBulkColumn: Hashable, Sendable {
    public var name: String
    /// The column’s type as T-SQL writes it: "nvarchar(40)", "datetime2(7)".
    public var typeName: String
    public var isNullable: Bool
    /// A character column’s collation, when it isn’t the database’s.
    public var collation: String?

    public init(name: String, typeName: String, isNullable: Bool = true, collation: String? = nil) {
        self.name = name
        self.typeName = typeName
        self.isNullable = isNullable
        self.collation = collation
    }
}

/// How a bulk load writes, as SQL Server’s bulk load hints name the choices.
public struct SQLServerBulkLoadOptions: Hashable, Sendable, Codable {
    /// Locks the whole table for the load (TABLOCK), which is faster.
    public var tableLock: Bool
    /// Checks the table’s CHECK and FOREIGN KEY constraints (CHECK_CONSTRAINTS); without it they’re left untrusted.
    public var checkConstraints: Bool
    /// Runs the table’s insert triggers (FIRE_TRIGGERS).
    public var fireTriggers: Bool
    /// Writes NULL for empty values rather than the columns' defaults (KEEP_NULLS).
    public var keepNulls: Bool
    /// Writes the identity values the rows hold rather than new ones (KEEPIDENTITY).
    public var keepIdentity: Bool
    /// Rows committed together; nil loads everything as one batch.
    public var batchSize: Int?

    public init(tableLock: Bool = false, checkConstraints: Bool = true, fireTriggers: Bool = false, keepNulls: Bool = false, keepIdentity: Bool = false,
                batchSize: Int? = 10_000) {
        self.tableLock = tableLock
        self.checkConstraints = checkConstraints
        self.fireTriggers = fireTriggers
        self.keepNulls = keepNulls
        self.keepIdentity = keepIdentity
        self.batchSize = batchSize
    }
}

// MARK: SET options

/// The SET options a console’s connection runs with. The defaults are SQL Server’s for interactive work: ARITHABORT
/// on (applications usually run with it off), READ COMMITTED, and the ANSI options on.
public struct SQLServerSessionOptions: Hashable, Sendable, Codable {
    /// Transaction isolation levels, as SET TRANSACTION ISOLATION LEVEL names them.
    public enum IsolationLevel: String, Hashable, Sendable, Codable, CaseIterable {
        case readUncommitted = "READ UNCOMMITTED"
        case readCommitted = "READ COMMITTED"
        case repeatableRead = "REPEATABLE READ"
        case snapshot = "SNAPSHOT"
        case serializable = "SERIALIZABLE"
    }

    /// Which session gives way in a deadlock (SET DEADLOCK_PRIORITY).
    public enum DeadlockPriority: String, Hashable, Sendable, Codable, CaseIterable {
        case low = "LOW"
        case normal = "NORMAL"
        case high = "HIGH"
    }

    /// Stops a statement after this many rows (SET ROWCOUNT); 0 means all rows.
    public var rowCount: Int
    /// The most bytes of a `(max)`, text or image value the server sends (SET TEXTSIZE).
    public var textSize: Int
    /// Leaves out "(n rows affected)" (SET NOCOUNT).
    public var noCount: Bool
    /// Compiles statements without running them (SET NOEXEC). It also stops PuggleDB’s own queries, so it’s sent
    /// around a run (`beforeRunStatements`), never kept on the connection.
    public var noExec: Bool
    /// Checks statements' syntax without compiling or running them (SET PARSEONLY), around a run like `noExec`.
    public var parseOnly: Bool
    public var concatNullYieldsNull: Bool
    /// Ends a statement on an overflow or division by zero (SET ARITHABORT). Plans are cached per setting, so a query
    /// can run differently here than in an application that leaves it off.
    public var arithAbort: Bool
    /// Reports each statement’s reads (SET STATISTICS IO) and times (SET STATISTICS TIME) as messages.
    public var statisticsIO: Bool
    public var statisticsTime: Bool
    public var isolationLevel: IsolationLevel
    public var deadlockPriority: DeadlockPriority
    /// Milliseconds to wait for a lock (SET LOCK_TIMEOUT); -1 waits as long as it takes, 0 doesn’t wait.
    public var lockTimeout: Int
    /// Refuses queries whose estimated cost is above this (SET QUERY_GOVERNOR_COST_LIMIT); 0 means no limit.
    public var queryGovernorCostLimit: Int
    /// Rolls back the whole transaction on a run-time error (SET XACT_ABORT). Sent only when on, so a server’s own
    /// default of on isn’t turned off.
    public var xactAbort: Bool
    public var ansiNulls: Bool
    public var ansiNullDefaultOn: Bool
    public var ansiPadding: Bool
    public var ansiWarnings: Bool
    public var cursorCloseOnCommit: Bool
    /// Starts a transaction with the first statement that needs one, left open until COMMIT or ROLLBACK
    /// (SET IMPLICIT_TRANSACTIONS).
    public var implicitTransactions: Bool
    public var quotedIdentifier: Bool

    public init(rowCount: Int = 0, textSize: Int = 2_147_483_647, noCount: Bool = false, noExec: Bool = false, parseOnly: Bool = false,
                concatNullYieldsNull: Bool = true, arithAbort: Bool = true, statisticsIO: Bool = false, statisticsTime: Bool = false,
                isolationLevel: IsolationLevel = .readCommitted, deadlockPriority: DeadlockPriority = .normal, lockTimeout: Int = -1,
                queryGovernorCostLimit: Int = 0, xactAbort: Bool = false, ansiNulls: Bool = true, ansiNullDefaultOn: Bool = true, ansiPadding: Bool = true,
                ansiWarnings: Bool = true, cursorCloseOnCommit: Bool = false, implicitTransactions: Bool = false, quotedIdentifier: Bool = true) {
        self.rowCount = rowCount
        self.textSize = textSize
        self.noCount = noCount
        self.noExec = noExec
        self.parseOnly = parseOnly
        self.concatNullYieldsNull = concatNullYieldsNull
        self.arithAbort = arithAbort
        self.statisticsIO = statisticsIO
        self.statisticsTime = statisticsTime
        self.isolationLevel = isolationLevel
        self.deadlockPriority = deadlockPriority
        self.lockTimeout = lockTimeout
        self.queryGovernorCostLimit = queryGovernorCostLimit
        self.xactAbort = xactAbort
        self.ansiNulls = ansiNulls
        self.ansiNullDefaultOn = ansiNullDefaultOn
        self.ansiPadding = ansiPadding
        self.ansiWarnings = ansiWarnings
        self.cursorCloseOnCommit = cursorCloseOnCommit
        self.implicitTransactions = implicitTransactions
        self.quotedIdentifier = quotedIdentifier
    }

    /// The SET statements that put a connection in these options, in the order SQL Server’s own tools send them. The
    /// statistics options are sent on or off; NOEXEC and PARSEONLY aren’t (see `beforeRunStatements`).
    public var setStatements: [String] {
        func onOff(_ value: Bool) -> String { value ? "ON" : "OFF" }
        var statements = [
            "SET ROWCOUNT \(rowCount)",
            "SET TEXTSIZE \(textSize)",
            "SET NOCOUNT \(onOff(noCount))",
            "SET CONCAT_NULL_YIELDS_NULL \(onOff(concatNullYieldsNull))",
            "SET ARITHABORT \(onOff(arithAbort))",
            "SET LOCK_TIMEOUT \(lockTimeout)",
            "SET QUERY_GOVERNOR_COST_LIMIT \(queryGovernorCostLimit)",
            "SET DEADLOCK_PRIORITY \(deadlockPriority.rawValue)",
            "SET TRANSACTION ISOLATION LEVEL \(isolationLevel.rawValue)",
        ]
        if xactAbort { statements.append("SET XACT_ABORT ON") }
        statements += [
            "SET ANSI_NULLS \(onOff(ansiNulls))",
            "SET ANSI_NULL_DFLT_ON \(onOff(ansiNullDefaultOn))",
            "SET ANSI_PADDING \(onOff(ansiPadding))",
            "SET ANSI_WARNINGS \(onOff(ansiWarnings))",
            "SET CURSOR_CLOSE_ON_COMMIT \(onOff(cursorCloseOnCommit))",
            "SET IMPLICIT_TRANSACTIONS \(onOff(implicitTransactions))",
            "SET QUOTED_IDENTIFIER \(onOff(quotedIdentifier))",
            "SET STATISTICS IO \(onOff(statisticsIO))",
            "SET STATISTICS TIME \(onOff(statisticsTime))",
        ]
        return statements
    }

    /// What runs, in a batch of its own, just before a console’s run: NOEXEC or PARSEONLY when they’re on.
    public var beforeRunStatements: [String] {
        (noExec ? ["SET NOEXEC ON"] : []) + (parseOnly ? ["SET PARSEONLY ON"] : [])
    }

    /// What runs, in a batch of its own, just after a console’s run, turning `beforeRunStatements` off again.
    public var afterRunStatements: [String] {
        (parseOnly ? ["SET PARSEONLY OFF"] : []) + (noExec ? ["SET NOEXEC OFF"] : [])
    }

    private enum CodingKeys: String, CodingKey {
        case rowCount, textSize, noCount, noExec, parseOnly, concatNullYieldsNull, arithAbort, statisticsIO, statisticsTime, isolationLevel
        case deadlockPriority, lockTimeout, queryGovernorCostLimit, xactAbort, ansiNulls, ansiNullDefaultOn, ansiPadding, ansiWarnings
        case cursorCloseOnCommit, implicitTransactions, quotedIdentifier
    }

    /// Options missing from what was saved read as SQL Server’s interactive defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SQLServerSessionOptions()
        rowCount = try container.decodeIfPresent(Int.self, forKey: .rowCount) ?? defaults.rowCount
        textSize = try container.decodeIfPresent(Int.self, forKey: .textSize) ?? defaults.textSize
        noCount = try container.decodeIfPresent(Bool.self, forKey: .noCount) ?? defaults.noCount
        noExec = try container.decodeIfPresent(Bool.self, forKey: .noExec) ?? defaults.noExec
        parseOnly = try container.decodeIfPresent(Bool.self, forKey: .parseOnly) ?? defaults.parseOnly
        concatNullYieldsNull = try container.decodeIfPresent(Bool.self, forKey: .concatNullYieldsNull) ?? defaults.concatNullYieldsNull
        arithAbort = try container.decodeIfPresent(Bool.self, forKey: .arithAbort) ?? defaults.arithAbort
        statisticsIO = try container.decodeIfPresent(Bool.self, forKey: .statisticsIO) ?? defaults.statisticsIO
        statisticsTime = try container.decodeIfPresent(Bool.self, forKey: .statisticsTime) ?? defaults.statisticsTime
        isolationLevel = try container.decodeIfPresent(IsolationLevel.self, forKey: .isolationLevel) ?? defaults.isolationLevel
        deadlockPriority = try container.decodeIfPresent(DeadlockPriority.self, forKey: .deadlockPriority) ?? defaults.deadlockPriority
        lockTimeout = try container.decodeIfPresent(Int.self, forKey: .lockTimeout) ?? defaults.lockTimeout
        queryGovernorCostLimit = try container.decodeIfPresent(Int.self, forKey: .queryGovernorCostLimit) ?? defaults.queryGovernorCostLimit
        xactAbort = try container.decodeIfPresent(Bool.self, forKey: .xactAbort) ?? defaults.xactAbort
        ansiNulls = try container.decodeIfPresent(Bool.self, forKey: .ansiNulls) ?? defaults.ansiNulls
        ansiNullDefaultOn = try container.decodeIfPresent(Bool.self, forKey: .ansiNullDefaultOn) ?? defaults.ansiNullDefaultOn
        ansiPadding = try container.decodeIfPresent(Bool.self, forKey: .ansiPadding) ?? defaults.ansiPadding
        ansiWarnings = try container.decodeIfPresent(Bool.self, forKey: .ansiWarnings) ?? defaults.ansiWarnings
        cursorCloseOnCommit = try container.decodeIfPresent(Bool.self, forKey: .cursorCloseOnCommit) ?? defaults.cursorCloseOnCommit
        implicitTransactions = try container.decodeIfPresent(Bool.self, forKey: .implicitTransactions) ?? defaults.implicitTransactions
        quotedIdentifier = try container.decodeIfPresent(Bool.self, forKey: .quotedIdentifier) ?? defaults.quotedIdentifier
    }
}

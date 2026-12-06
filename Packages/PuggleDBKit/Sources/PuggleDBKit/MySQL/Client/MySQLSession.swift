import Foundation

// MARK: Sessions and connections

/// A connected Amazon Aurora MySQL or MySQL server: everything a `RelationalSession` does, with MySQL’s facts, Aurora’s
/// when the server is Aurora, and its own kind of connection.
public protocol MySQLSession: RelationalSession {
    var profile: MySQLProfile { get }
    /// What the server said about itself after signing in.
    var server: MySQLServerInfo { get }
    /// The Aurora instance the session reached and the cluster’s topology, as last read; nil when the server isn’t
    /// Aurora. `refreshAurora()` reads it again.
    var aurora: AuroraInstanceInfo? { get async }

    /// Reads the Aurora instance and topology again (after a failover, or for a status view). Does nothing on a server
    /// that isn’t Aurora.
    func refreshAurora() async throws

    /// A connection of its own, outside the pool, to `database` (nil: the profile’s default database, or none), for the
    /// caller to keep and close: a console, an import. `openConnection(to:)` gives the same connection as a
    /// `RelationalConnection`.
    func openConnection(database: String?) async throws -> any MySQLConnection

    /// Sets who hears what the session’s connections do beyond each statement’s own events (`MySQLSessionEvent`): later
    /// connections opening (a paused serverless instance waking up for a console’s), and the signs of a failover. Nil
    /// stops them. The handler is called on any thread.
    func setEventHandler(_ handler: (@Sendable (MySQLSessionEvent) -> Void)?)

    /// Signs the session’s later connections in with a new password, once its account has it on the server; what’s open goes
    /// on. A session that signs in with IAM tokens, or with what AWS Secrets Manager holds, goes on doing that.
    func usePassword(_ password: String)

    /// The server’s IDs (`MySQLConnection.connectionID`) of the connections the session has open: its pools’, lent or
    /// idle, and those of their own opened for a console, an import or a restore. The process list marks them as
    /// PuggleDB’s.
    var openConnectionIDs: Set<UInt32> { get async }
}

extension MySQLSession {
    /// Sessions without a server (test doubles) have none.
    public var openConnectionIDs: Set<UInt32> { get async { [] } }

    /// Sessions without a server (test doubles) sign in to none.
    public func usePassword(_ password: String) {}

    /// Sessions that have no events to tell (test doubles) ignore the handler.
    public func setEventHandler(_ handler: (@Sendable (MySQLSessionEvent) -> Void)?) {}
}

/// What a session’s connections tell a window as they go (`MySQLSession.setEventHandler`).
public enum MySQLSessionEvent: Sendable {
    /// One of the session’s later connections (a console’s, an import’s, a pool’s) is opening: its latest step, such as
    /// `.waitingForServer` while a paused serverless Aurora instance wakes up for it. `id` tells opens apart.
    case opening(id: Int, MySQLConnectProgress)
    /// That connection is open, or couldn’t be opened.
    case opened(id: Int)
    /// A connection was lost (`readOnly` false), or a write was refused as read-only on a connection meant for the
    /// writer (`readOnly` true): Aurora may have failed over. The session has let go of its pooled connections, so its
    /// next ones go through the endpoint again. Only Aurora sessions tell it.
    case failoverSign(readOnly: Bool)
}

/// One connection to MySQL, with what MySQL adds to a `RelationalConnection`: its thread ID, the server’s status flags,
/// warnings, `LOAD DATA LOCAL INFILE` and session settings.
public protocol MySQLConnection: RelationalConnection {
    /// The server’s ID for the connection (its thread ID, `CONNECTION_ID()`), for the activity list, `KILL` and
    /// Aurora’s `mysql.rds_kill`: the number its greeting gave, which is the server’s where `keepsConnectionID` says so.
    var connectionID: UInt32 { get }
    /// Whether the server knows the connection by `connectionID`, as its `CONNECTION_ID()` said right after the sign-in:
    /// false behind something that numbers connections its own way, such as a proxy, where the server’s number for it can
    /// change from one statement to the next and `connectionID` may be another client’s connection, and when the server
    /// didn’t say.
    var keepsConnectionID: Bool { get }
    /// The database it works in now (empty for none): `USE` changes it.
    var currentDatabase: String { get async }
    /// The status flags the server sent with its last reply.
    var serverStatus: MySQLServerStatus { get async }

    /// Whether a statement that leaves warnings is followed by `SHOW WARNINGS`, its rows reported as `.message` events
    /// with `.warning` or `.notice` severity. Consoles turn it on; pooled connections leave it off.
    var fetchesWarnings: Bool { get async }
    func setFetchesWarnings(_ fetches: Bool) async

    /// Answers the server’s `LOCAL INFILE` requests: given the file name the server asks for, the provider returns the
    /// file’s bytes, a piece at a time, and throws to refuse a name other than the one PuggleDB put in its statement.
    /// While no provider is set (and when the profile doesn’t allow local files) every request is refused.
    func setLocalFileProvider(_ provider: (@Sendable (String) async throws -> AsyncThrowingStream<Data, any Error>)?) async

    /// Sends the session settings (`MySQLSessionOptions.setStatements`), which stay with the connection until it’s reset.
    func apply(_ options: MySQLSessionOptions) async throws

    /// Resets the connection to how it was after signing in (COM_RESET_CONNECTION: temporary tables, user variables and
    /// session settings go, and an open transaction is rolled back), then sends the profile’s session settings again.
    func reset() async throws

    /// Checks that the server still answers (COM_PING).
    func ping() async throws
}

public extension MySQLConnection {
    /// Unless a connection says otherwise, the number it gives is the server’s.
    var keepsConnectionID: Bool { true }
}

// MARK: The server

/// A MySQL version: 8.0.42, 8.4.7. Versions compare by their numbers.
public struct MySQLVersion: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(major: Int, minor: Int = 0, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// The version at the start of a server’s version text: 8.0.42 in "8.0.42-log" or "8.0.42-0ubuntu0.24.04.1", and
    /// MariaDB’s own version after the "5.5.5-" it puts first for old clients. Nil when the text doesn’t start with a
    /// number.
    public init?(_ text: String) {
        var text = Substring(text.trimmingCharacters(in: .whitespaces))
        if text.hasPrefix("5.5.5-"), text.localizedCaseInsensitiveContains("mariadb") { text = text.dropFirst(6) }
        let numbers = text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }.split(separator: ".", omittingEmptySubsequences: false)
        guard let major = numbers.first.flatMap({ Int($0) }) else { return nil }
        self.init(major: major, minor: numbers.count > 1 ? Int(numbers[1]) ?? 0 : 0, patch: numbers.count > 2 ? Int(numbers[2]) ?? 0 : 0)
    }

    public static func < (lhs: MySQLVersion, rhs: MySQLVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    /// "8.0.42".
    public var description: String { "\(major).\(minor).\(patch)" }
}

/// Which server it is: MySQL itself, Amazon Aurora MySQL (`@@aurora_version` answers), or MariaDB, which PuggleDB
/// recognizes but doesn’t support.
public enum MySQLFlavor: Hashable, Sendable {
    case mysql
    /// Amazon Aurora MySQL, with `@@aurora_version` as it answers: "3.05.2", "8.4.7", or four parts on recent 8.4
    /// patches ("8.4.7.1").
    case auroraMySQL(auroraVersion: String)
    case mariaDB

    /// What PuggleDB calls it: "MySQL", "Amazon Aurora MySQL", "MariaDB".
    public var displayName: String {
        switch self {
        case .mysql: "MySQL"
        case .auroraMySQL: "Amazon Aurora MySQL"
        case .mariaDB: "MariaDB"
        }
    }
}

/// What a server said about itself after signing in: its version and flavor, the session’s character set, user and
/// settings, and the read-only and other flags features depend on. Features that depend on the version are computed
/// from it; every catalog and admin query gates on these.
public struct MySQLServerInfo: Hashable, Sendable, Codable {
    /// `@@version` as the server wrote it: "8.0.42", "8.4.7", "8.0.32-log".
    public var versionString: String
    /// The MySQL version it’s compatible with (Aurora MySQL 3 reports 8.0.x, Aurora MySQL 8.4 reports 8.4.x).
    public var version: MySQLVersion
    public var flavor: MySQLFlavor
    /// The session’s connection ID (its thread ID).
    public var connectionID: UInt32
    /// The session’s character set (`@@character_set_connection`): "utf8mb4".
    public var characterSet: String
    /// The session’s collation (`@@collation_connection`): "utf8mb4_0900_ai_ci".
    public var collation: String
    /// The capability flags the server’s greeting sent (`CLIENT_…`).
    public var capabilities: UInt64
    /// The authentication plug-in the server’s greeting named: "caching_sha2_password", "mysql_native_password".
    public var defaultAuthPlugin: String
    /// `@@hostname`: the machine, or on Aurora an internal name.
    public var hostName: String
    /// The session’s `@@sql_mode`.
    public var sqlMode: String
    /// `@@lower_case_table_names`: 0 (names as written, compared exactly), 1 (stored and compared in lower case) or 2.
    public var lowerCaseTableNames: Int
    /// The session’s `@@time_zone`: "SYSTEM", "+00:00", "UTC".
    public var timeZone: String
    /// `@@system_time_zone`: "UTC".
    public var systemTimeZone: String
    /// `CURRENT_USER()`: the account the server matched, "admin@%".
    public var currentUser: String
    /// "TLSv1.3", or nil without TLS.
    public var tlsVersion: String?
    /// The negotiated cipher, or nil without TLS.
    public var tlsCipher: String?
    /// `@@read_only`: only accounts with privileges to override it may write.
    public var readOnly: Bool
    /// `@@super_read_only`: no account may write.
    public var superReadOnly: Bool
    /// `@@innodb_read_only`: on for an Aurora reader, off for the writer.
    public var innoDBReadOnly: Bool
    /// `@@require_secure_transport`: the server refuses connections without TLS (on by default on Aurora MySQL 8.4).
    public var requiresSecureTransport: Bool
    /// `@@local_infile`: the server takes `LOAD DATA LOCAL INFILE`.
    public var localInfile: Bool
    /// `@@performance_schema`: the Performance Schema is collecting.
    public var performanceSchema: Bool
    /// Amazon RDS for MySQL, as the name of the host connected to says (`MySQLAmazonRDS.isHost`), or the server as PuggleDB
    /// signed in (where it keeps its data and programs, `MySQLAmazonRDS.reportsItself`): its global settings change in the
    /// instance’s DB parameter group. False for Amazon Aurora.
    public var isAmazonRDS: Bool
    /// The geographic spatial reference systems the server defines beyond MySQL’s own, as the session read them when it
    /// started: the session reads, sends and checks its spatial values in their axis order.
    public var spatialSystems: MySQLSpatialSystems

    /// A server’s facts; `version` defaults to what `versionString` says.
    public init(versionString: String = "", version: MySQLVersion? = nil, flavor: MySQLFlavor = .mysql, connectionID: UInt32 = 0,
                characterSet: String = "utf8mb4", collation: String = "utf8mb4_0900_ai_ci", capabilities: UInt64 = 0,
                defaultAuthPlugin: String = "caching_sha2_password", hostName: String = "", sqlMode: String = "", lowerCaseTableNames: Int = 0,
                timeZone: String = "SYSTEM", systemTimeZone: String = "UTC", currentUser: String = "", tlsVersion: String? = nil,
                tlsCipher: String? = nil, readOnly: Bool = false, superReadOnly: Bool = false, innoDBReadOnly: Bool = false,
                requiresSecureTransport: Bool = false, localInfile: Bool = false, performanceSchema: Bool = true, isAmazonRDS: Bool = false,
                spatialSystems: MySQLSpatialSystems = .builtIn) {
        self.versionString = versionString
        self.version = version ?? MySQLVersion(versionString) ?? MySQLVersion(major: 0)
        self.flavor = flavor
        self.connectionID = connectionID
        self.characterSet = characterSet
        self.collation = collation
        self.capabilities = capabilities
        self.defaultAuthPlugin = defaultAuthPlugin
        self.hostName = hostName
        self.sqlMode = sqlMode
        self.lowerCaseTableNames = lowerCaseTableNames
        self.timeZone = timeZone
        self.systemTimeZone = systemTimeZone
        self.currentUser = currentUser
        self.tlsVersion = tlsVersion
        self.tlsCipher = tlsCipher
        self.readOnly = readOnly
        self.superReadOnly = superReadOnly
        self.innoDBReadOnly = innoDBReadOnly
        self.requiresSecureTransport = requiresSecureTransport
        self.localInfile = localInfile
        self.performanceSchema = performanceSchema
        self.isAmazonRDS = isAmazonRDS
        self.spatialSystems = spatialSystems
    }

    // MARK: Flavor

    /// Amazon Aurora MySQL.
    public var isAurora: Bool {
        if case .auroraMySQL = flavor { true } else { false }
    }

    /// MariaDB, which PuggleDB recognizes but doesn’t support: none of the version gates below hold for it.
    public var isMariaDB: Bool { flavor == .mariaDB }

    /// `@@aurora_version` ("3.05.2", "8.4.7.1"); nil when the server isn’t Aurora.
    public var auroraVersion: String? {
        if case .auroraMySQL(let version) = flavor { version } else { nil }
    }

    /// Aurora’s major line: 3 (MySQL 8.0-compatible) or 8 (the 8.4 line); nil when the server isn’t Aurora.
    public var auroraMajorVersion: Int? {
        auroraVersion.flatMap { version in Int(version.prefix { $0.isNumber }) }
    }

    // MARK: Features by version

    /// Whether the server is MySQL (or Aurora) at least this version; never MariaDB, whose numbers mean other things.
    public func isAtLeast(_ major: Int, _ minor: Int, _ patch: Int = 0) -> Bool {
        !isMariaDB && version >= MySQLVersion(major: major, minor: minor, patch: patch)
    }

    /// CHECK constraints are enforced (8.0.16; parsed and ignored before).
    public var supportsCheckConstraints: Bool { isAtLeast(8, 0, 16) }
    /// `EXPLAIN ANALYZE` (8.0.18).
    public var supportsExplainAnalyze: Bool { isAtLeast(8, 0, 18) }
    /// `INVISIBLE` columns (8.0.23).
    public var supportsInvisibleColumns: Bool { isAtLeast(8, 0, 23) }
    /// Indexes on expressions (8.0.13).
    public var supportsFunctionalIndexes: Bool { isAtLeast(8, 0, 13) }
    /// `ALGORITHM=INSTANT` adds and drops columns anywhere in a table, not only last (8.0.29).
    public var supportsInstantAddDropAnywhere: Bool { isAtLeast(8, 0, 29) }
    /// Replication statements use REPLICA and SOURCE (`SHOW REPLICA STATUS`, 8.0.22). 8.4 refuses the old words
    /// (`SHOW SLAVE STATUS`, `SHOW MASTER STATUS`) with a syntax error.
    public var usesReplicaTerminology: Bool { isAtLeast(8, 0, 22) }
    /// The server’s error log as a table (`performance_schema.error_log`, 8.0.22).
    public var supportsErrorLogTable: Bool { isAtLeast(8, 0, 22) }
    /// `EXPLAIN FORMAT=JSON` can write version 2 of its JSON (`explain_json_format_version`, 8.3).
    public var supportsJSONExplainV2: Bool { isAtLeast(8, 3) }

    /// The server in a line: "Amazon Aurora MySQL 3.05.2 (MySQL 8.0.32)", "MySQL 8.4.7", "MariaDB 11.4.2".
    public var serverDescription: String {
        switch flavor {
        case .auroraMySQL(let auroraVersion): "Amazon Aurora MySQL \(auroraVersion) (MySQL \(version))"
        case .mysql, .mariaDB: flavor.displayName + " " + version.description
        }
    }
}

/// The status flags a server sends with each reply.
public struct MySQLServerStatus: OptionSet, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// A transaction is open (SERVER_STATUS_IN_TRANS).
    public static let inTransaction = MySQLServerStatus(rawValue: 0x0001)
    /// Autocommit is on (SERVER_STATUS_AUTOCOMMIT).
    public static let autocommit = MySQLServerStatus(rawValue: 0x0002)
    /// Another result follows (SERVER_MORE_RESULTS_EXISTS).
    public static let moreResultsExist = MySQLServerStatus(rawValue: 0x0008)
    /// The query used an index poorly (SERVER_QUERY_NO_GOOD_INDEX_USED).
    public static let noGoodIndexUsed = MySQLServerStatus(rawValue: 0x0010)
    /// The query used no index (SERVER_QUERY_NO_INDEX_USED).
    public static let noIndexUsed = MySQLServerStatus(rawValue: 0x0020)
    /// A cursor is open (SERVER_STATUS_CURSOR_EXISTS).
    public static let cursorExists = MySQLServerStatus(rawValue: 0x0040)
    /// A cursor sent its last row (SERVER_STATUS_LAST_ROW_SENT).
    public static let lastRowSent = MySQLServerStatus(rawValue: 0x0080)
    /// The current database was dropped (SERVER_STATUS_DB_DROPPED).
    public static let databaseDropped = MySQLServerStatus(rawValue: 0x0100)
    /// Backslashes aren’t escapes in strings (SERVER_STATUS_NO_BACKSLASH_ESCAPES, from `sql_mode`).
    public static let noBackslashEscapes = MySQLServerStatus(rawValue: 0x0200)
    /// A prepared statement’s result columns changed (SERVER_STATUS_METADATA_CHANGED).
    public static let metadataChanged = MySQLServerStatus(rawValue: 0x0400)
    /// The query was slow (SERVER_QUERY_WAS_SLOW).
    public static let queryWasSlow = MySQLServerStatus(rawValue: 0x0800)
    /// The result holds a procedure’s OUT parameters (SERVER_PS_OUT_PARAMS).
    public static let psOutParams = MySQLServerStatus(rawValue: 0x1000)
    /// The open transaction is read-only (SERVER_STATUS_IN_TRANS_READONLY).
    public static let inTransactionReadOnly = MySQLServerStatus(rawValue: 0x2000)
    /// The session’s state changed, with what changed in the reply (SERVER_SESSION_STATE_CHANGED).
    public static let sessionStateChanged = MySQLServerStatus(rawValue: 0x4000)
}

// MARK: Session settings

/// Transaction isolation levels, as `SET TRANSACTION ISOLATION LEVEL` names them.
public enum MySQLIsolationLevel: String, Hashable, Sendable, Codable, CaseIterable {
    case readUncommitted = "READ UNCOMMITTED"
    case readCommitted = "READ COMMITTED"
    /// InnoDB’s default.
    case repeatableRead = "REPEATABLE READ"
    case serializable = "SERIALIZABLE"
}

/// The session settings a console’s connection runs with. Nil leaves a setting as the server (or the profile) has it.
public struct MySQLSessionOptions: Hashable, Sendable, Codable {
    /// Each statement commits on its own; off, a transaction stays open until COMMIT or ROLLBACK.
    public var autocommit: Bool
    /// The isolation level for the session’s transactions; nil means the server’s.
    public var isolationLevel: MySQLIsolationLevel?
    /// Refuses UPDATE and DELETE without a key in their WHERE or a LIMIT (`sql_safe_updates`).
    public var sqlSafeUpdates: Bool
    /// The longest a SELECT may run, in milliseconds (`max_execution_time`; 0 for no limit); nil means the server’s.
    /// On MariaDB, which has no `max_execution_time`, the longest any statement may run (`max_statement_time`, in seconds).
    public var maxExecutionTimeMs: Int?
    /// Checks foreign keys (`foreign_key_checks`).
    public var foreignKeyChecks: Bool
    /// Checks unique indexes on InnoDB’s secondary indexes (`unique_checks`).
    public var uniqueChecks: Bool
    /// The session’s `sql_mode`; nil means the server’s (or the profile’s).
    public var sqlMode: String?
    /// The session’s `time_zone`; nil means the server’s (or the profile’s).
    public var timeZone: String?

    public init(autocommit: Bool = true, isolationLevel: MySQLIsolationLevel? = nil, sqlSafeUpdates: Bool = false, maxExecutionTimeMs: Int? = nil,
                foreignKeyChecks: Bool = true, uniqueChecks: Bool = true, sqlMode: String? = nil, timeZone: String? = nil) {
        self.autocommit = autocommit
        self.isolationLevel = isolationLevel
        self.sqlSafeUpdates = sqlSafeUpdates
        self.maxExecutionTimeMs = maxExecutionTimeMs
        self.foreignKeyChecks = foreignKeyChecks
        self.uniqueChecks = uniqueChecks
        self.sqlMode = sqlMode
        self.timeZone = timeZone
    }

    /// The statements that put a session in these settings, in order, one per setting (a client may join them into one
    /// `SET`); the ones left nil aren’t sent. Every variable here is a session variable any account may set, Aurora’s
    /// master user included. Literals are written for a session that reads backslashes as escapes (MySQL’s default);
    /// `setStatements(backslashEscapes:)` writes them for the session’s own `sql_mode`.
    public var setStatements: [String] { setStatements(backslashEscapes: true) }

    /// The same statements, with literals written for how the session reads backslashes: as escapes, or (with
    /// `NO_BACKSLASH_ESCAPES` in its `sql_mode`, which the server’s status flags report) as ordinary characters; and
    /// for MariaDB (`mariaDB`), whose time limit is `max_statement_time`.
    public func setStatements(backslashEscapes: Bool, mariaDB: Bool = false) -> [String] {
        var statements = ["SET autocommit = \(autocommit ? 1 : 0)"]
        if let isolationLevel { statements.append("SET SESSION TRANSACTION ISOLATION LEVEL " + isolationLevel.rawValue) }
        statements.append("SET sql_safe_updates = \(sqlSafeUpdates ? 1 : 0)")
        if let maxExecutionTimeMs {
            statements.append(mariaDB ? Self.mariaDBTimeLimit(maxExecutionTimeMs) : "SET max_execution_time = \(max(maxExecutionTimeMs, 0))")
        }
        statements.append("SET foreign_key_checks = \(foreignKeyChecks ? 1 : 0)")
        statements.append("SET unique_checks = \(uniqueChecks ? 1 : 0)")
        if let sqlMode { statements.append("SET sql_mode = " + Self.literal(sqlMode, backslashEscapes: backslashEscapes)) }
        if let timeZone { statements.append("SET time_zone = " + Self.literal(timeZone, backslashEscapes: backslashEscapes)) }
        return statements
    }

    /// MariaDB's time limit for a session's statements, every kind of statement, from milliseconds (0 for no limit):
    /// `max_statement_time` takes seconds, with a fraction.
    public static func mariaDBTimeLimit(_ milliseconds: Int) -> String {
        let limit = max(milliseconds, 0)
        let fraction = String(limit % 1000)
        return "SET max_statement_time = \(limit / 1000)." + String(repeating: "0", count: 3 - fraction.count) + fraction
    }

    /// A string literal: quotes doubled, and backslashes too when the session reads them as escapes (under
    /// `NO_BACKSLASH_ESCAPES` a doubled backslash would be two).
    private static func literal(_ text: String, backslashEscapes: Bool) -> String {
        MySQLQuoting.string(text, backslashEscapes: backslashEscapes)
    }

    private enum CodingKeys: String, CodingKey {
        case autocommit, isolationLevel, sqlSafeUpdates, maxExecutionTimeMs, foreignKeyChecks, uniqueChecks, sqlMode, timeZone
    }

    /// Settings missing from what was saved read as their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = MySQLSessionOptions()
        autocommit = try container.decodeIfPresent(Bool.self, forKey: .autocommit) ?? defaults.autocommit
        isolationLevel = try container.decodeIfPresent(MySQLIsolationLevel.self, forKey: .isolationLevel)
        sqlSafeUpdates = try container.decodeIfPresent(Bool.self, forKey: .sqlSafeUpdates) ?? defaults.sqlSafeUpdates
        maxExecutionTimeMs = try container.decodeIfPresent(Int.self, forKey: .maxExecutionTimeMs)
        foreignKeyChecks = try container.decodeIfPresent(Bool.self, forKey: .foreignKeyChecks) ?? defaults.foreignKeyChecks
        uniqueChecks = try container.decodeIfPresent(Bool.self, forKey: .uniqueChecks) ?? defaults.uniqueChecks
        sqlMode = try container.decodeIfPresent(String.self, forKey: .sqlMode)
        timeZone = try container.decodeIfPresent(String.self, forKey: .timeZone)
    }
}

// MARK: Errors

/// An error a MySQL server sent (its error number, SQLSTATE and message), or a statement’s time limit running out, as
/// PuggleDB’s MySQL client throws it. Runs gathered by `execute` throw the shared `RelationalStatementError` for a
/// statement’s error, so catch `any RelationalServerError` for both; `serverMessage.number` is the error number either
/// way.
public struct MySQLServerError: RelationalServerError, Hashable {
    /// MySQL’s error number: 1146 for a missing table, 1045 for a refused sign-in. Client-side errors use MySQL’s 2000s.
    public var code: Int
    /// The SQLSTATE: "42S02". "HY000" when the error has none of its own.
    public var sqlState: String
    /// The message as the server wrote it.
    public var message: String
    /// The statement ran out of time: `max_execution_time` (3024), or the client’s own limit, which it cancelled.
    public var isTimeout: Bool

    /// An error; `isTimeout` defaults to what the code says.
    public init(code: Int, sqlState: String = "HY000", message: String, isTimeout: Bool? = nil) {
        self.code = code
        self.sqlState = sqlState
        self.message = message
        self.isTimeout = isTimeout ?? Self.timeoutCodes.contains(code)
    }

    /// What the server said, as the shared layer shows it: the SQLSTATE as its code, the error number as its number.
    public var serverMessage: RelationalMessage {
        RelationalMessage(severity: .error, code: sqlState, number: code, message: message)
    }

    /// The message as the server wrote it.
    public var errorDescription: String? { message }

    /// The connection is gone: the server shut down or ended it (1053, 1152, 1184, 1927, 3169, 4031), or the client lost
    /// it (2006, 2013, 2055).
    public var isLostConnection: Bool { Self.lostConnectionCodes.contains(code) }

    /// A write refused because the server or the transaction is read-only (1290, 1792, 1836): an Aurora reader, or an
    /// old writer for a few seconds after a failover.
    public var isReadOnly: Bool { Self.readOnlyCodes.contains(code) }

    /// The account may not do it: a refused sign-in (1045, 1698, 3118), a database, table, column or routine it may not
    /// use (1044, 1142, 1143, 1370), or a privilege it lacks (1227, which Aurora’s master user gets for `SET GLOBAL`).
    public var isAccessDenied: Bool { Self.accessDeniedCodes.contains(code) }

    static let timeoutCodes: Set<Int> = [3024]
    static let lostConnectionCodes: Set<Int> = [1053, 1152, 1184, 1927, 2006, 2013, 2055, 3169, 4031]
    static let readOnlyCodes: Set<Int> = [1290, 1792, 1836]
    static let accessDeniedCodes: Set<Int> = [1044, 1045, 1142, 1143, 1227, 1370, 1698, 1873, 3118]

    /// What a write refused as read-only (1290 for the read-only option, 1792, 1836) means and what to do: the hint the
    /// client puts on those errors.
    public static let readOnlyAdvice = "The server takes only reads, so it refused the change. An Amazon Aurora reader is read-only (through the "
        + "cluster’s reader endpoint, a custom endpoint or the reader’s own), and so is the old writer for a few seconds after a failover: "
        + "connect through the cluster’s writer endpoint to change data."
}

// MARK: Coding

/// Kept as `{ "kind": "mysql" }`, `{ "kind": "auroraMySQL", "auroraVersion": "3.05.2" }` or `{ "kind": "mariaDB" }`.
extension MySQLFlavor: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, auroraVersion
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "auroraMySQL": self = .auroraMySQL(auroraVersion: try container.decodeIfPresent(String.self, forKey: .auroraVersion) ?? "")
        case "mariaDB": self = .mariaDB
        default: self = .mysql
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .mysql: try container.encode("mysql", forKey: .kind)
        case .auroraMySQL(let auroraVersion):
            try container.encode("auroraMySQL", forKey: .kind)
            try container.encode(auroraVersion, forKey: .auroraVersion)
        case .mariaDB: try container.encode("mariaDB", forKey: .kind)
        }
    }
}

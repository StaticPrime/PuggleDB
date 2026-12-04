import Foundation

/// A database with what’s in it: its defaults, how many of each kind of object it holds, and how big its tables are (by
/// the server’s cached statistics).
public struct MySQLDatabaseDetails: Hashable, Sendable {
    /// Its name, default character set, collation and encryption.
    public var info: MySQLDatabaseInfo
    /// Whether it’s read-only (`ALTER DATABASE … READ ONLY = 1`); nil when the server doesn’t have that (before 8.0.22).
    public var isReadOnly: Bool?
    public var tables: Int
    public var views: Int
    public var procedures: Int
    public var functions: Int
    public var triggers: Int
    public var events: Int
    /// The tables’ data and indexes, in bytes.
    public var dataLength: Int64
    public var indexLength: Int64

    public init(info: MySQLDatabaseInfo, isReadOnly: Bool? = nil, tables: Int = 0, views: Int = 0, procedures: Int = 0, functions: Int = 0, triggers: Int = 0,
                events: Int = 0, dataLength: Int64 = 0, indexLength: Int64 = 0) {
        self.info = info
        self.isReadOnly = isReadOnly
        self.tables = tables
        self.views = views
        self.procedures = procedures
        self.functions = functions
        self.triggers = triggers
        self.events = events
        self.dataLength = dataLength
        self.indexLength = indexLength
    }
}

extension MySQLCatalogReader {
    /// One database’s defaults, counts and sizes, read in one query. One that isn’t there throws MySQL’s “unknown database”
    /// error (1049).
    public func databaseDetails(_ name: String, session: any RelationalSession) async throws -> MySQLDatabaseDetails {
        let server = serverInfo(session)
        guard let row = try await session.query(Self.databaseDetailsSQL(name, server: server), in: "").mySQLCatalogRows.first else {
            throw MySQLCatalogErrors.missing("The database “\(name)”", number: 1049, code: "42000")
        }
        let info = MySQLDatabaseInfo(name: name, characterSet: row.optional("character_set") ?? "", collation: row.optional("collation") ?? "",
                                     encryption: row.optional("encryption"), isSystem: MySQLDatabaseInfo.isSystemDatabase(name))
        return MySQLDatabaseDetails(info: info, isReadOnly: Self.hasReadOnly(server) ? (row.optional("options") ?? "").uppercased().contains("READ ONLY=1") : nil,
                                    tables: row.int("table_count") ?? 0, views: row.int("view_count") ?? 0, procedures: row.int("procedure_count") ?? 0,
                                    functions: row.int("function_count") ?? 0, triggers: row.int("trigger_count") ?? 0, events: row.int("event_count") ?? 0,
                                    dataLength: row.int64("data_length") ?? 0, indexLength: row.int64("index_length") ?? 0)
    }

    /// Whether the server’s databases can be read-only (8.0.22).
    private static func hasReadOnly(_ server: MySQLServerInfo?) -> Bool {
        server.map { $0.isAtLeast(8, 0, 22) } ?? true
    }

    /// The query behind `databaseDetails`: each count filtered by the name itself, so it stays in the database’s own part of
    /// the dictionary.
    private static func databaseDetailsSQL(_ name: String, server: MySQLServerInfo?) -> String {
        let literal = MySQLCatalogText.literal(name)
        let encryption = server.map { $0.isAtLeast(8, 0, 16) } ?? true ? "s.DEFAULT_ENCRYPTION" : "NULL"
        let options = hasReadOnly(server) ? "(SELECT OPTIONS FROM information_schema.SCHEMATA_EXTENSIONS WHERE SCHEMA_NAME = \(literal))" : "NULL"
        // MariaDB’s system-versioned tables are tables, and its sequences neither tables nor views.
        let tables = isMariaDBServer(server) ? " AND TABLE_TYPE IN ('BASE TABLE', 'SYSTEM VERSIONED')" : " AND TABLE_TYPE = 'BASE TABLE'"
        let views = isMariaDBServer(server) ? " AND TABLE_TYPE IN ('VIEW', 'SYSTEM VIEW')" : " AND TABLE_TYPE <> 'BASE TABLE'"
        func count(_ table: String, _ column: String, _ filter: String = "") -> String {
            "(SELECT COUNT(*) FROM information_schema.\(table) WHERE \(column) = \(literal)\(filter))"
        }
        return """
            SELECT s.DEFAULT_CHARACTER_SET_NAME AS character_set, s.DEFAULT_COLLATION_NAME AS collation, \(encryption) AS encryption, \(options) AS options,
                   \(count("TABLES", "TABLE_SCHEMA", tables)) AS table_count,
                   \(count("TABLES", "TABLE_SCHEMA", views)) AS view_count,
                   \(count("ROUTINES", "ROUTINE_SCHEMA", " AND ROUTINE_TYPE = 'PROCEDURE'")) AS procedure_count,
                   \(count("ROUTINES", "ROUTINE_SCHEMA", " AND ROUTINE_TYPE = 'FUNCTION'")) AS function_count,
                   \(count("TRIGGERS", "TRIGGER_SCHEMA")) AS trigger_count,
                   \(count("EVENTS", "EVENT_SCHEMA")) AS event_count,
                   (SELECT COALESCE(SUM(DATA_LENGTH), 0) FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(literal)) AS data_length,
                   (SELECT COALESCE(SUM(INDEX_LENGTH), 0) FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(literal)) AS index_length
            FROM information_schema.SCHEMATA AS s WHERE s.SCHEMA_NAME = \(literal)
            """
    }
}

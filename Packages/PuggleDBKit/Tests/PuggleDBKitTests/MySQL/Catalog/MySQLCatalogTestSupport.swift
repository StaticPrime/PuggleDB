import Foundation
@testable import PuggleDBKit

// Shared by the MySQL catalog suites; add to it rather than writing another.

/// A scripted MySQL server for catalog tests: each run is answered by the first rule whose marker the SQL contains (in
/// the rule’s database, when it names one). A SET of the session’s settings succeeds, and anything else gets MySQL’s syntax
/// error, as a server refusing it would, so a test sees which query it forgot.
enum MySQLCatalogFake {
    /// One answer: the events for SQL that contains `marker`, optionally only in `database`.
    struct Rule: Sendable {
        var marker: String
        var database: String?
        var events: @Sendable (_ sql: String, _ database: String) throws -> [RelationalEvent]

        init(_ marker: String, in database: String? = nil, _ events: [RelationalEvent]) {
            self.marker = marker
            self.database = database
            self.events = { _, _ in events }
        }

        init(_ marker: String, in database: String? = nil, respond: @escaping @Sendable (_ sql: String, _ database: String) throws -> [RelationalEvent]) {
            self.marker = marker
            self.database = database
            events = respond
        }
    }

    /// MySQL 8.0.46, as the live 8.0 server reports itself.
    static let mysql80 = MySQLServerInfo(versionString: "8.0.46", sqlMode: "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION")
    /// MySQL 8.4.13.
    static let mysql84 = MySQLServerInfo(versionString: "8.4.13")
    /// Aurora MySQL 3.10.2 (MySQL 8.0.42).
    static let aurora3 = MySQLServerInfo(versionString: "8.0.42", flavor: .auroraMySQL(auroraVersion: "3.10.2"))

    /// A server of a given version.
    static func server(_ version: String) -> MySQLServerInfo {
        MySQLServerInfo(versionString: version)
    }

    /// A session that answers `rules`.
    static func session(server: MySQLServerInfo? = mysql80, defaultDatabase: String = "shop", rules: [Rule]) -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: server?.isAurora == true ? .auroraMySQL : .mySQL, dialect: MySQLDialect(server: server),
                                  serverDescription: server?.serverDescription ?? "MySQL", serverVersion: server?.versionString ?? "8.0.46",
                                  user: "admin", defaultDatabase: defaultDatabase,
                                  databases: [RelationalDatabase(name: "shop"), RelationalDatabase(name: "mysql", isSystem: true)]) { sql, _, database in
            for rule in rules where sql.contains(rule.marker) && (rule.database == nil || rule.database == database) {
                return try rule.events(sql, database)
            }
            return sql.hasPrefix("SET SESSION ") ? ok : error(1064, "Not scripted: \(sql.prefix(200))", sqlState: "42000")
        }
    }

    /// A MySQL error as the server sends one inside a run.
    static func error(_ number: Int, _ message: String, sqlState: String = "HY000") -> [RelationalEvent] {
        [.message(RelationalMessage(severity: .error, code: sqlState, number: number, message: message))]
    }

    /// A result set from named columns and rows of text (nil for NULL).
    static func rows(_ columns: [String], _ rows: [[String?]]) -> [RelationalEvent] {
        Scripted.resultSet(columns, rows)
    }

    /// A result set from rows given as dictionaries, its columns the union of their keys in first-seen order.
    static func table(_ rows: [[String: String?]], columns explicit: [String] = []) -> [RelationalEvent] {
        var columns = explicit
        for row in rows {
            for key in row.keys.sorted() where !columns.contains(key) { columns.append(key) }
        }
        return Scripted.resultSet(columns, rows.map { row in columns.map { row[$0] ?? nil } })
    }

    /// An empty result set.
    static func empty(_ columns: [String] = ["name"]) -> [RelationalEvent] {
        Scripted.resultSet(columns, [])
    }

    /// A count for a statement without rows (an ALTER, a SET).
    static let ok: [RelationalEvent] = [.rowsAffected(0, summary: "0 rows affected")]

    // MARK: Rows

    /// A row of `information_schema.COLUMNS` as `MySQLCatalogSQL.columns` names it.
    static func column(_ name: String, table: String = "orders", position: Int, type: String, dataType: String? = nil, nullable: Bool = true,
                       defaultValue: String? = nil, key: String = "", extra: String = "", collation: String? = nil, comment: String = "",
                       generation: String = "", srid: String? = nil) -> [String: String?] {
        ["table_name": table, "name": name, "position": String(position), "column_default": defaultValue, "is_nullable": nullable ? "YES" : "NO",
         "data_type": dataType ?? MySQLCatalogTypeNames.baseType(type), "column_type": type, "column_key": key, "extra": extra,
         "character_set": collation.map(MySQLCatalogTypeNames.characterSet(ofCollation:)), "collation": collation, "comment": comment,
         "generation_expression": generation, "srs_id": srid]
    }

    /// A row of `information_schema.STATISTICS` as `MySQLCatalogSQL.indexes` names it.
    static func indexPart(_ index: String, seq: Int = 1, column: String?, unique: Bool = false, collation: String? = "A", subPart: String? = nil,
                          type: String = "BTREE", visible: Bool = true, expression: String? = nil, comment: String = "") -> [String: String?] {
        ["index_name": index, "non_unique": unique ? "0" : "1", "seq": String(seq), "column_name": column, "collation": collation, "sub_part": subPart,
         "index_type": type, "is_visible": visible ? "YES" : "NO", "expression": expression, "comment": comment, "cardinality": "0"]
    }

    /// A row of `MySQLCatalogSQL.foreignKeys`.
    static func foreignKey(_ name: String, table: String = "orders", column: String, position: Int = 1, schema: String = "shop", referencedTable: String,
                           referencedColumn: String, update: String = "NO ACTION", delete: String = "NO ACTION") -> [String: String?] {
        ["table_name": table, "name": name, "column_name": column, "position": String(position), "referenced_schema": schema,
         "referenced_table": referencedTable, "referenced_column": referencedColumn, "update_rule": update, "delete_rule": delete]
    }

    /// A row of `MySQLCatalogSQL.objects`.
    static func object(_ name: String, type: String = "BASE TABLE", engine: String? = "InnoDB", rows: String? = "10", data: String? = "16384",
                       index: String? = "16384", options: String = "", comment: String = "") -> [String: String?] {
        ["name": name, "table_type": type, "engine": type == "BASE TABLE" ? engine : nil, "row_count": type == "BASE TABLE" ? rows : nil,
         "data_length": type == "BASE TABLE" ? data : nil, "index_length": type == "BASE TABLE" ? index : nil,
         "create_options": type == "BASE TABLE" ? options : nil, "comment": type == "BASE TABLE" ? comment : "VIEW"]
    }

    /// A `SHOW CREATE TABLE` reply.
    static func showCreateTable(_ name: String, _ text: String) -> [RelationalEvent] {
        rows(["Table", "Create Table"], [[name, text]])
    }

    /// A `SHOW CREATE VIEW` reply.
    static func showCreateView(_ name: String, _ text: String) -> [RelationalEvent] {
        rows(["View", "Create View", "character_set_client", "collation_connection"], [[name, text, "utf8mb4", "utf8mb4_0900_ai_ci"]])
    }

    /// A `SHOW CREATE PROCEDURE` or `FUNCTION` reply.
    static func showCreateRoutine(_ name: String, kind: String = "Procedure", _ text: String, sqlMode: String = "STRICT_TRANS_TABLES") -> [RelationalEvent] {
        rows([kind, "sql_mode", "Create \(kind)", "character_set_client", "collation_connection", "Database Collation"],
             [[name, sqlMode, text, "utf8mb4", "utf8mb4_0900_ai_ci", "utf8mb4_0900_ai_ci"]])
    }

    /// A `SHOW CREATE TRIGGER` reply.
    static func showCreateTrigger(_ name: String, _ text: String, sqlMode: String = "STRICT_TRANS_TABLES") -> [RelationalEvent] {
        rows(["Trigger", "sql_mode", "SQL Original Statement", "character_set_client", "collation_connection", "Database Collation", "Created"],
             [[name, sqlMode, text, "utf8mb4", "utf8mb4_0900_ai_ci", "utf8mb4_0900_ai_ci", "2026-12-01 10:00:00.00"]])
    }

    /// A `SHOW CREATE EVENT` reply.
    static func showCreateEvent(_ name: String, _ text: String, sqlMode: String = "STRICT_TRANS_TABLES") -> [RelationalEvent] {
        rows(["Event", "sql_mode", "time_zone", "Create Event", "character_set_client", "collation_connection", "Database Collation"],
             [[name, sqlMode, "SYSTEM", text, "utf8mb4", "utf8mb4_0900_ai_ci", "utf8mb4_0900_ai_ci"]])
    }
}

// MARK: A MySQL session

/// A `MySQLSession` over a scripted session: its profile, server facts and Aurora topology are what the test gives,
/// and every run goes to the scripted session. `refreshAurora()` puts `refreshed` in place (when set) and counts calls.
final class CatalogMySQLSession: MySQLSession, @unchecked Sendable {
    // Unchecked: `info`, `refreshes` and `refreshed` are only touched under `lock`.
    let base: ScriptedRelationalSession
    let profile: MySQLProfile
    let server: MySQLServerInfo
    private let lock = NSLock()
    private var info: AuroraInstanceInfo?
    private var refreshed: AuroraInstanceInfo?
    private var refreshes = 0

    init(base: ScriptedRelationalSession, profile: MySQLProfile = MySQLProfile(name: "Test", host: "db.example.com"), server: MySQLServerInfo,
         aurora: AuroraInstanceInfo? = nil, refreshed: AuroraInstanceInfo? = nil) {
        self.base = base
        self.profile = profile
        self.server = server
        info = aurora
        self.refreshed = refreshed
    }

    var refreshCount: Int { lock.withLock { refreshes } }

    var aurora: AuroraInstanceInfo? {
        get async { lock.withLock { info } }
    }

    func refreshAurora() async throws {
        lock.withLock {
            refreshes += 1
            if let refreshed { info = refreshed }
        }
    }

    func openConnection(database: String?) async throws -> any MySQLConnection {
        throw DatabaseError.connection(message: "The scripted session has no MySQL connections.")
    }

    var kind: DatabaseKind { base.kind }
    var dialect: any RelationalDialect { base.dialect }
    var serverDescription: String { base.serverDescription }
    var serverVersion: String { base.serverVersion }
    var user: String { base.user }
    var isReadOnly: Bool { base.isReadOnly }
    var defaultDatabase: String { base.defaultDatabase }

    func databases() async throws -> [RelationalDatabase] { try await base.databases() }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await base.withConnection(to: database, body)
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        try await base.openConnection(to: database)
    }

    func disconnect() async {
        await base.disconnect()
    }
}

// MARK: Running scripts in live tests

/// Splits a script PuggleDB wrote into its statements, honoring `DELIMITER` lines and skipping `--` comment lines: the
/// little the live tests need until the syntax layer’s splitter is there. Statements come back without their
/// delimiters.
enum MySQLCatalogScriptSplitter {
    static func statements(_ script: String) -> [String] {
        var statements: [String] = []
        var delimiter = ";"
        var current = ""
        for line in script.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if current.isEmpty, trimmed.hasPrefix("-- ") || trimmed == "--" || trimmed.isEmpty { continue }
            if current.isEmpty, trimmed.uppercased().hasPrefix("DELIMITER ") {
                delimiter = String(trimmed.dropFirst("DELIMITER ".count)).trimmingCharacters(in: .whitespaces)
                continue
            }
            current += (current.isEmpty ? "" : "\n") + line
            if current.trimmingCharacters(in: .whitespaces).hasSuffix(delimiter) {
                let statement = current.trimmingCharacters(in: .whitespacesAndNewlines)
                statements.append(String(statement.dropLast(delimiter.count)).trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
            }
        }
        let rest = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { statements.append(rest) }
        return statements
    }
}

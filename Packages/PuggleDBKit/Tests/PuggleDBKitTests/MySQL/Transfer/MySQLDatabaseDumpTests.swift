import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s dump: one consistent snapshot, the settings header and footer, definitions in an order they can be made in,
/// rows as exact multi-row INSERTs, DELIMITER blocks under each object’s own settings, and the options.
@Suite("MySQL dump", .timeLimit(.minutes(1)))
struct MySQLDatabaseDumpTests {
    /// A database as `information_schema` and the data SELECTs describe it.
    struct Server: Sendable {
        var databases: Set<String> = ["shop"]
        var tables: [(String, String)] = [("a_view", "VIEW"), ("b_view", "VIEW"), ("customers", "BASE TABLE"), ("orders", "BASE TABLE")]
        var columns: [(String, String, String, String)] = [
            ("customers", "id", "int", "auto_increment"), ("customers", "name", "varchar", ""),
            ("orders", "id", "int", ""), ("orders", "photo", "blob", ""), ("orders", "flags", "bit", ""), ("orders", "ratio", "float", ""),
            ("orders", "total", "decimal", ""), ("orders", "doubled", "decimal", "VIRTUAL GENERATED"), ("orders", "placed", "datetime", "INVISIBLE"),
        ]
        var keys: [(String, String)] = [("customers", "id"), ("orders", "id")]
        var viewUses: [(String, String)] = [("a_view", "b_view"), ("b_view", "orders")]
        var routines: [(String, String, String, String)] = [("total_of", "FUNCTION", "STRICT_TRANS_TABLES", "utf8mb4_0900_ai_ci"),
                                                           ("archive", "PROCEDURE", "ANSI_QUOTES", "utf8mb4_0900_ai_ci")]
        var triggers: [(String, String, String, String)] = [("orders_bi", "orders", "STRICT_TRANS_TABLES", "utf8mb4_0900_ai_ci"),
                                                           ("orders_bi2", "orders", "STRICT_TRANS_TABLES", "utf8mb4_0900_ai_ci")]
        var events: [(String, String, String, String)] = [("nightly", "", "utf8mb4_0900_ai_ci", "SYSTEM")]
        var rows: [String: [RelationalRow]] = [
            "customers": [["1", "O'Brien\\Sons\nLtd"], ["2", nil]],
            "orders": [["10", "0A0B", "101", "1.100000023841858", "12.50", "2026-12-01 10:00:00.123456"], ["11", "", "0", "-0.5", "0.00", nil]],
        ]
        /// The error a data SELECT fails with, by its number.
        var failingSelect: Int?
        /// Tables’ engines, where they aren’t InnoDB.
        var engines: [String: String] = [:]
        /// Every table’s rows, whatever its name and database; nil for `rows`.
        var anyRows: [RelationalRow]?
        /// Other databases’ tables and views, and which views of any database read which tables or views.
        var otherTables: [String: [(String, String)]] = [:]
        var otherViewUses: [[String?]] = []
        /// What SHOW CREATE answers, by what it’s asked (“TABLE `shop`.`orders`”).
        var shown: [String: [String?]] = [:]
        /// What a closer look at a table’s catalog is answered, before the dump’s own: a query that holds `marker` and names
        /// `table` gets `rows` (`MySQLLostText`’s, for a table whose statement has a “?”).
        var catalog: [(marker: String, table: String, columns: [String], rows: [[String?]])] = []

        /// The columns of a SHOW CREATE reply.
        private func shownColumns(_ index: Int, of key: String) -> String {
            let names: [String] = switch key.prefix(while: { $0 != " " }) {
            case "TABLE": ["Table", "Create Table"]
            case "VIEW": ["View", "Create View", "character_set_client", "collation_connection"]
            case "PROCEDURE": ["Procedure", "sql_mode", "Create Procedure"]
            case "FUNCTION": ["Function", "sql_mode", "Create Function"]
            case "TRIGGER": ["Trigger", "sql_mode", "SQL Original Statement"]
            default: ["Event", "sql_mode", "time_zone", "Create Event"]
            }
            return index < names.count ? names[index] : "c\(index)"
        }

        func respond(_ sql: String, _ loaded: [UInt8]?, _ database: String) throws -> [RelationalEvent] {
            func rows(_ list: [[String?]], _ names: [String]) -> [RelationalEvent] { Scripted.resultSet(names, list) }
            if let rule = catalog.first(where: { sql.contains($0.marker) && sql.contains(MySQLTransferSQL.literal($0.table)) }) { return rows(rule.rows, rule.columns) }
            if sql.contains("information_schema.SCHEMATA") {
                let name = databases.first { sql.contains(MySQLTransferSQL.literal($0)) }
                return rows(name.map { [[$0]] } ?? [], ["SCHEMA_NAME"])
            }
            if sql.hasPrefix("SHOW CREATE DATABASE") {
                let name = sql.components(separatedBy: "`")[1]
                return rows([[name, "CREATE DATABASE /*!32312 IF NOT EXISTS*/ `\(name)` /*!40100 DEFAULT CHARACTER SET utf8mb4 */"]], ["Database", "Create Database"])
            }
            if sql.contains("information_schema.TABLES"), let quoted = sql.components(separatedBy: "'").dropFirst().first, let others = otherTables[quoted] {
                return rows(others.map { [$0.0, $0.1, "InnoDB"] }, ["TABLE_NAME", "TABLE_TYPE", "ENGINE"])
            }
            if sql.contains("information_schema.TABLES") {
                return rows(tables.map { [$0.0, $0.1, $0.1 == "VIEW" ? nil : engines[$0.0] ?? "InnoDB"] }, ["TABLE_NAME", "TABLE_TYPE", "ENGINE"])
            }
            if sql.contains("information_schema.ENGINES") { return rows([["MyISAM"], ["MEMORY"], ["CSV"]], ["ENGINE"]) }
            if sql.contains("information_schema.COLUMNS") { return rows(columns.map { [$0.0, $0.1, $0.2, $0.3] }, ["TABLE_NAME", "COLUMN_NAME", "DATA_TYPE", "EXTRA"]) }
            if sql.contains("information_schema.STATISTICS") { return rows(keys.map { [$0.0, $0.1] }, ["TABLE_NAME", "COLUMN_NAME"]) }
            if sql.contains("VIEW_TABLE_USAGE") {
                let uses = viewUses.map { ["shop", $0.0, "shop", $0.1] } + otherViewUses
                return rows(uses, ["VIEW_SCHEMA", "VIEW_NAME", "TABLE_SCHEMA", "TABLE_NAME"])
            }
            if let shown = shown.first(where: { sql == "SHOW CREATE " + $0.key }) { return rows([shown.value], shown.value.indices.map { shownColumns($0, of: shown.key) }) }
            if sql.contains("information_schema.ROUTINES") { return rows(routines.map { [$0.0, $0.1, $0.2, $0.3] }, ["ROUTINE_NAME", "ROUTINE_TYPE", "SQL_MODE", "COLLATION_CONNECTION"]) }
            if sql.contains("information_schema.TRIGGERS") {
                return rows(triggers.map { [$0.0, $0.1, $0.2, $0.3] }, ["TRIGGER_NAME", "EVENT_OBJECT_TABLE", "SQL_MODE", "COLLATION_CONNECTION"])
            }
            if sql.contains("information_schema.EVENTS") { return rows(events.map { [$0.0, $0.1, $0.2, $0.3] }, ["EVENT_NAME", "SQL_MODE", "COLLATION_CONNECTION", "TIME_ZONE"]) }
            if let anyRows, sql.hasPrefix("SELECT CAST(`id`") { return rows(anyRows, ["id"]) }
            if sql.hasPrefix("SELECT "), let table = rowsTable(sql) {
                if let failingSelect { return [.message(MySQLTransferTest.error("Table definition has changed, please retry transaction", number: failingSelect, state: "HY000"))] }
                let list = self.rows[table] ?? []
                return rows(list, (0..<(list.first?.count ?? 0)).map { "c\($0)" })
            }
            return [Scripted.affected(0)]
        }

        private func rowsTable(_ sql: String) -> String? {
            guard let range = sql.range(of: " FROM `shop`.`") else { return nil }
            return String(sql[range.upperBound...].prefix { $0 != "`" })
        }
    }

    /// Definitions as the scripting would give them, DEFINER clauses and a trigger’s FOLLOWS included.
    static let definitions = FixedDumpDefinitions(statements: [
        "shop.customers": ["CREATE TABLE `customers` (\n  `id` int NOT NULL AUTO_INCREMENT,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB"],
        "shop.orders": ["CREATE TABLE `orders` (`id` int NOT NULL, PRIMARY KEY (`id`))", "ALTER TABLE `orders` ADD CONSTRAINT `fk` FOREIGN KEY (`id`) REFERENCES `customers` (`id`)"],
        "shop.total_of": ["CREATE DEFINER=`admin`@`%` FUNCTION `total_of`(n int) RETURNS int DETERMINISTIC BEGIN RETURN n * 2; END"],
        "shop.archive": ["CREATE DEFINER=`admin`@`%` PROCEDURE `archive`() SELECT \"done\""],
        "shop.a_view": ["CREATE ALGORITHM=UNDEFINED DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW `a_view` AS select 1 AS `one` from `b_view`"],
        "shop.b_view": ["CREATE ALGORITHM=UNDEFINED DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW `b_view` AS select `id` from `orders`"],
        "shop.orders_bi": ["CREATE DEFINER=`admin`@`%` TRIGGER `orders_bi` BEFORE INSERT ON `orders` FOR EACH ROW SET NEW.total = 1"],
        "shop.orders_bi2": ["CREATE DEFINER=`admin`@`%` TRIGGER `orders_bi2` BEFORE INSERT ON `orders` FOR EACH ROW FOLLOWS `orders_bi` BEGIN SET NEW.total = 2; END"],
        "shop.nightly": ["CREATE DEFINER=`admin`@`%` EVENT `nightly` ON SCHEDULE EVERY 1 DAY STARTS '2026-12-01 03:00:00' DO DELETE FROM `orders`"],
    ])

    static let now = Date(timeIntervalSince1970: 1_796_000_000)

    /// Dumps with the test server, returning the script and the report.
    static func dump(_ scope: RelationalDumpScope = .database("shop"), options: MySQLDatabaseDumpOptions = MySQLDatabaseDumpOptions(), server: Server = Server(),
                     stop: TransferStopSignal = TransferStopSignal(), session: ScriptedMySQLTransferSession? = nil) async throws -> (script: String?, report: TransferReport) {
        try await RelationalTransferTest.withFolder { folder in
            let file = folder.appendingPathComponent("shop.sql")
            let session = session ?? ScriptedMySQLTransferSession { sql, loaded, database in try server.respond(sql, loaded, database) }
            let report = try await MySQLDatabaseDump(scope: scope, options: options, file: file).run(session: session, definitions: definitions, now: now, stop: stop,
                                                                                                progress: { _ in })
            return (try? String(contentsOf: file, encoding: .utf8), report)
        }
    }

    /// Where `part` first appears in `text` (the end when it doesn’t).
    static func position(_ part: String, in text: String) -> Int {
        text.range(of: part).map { text.distance(from: text.startIndex, to: $0.lowerBound) } ?? Int.max
    }

    @Test("A database’s dump reads every table from one consistent snapshot on a connection of its own, and puts the session’s settings back at the end: catches tables read at different moments, or a restore that leaves FOREIGN_KEY_CHECKS off")
    func snapshotAndSettings() async throws {
        let server = Server()
        let session = ScriptedMySQLTransferSession { sql, loaded, database in try server.respond(sql, loaded, database) }
        let (script, report) = try await Self.dump(session: session)
        let text = try #require(script)
        let dedicated = try #require(session.connections.first { $0.isDedicated }?.connection)
        // The isolation level is for the next transaction only, so nothing comes between it and the start.
        // Names come quoted with backticks and times in UTC, whatever the session’s own settings.
        #expect(Array(dedicated.sentSQL.prefix(3)) == ["SET SESSION sql_mode = '', time_zone = '+00:00', sql_quote_show_create = 1",
                                                       "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY"])
        #expect(dedicated.sentSQL.filter { $0.hasPrefix("SELECT HEX") || $0.hasPrefix("SELECT CAST") }.count == 2)
        #expect(dedicated.sentSQL.last == "COMMIT" && dedicated.isClosed)
        #expect(text.hasPrefix("-- PuggleDB dump of `shop`: definitions and rows\n-- From MySQL 8.0.42, read from one consistent snapshot at 2026-11-30 "))
        for line in ["SET NAMES utf8mb4;", "SET @puggledb_dump_time_zone = @@time_zone, time_zone = '+00:00';", "SET @puggledb_dump_unique_checks = @@unique_checks, unique_checks = 0;",
                     "SET @puggledb_dump_foreign_key_checks = @@foreign_key_checks, foreign_key_checks = 0;",
                     "SET @puggledb_dump_sql_mode = @@sql_mode, sql_mode = 'NO_AUTO_VALUE_ON_ZERO';"] {
            #expect(text.contains(line + "\n"), "\(line)")
        }
        #expect(text.hasSuffix("SET sql_notes = @puggledb_dump_sql_notes;\n\n-- The dump ends here.\n"))
        #expect(text.contains("SET foreign_key_checks = @puggledb_dump_foreign_key_checks;\nSET unique_checks = @puggledb_dump_unique_checks;"))
        #expect(report.documents == 9 && report.output != nil && !report.wasStopped && report.notes.isEmpty)
        #expect(report.parts == [TransferReport.Part(name: "shop.customers", documents: 2), TransferReport.Part(name: "shop.orders", documents: 2)])
    }

    @Test("Objects come in an order they can be made in: tables with their rows, functions before procedures, each view after the views it reads, triggers after every table’s rows, events last: catches a restore that fails on a view or fires a trigger on dumped rows")
    func order() async throws {
        let text = try #require(try await Self.dump().script)
        let marks = ["CREATE TABLE `customers`", "INSERT INTO `customers`", "CREATE TABLE `orders`", "INSERT INTO `orders`", "FUNCTION `total_of`", "PROCEDURE `archive`",
                     "VIEW `b_view`", "VIEW `a_view`", "TRIGGER `orders_bi` ", "TRIGGER `orders_bi2`", "EVENT `nightly`"]
        let positions = marks.map { Self.position($0, in: text) }
        #expect(positions == positions.sorted() && !positions.contains(Int.max))
        #expect(text.contains("ALTER TABLE `orders` ADD CONSTRAINT `fk` FOREIGN KEY (`id`) REFERENCES `customers` (`id`);\n"))
    }

    @Test("Rows are exact literals the server wrote: numbers bare, text escaped, bytes and spatial values as hex, BIT values as b'…', NULL, the FLOAT as the double it holds, generated columns left out and invisible ones kept: catches a value that restores as something else")
    func rows() async throws {
        let server = Server()
        let session = ScriptedMySQLTransferSession { sql, loaded, database in try server.respond(sql, loaded, database) }
        let text = try #require(try await Self.dump(session: session).script)
        #expect(text.contains("INSERT INTO `customers` (`id`,`name`) VALUES (1,'O''Brien\\\\Sons\\nLtd'),(2,NULL);\n"))
        #expect(text.contains("INSERT INTO `orders` (`id`,`photo`,`flags`,`ratio`,`total`,`placed`) VALUES (10,0x0A0B,b'101',1.100000023841858,12.50,'2026-12-01 10:00:00.123456'),"
            + "(11,'',b'0',-0.5,0.00,NULL);\n"))
        let select = try #require(session.sentSQL.first { $0.contains("FROM `shop`.`orders`") })
        #expect(select == "SELECT CAST(`id` AS CHAR), HEX(`photo`), BIN(CAST(`flags` AS UNSIGNED)), CAST(`ratio` + 0e0 AS CHAR), CAST(`total` AS CHAR), "
            + "CAST(`placed` AS CHAR) FROM `shop`.`orders` ORDER BY `id`")
    }

    @Test("Routines, triggers and events go between DELIMITER lines under the sql_mode, collation and time zone they were made with, without DEFINER or FOLLOWS: catches a body split at its semicolons, an ANSI_QUOTES routine made under another mode, or a restore only the definer can run")
    func routines() async throws {
        let text = try #require(try await Self.dump().script)
        #expect(text.contains("""
            SET SESSION sql_mode = 'STRICT_TRANS_TABLES', collation_connection = 'utf8mb4_0900_ai_ci';
            DELIMITER ;;
            CREATE FUNCTION `total_of`(n int) RETURNS int DETERMINISTIC BEGIN RETURN n * 2; END;;
            DELIMITER ;
            SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO', collation_connection = @puggledb_dump_collation_connection;

            """))
        #expect(text.contains("SET SESSION sql_mode = 'ANSI_QUOTES', collation_connection = 'utf8mb4_0900_ai_ci';\nDELIMITER ;;\nCREATE PROCEDURE `archive`() SELECT \"done\";;\n"))
        #expect(text.contains("CREATE TRIGGER `orders_bi2` BEFORE INSERT ON `orders` FOR EACH ROW BEGIN SET NEW.total = 2; END;;"))
        #expect(text.contains("SET SESSION sql_mode = '', collation_connection = 'utf8mb4_0900_ai_ci', time_zone = 'SYSTEM';\nDELIMITER ;;\nCREATE EVENT `nightly`"))
        #expect(text.contains("SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO', collation_connection = @puggledb_dump_collation_connection, time_zone = '+00:00';"))
        #expect(text.contains("CREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `b_view` AS select `id` from `orders`;\n"))
        #expect(!text.contains("DEFINER=`admin`"))
        let kept = try #require(try await Self.dump(options: MySQLDatabaseDumpOptions(keepsDefiners: true)).script)
        #expect(kept.contains("CREATE DEFINER=`admin`@`%` FUNCTION `total_of`"))
    }

    @Test("The options drop what’s there first, make the database and use it, or write only definitions or only rows: catches a restore that fails over an existing table or lands in the wrong database")
    func options() async throws {
        let dropping = try #require(try await Self.dump(options: MySQLDatabaseDumpOptions(dropsExisting: true, createsDatabase: true)).script)
        #expect(dropping.contains("CREATE DATABASE /*!32312 IF NOT EXISTS*/ `shop` /*!40100 DEFAULT CHARACTER SET utf8mb4 */;\nUSE `shop`;\n"))
        #expect(dropping.contains("DROP TABLE IF EXISTS `customers`;\nCREATE TABLE `customers`"))
        #expect(dropping.contains("DROP FUNCTION IF EXISTS `total_of`;\nSET SESSION") && dropping.contains("DROP VIEW IF EXISTS `a_view`;")
            && dropping.contains("DROP TRIGGER IF EXISTS `orders_bi`;") && dropping.contains("DROP EVENT IF EXISTS `nightly`;"))
        let schema = try #require(try await Self.dump(options: MySQLDatabaseDumpOptions(data: .none)).script)
        #expect(!schema.contains("INSERT INTO") && schema.contains("CREATE TABLE `orders`"))
        let (rowsOnly, report) = try await Self.dump(options: MySQLDatabaseDumpOptions(data: .dataOnly))
        let text = try #require(rowsOnly)
        #expect(text.contains("INSERT INTO `orders`") && !text.contains("CREATE ") && !text.contains("DELIMITER ;;"))
        #expect(report.documents == 2)
        let shared = MySQLDatabaseDumpOptions(RelationalScriptOptions(includeUse: true, checkExistence: true, includeTriggers: false, includeOwner: true, data: .none, rowsPerInsert: 50))
        #expect(shared == MySQLDatabaseDumpOptions(data: .none, dropsExisting: true, createsDatabase: true, includesTriggers: false, keepsDefiners: true, rowsPerInsert: 50))
    }

    @Test("A name that holds a line break (any kind) can’t end the comments it’s written in: the script’s only statements are the dump’s own: catches a table named `x⏎DROP DATABASE prod;#` that drops it when the dump is restored")
    func namesInComments() async throws {
        for lineBreak in ["\n", "\r", "\r\n", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}"] {
            let table = "x\(lineBreak)DROP DATABASE prod;#"
            let database = "d\(lineBreak)DROP DATABASE prod;#"
            var server = Server()
            server.databases = [database]
            server.tables = [(table, "BASE TABLE"), ("v\(lineBreak)DROP DATABASE prod;#", "VIEW")]
            server.columns = [(table, "id", "int", "")]
            server.keys = []
            server.viewUses = []
            server.routines = [("r\(lineBreak)DROP DATABASE prod;#", "PROCEDURE", "", "utf8mb4_0900_ai_ci")]
            server.triggers = [("t\(lineBreak)DROP DATABASE prod;#", table, "", "utf8mb4_0900_ai_ci")]
            server.events = [("e\(lineBreak)DROP DATABASE prod;#", "", "utf8mb4_0900_ai_ci", "SYSTEM")]
            server.anyRows = [["1"]]
            let answering = server
            let session = ScriptedMySQLTransferSession { sql, loaded, database in try answering.respond(sql, loaded, database) }
            let script = try await RelationalTransferTest.withFolder { folder -> String in
                let file = folder.appendingPathComponent("dump.sql")
                // Definitions that can’t hold the break themselves.
                _ = try await MySQLDatabaseDump(scope: .database(database), file: file).run(session: session, definitions: OneDumpDefinition(), now: Self.now,
                                                                                           stop: TransferStopSignal(), progress: { _ in })
                return try String(contentsOf: file, encoding: .utf8)
            }
            let statements = try MySQLDialect(server: nil).batches(in: script).map { MySQLTransferSQL.trimmedStatement($0.text) }
            #expect(!statements.contains { MySQLTransferSQL.firstWord(of: $0) == "DROP" }, "\(lineBreak.unicodeScalars.map(\.value)): \(statements)")
            #expect(script.contains("-- Database `d ") && script.contains("-- Rows of `x "))
            #expect(statements.contains { $0.contains("INSERT INTO `x\(lineBreak)DROP DATABASE prod;#`") }, "\(statements)")
        }
    }

    @Test("INSERT statements hold at most rowsPerInsert rows and about maxStatementBytes, a bigger row a statement of its own: catches a statement bigger than max_allowed_packet")
    func statementSizes() async throws {
        var server = Server()
        server.rows["customers"] = (1...5).map { [String($0), String(repeating: "n", count: $0 == 3 ? 300 : 10)] }
        let few = try #require(try await Self.dump(options: MySQLDatabaseDumpOptions(rowsPerInsert: 2), server: server).script)
        #expect(few.components(separatedBy: "INSERT INTO `customers`").count - 1 == 3)
        let small = try #require(try await Self.dump(options: MySQLDatabaseDumpOptions(maxStatementBytes: 120), server: server).script)
        let inserts = small.components(separatedBy: "\n").filter { $0.hasPrefix("INSERT INTO `customers`") }
        #expect(inserts.count == 3 && inserts.contains { $0.utf8.count > 300 } && inserts.filter { $0.utf8.count <= 120 }.count == 2)
    }

    @Test("A dump whose task is cancelled while a table’s rows are read leaves no file: catches a dump without its last table’s rows that looks whole")
    func cancelled() async throws {
        /// Cancels the dump’s own task once it has the table’s definition, so its rows’ stream ends at once, without an error.
        struct CancellingDefinition: MySQLDatabaseDumpDefinitions {
            func statements(for object: MySQLDatabaseDumpObject, on connection: any RelationalConnection) async throws -> [String] {
                withUnsafeCurrentTask { $0?.cancel() }
                return ["CREATE TABLE `customers` (`id` int)"]
            }
        }
        var server = Server()
        server.tables = [("customers", "BASE TABLE")]
        (server.viewUses, server.routines, server.triggers, server.events) = ([], [], [], [])
        let answering = server
        let session = ScriptedMySQLTransferSession { sql, loaded, database in try answering.respond(sql, loaded, database) }
        try await RelationalTransferTest.withFolder { folder in
            let file = folder.appendingPathComponent("shop.sql")
            let dump = Task {
                try await MySQLDatabaseDump(scope: .database("shop"), file: file).run(session: session, definitions: CancellingDefinition(), now: Self.now,
                                                                                     stop: TransferStopSignal(), progress: { _ in })
            }
            await #expect(throws: CancellationError.self) { _ = try await dump.value }
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(left.isEmpty, "\(left)")
        }
    }

    @Test("A stopped dump leaves no file and says it stopped: catches half a dump that looks whole")
    func stop() async throws {
        let stop = TransferStopSignal()
        stop.stop()
        let (script, report) = try await Self.dump(stop: stop)
        #expect(script == nil && report.wasStopped && report.output == nil)
    }

    @Test("Chosen tables come with their triggers but no routines or events, and a missing one fails the dump: catches a dump of two tables that drags in the whole database")
    func chosenObjects() async throws {
        let (script, report) = try await Self.dump(.objects([MySQLTransferTest.orders]))
        let text = try #require(script)
        #expect(text.contains("CREATE TABLE `orders`") && !text.contains("CREATE TABLE `customers`") && text.contains("TRIGGER `orders_bi`"))
        #expect(!text.contains("FUNCTION") && !text.contains("EVENT") && !text.contains("VIEW"))
        #expect(report.documents == 3)
        await #expect(throws: TransferError("shop.gone isn’t there, so it can’t be dumped.")) {
            _ = try await Self.dump(.objects([RelationalObjectRef(database: "shop", schema: "", name: "gone")]))
        }
    }

    @Test("Several databases each get CREATE DATABASE and USE; a database that isn’t there, or holds nothing, fails with a sentence: catches every database restored into one")
    func databases() async throws {
        var server = Server()
        server.databases = ["shop", "blog"]
        let text = try #require(try await Self.dump(.schemas(database: "", ["shop", "blog"]), server: server).script)
        #expect(Self.position("USE `shop`;", in: text) < Self.position("USE `blog`;", in: text) && text.contains("CREATE DATABASE /*!32312 IF NOT EXISTS*/ `blog`"))
        await #expect(throws: TransferError("The database “gone” isn’t there, so it can’t be dumped.")) {
            _ = try await Self.dump(.database("gone"))
        }
        var empty = Server()
        empty.tables = []
        empty.routines = []
        empty.events = []
        await #expect(throws: TransferError("There’s nothing to dump: “shop” holds no tables, views, routines, triggers or events.")) {
            _ = try await Self.dump(server: empty)
        }
    }

    @Test("Two databases whose names differ only in how an accent is written (MySQL keeps both) are dumped each with its own CREATE DATABASE and USE, and the dump’s connection moves to each: catches the second left out, or its objects read and restored in the first")
    func databasesWrittenTwoWays() async throws {
        let composed = "caf" + "\u{E9}", decomposed = "caf" + "e" + "\u{301}"
        let session = ScriptedMySQLTransferSession { sql, _, _ in
            func rows(_ list: [[String?]], _ names: [String]) -> [RelationalEvent] { Scripted.resultSet(names, list) }
            if sql.contains("information_schema.SCHEMATA") {
                let named = [composed, decomposed].filter { Data(sql.utf8).range(of: Data(MySQLTransferSQL.literal($0).utf8)) != nil }
                return rows(named.map { [$0] }, ["SCHEMA_NAME"])
            }
            if sql.hasPrefix("SHOW CREATE DATABASE") {
                let name = sql.components(separatedBy: "`")[1]
                return rows([[name, "CREATE DATABASE `\(name)`"]], ["Database", "Create Database"])
            }
            if sql.contains("information_schema.TABLES") { return rows([["pugs", "BASE TABLE", "InnoDB"]], ["TABLE_NAME", "TABLE_TYPE", "ENGINE"]) }
            if sql.contains("information_schema.COLUMNS") { return rows([["pugs", "id", "int", ""]], ["TABLE_NAME", "COLUMN_NAME", "DATA_TYPE", "EXTRA"]) }
            if sql.contains("information_schema.STATISTICS") { return rows([["pugs", "id"]], ["TABLE_NAME", "COLUMN_NAME"]) }
            for list in ["information_schema.ENGINES", "VIEW_TABLE_USAGE", "information_schema.ROUTINES", "information_schema.TRIGGERS", "information_schema.EVENTS"]
            where sql.contains(list) {
                return rows([], ["NAME"])
            }
            return [Scripted.affected(0)]
        }
        let script = try await RelationalTransferTest.withFolder { folder in
            let file = folder.appendingPathComponent("two.sql")
            _ = try await MySQLDatabaseDump(scope: .schemas(database: "", [composed, decomposed]), options: MySQLDatabaseDumpOptions(data: .none), file: file)
                .run(session: session, definitions: OneDumpDefinition(), now: Self.now, stop: TransferStopSignal(), progress: { _ in })
            return try Data(contentsOf: file)
        }
        for name in [composed, decomposed] {
            #expect(script.range(of: Data(("CREATE DATABASE `" + name + "`").utf8)) != nil, "\(name.unicodeScalars.count) scalars: no CREATE DATABASE")
            #expect(script.range(of: Data(("USE `" + name + "`;").utf8)) != nil, "\(name.unicodeScalars.count) scalars: no USE in the script")
            #expect(session.sentSQL.contains { $0.utf8.elementsEqual(("USE `" + name + "`").utf8) }, "\(name.unicodeScalars.count) scalars: the connection never moved there")
        }
    }

    @Test("A table changed while the dump reads it fails the dump with a sentence and leaves no file: catches a raw “retry transaction”")
    func changedTable() async throws {
        var server = Server()
        server.failingSelect = 1412
        await #expect(throws: TransferError("shop.customers changed while the dump was reading, so its rows can’t be read from the dump’s snapshot. "
                                            + "Dump again when no one is changing its structure.")) {
            _ = try await Self.dump(server: server)
        }
        server.failingSelect = 1146
        await #expect(throws: TransferError("shop.customers was dropped or renamed while the dump was reading. Dump again when no one is changing what’s dumped.")) {
            _ = try await Self.dump(server: server)
        }
    }

    @Test("The report names the tables the snapshot can’t hold, whose engines have no transactions, and asks about engines only when a table has another than InnoDB: catches a dump that claims one moment for MyISAM rows")
    func tablesOutsideTheSnapshot() async throws {
        var server = Server()
        server.engines = ["customers": "MyISAM"]
        #expect(try await Self.dump(server: server).report.notes == [
            "The dump’s snapshot doesn’t hold shop.customers, as MyISAM tables have no snapshots: its rows are as they were when it was read, not at the moment the other tables’ are.",
        ])
        server.engines["orders"] = "MEMORY"
        #expect(try await Self.dump(server: server).report.notes.first?.hasPrefix("The dump’s snapshot doesn’t hold shop.customers and shop.orders, as MyISAM and MEMORY tables") == true)
        // Definitions alone read no rows.
        #expect(try await Self.dump(options: MySQLDatabaseDumpOptions(data: .none), server: server).report.notes.isEmpty)
        server.engines = ["customers": "InnoDB", "orders": "ndbcluster"]
        #expect(try await Self.dump(server: server).report.notes.isEmpty)
        let answering = Server()
        let session = ScriptedMySQLTransferSession { sql, loaded, database in try answering.respond(sql, loaded, database) }
        _ = try await Self.dump(session: session)
        #expect(!session.sentSQL.contains { $0.contains("information_schema.ENGINES") })
    }

    @Test("The shared dump job hands a MySQL session’s dump to MySQL’s, which takes each object’s statement from SHOW CREATE on its own connection: catches a MySQL dump written as Generate Scripts, or in the connection’s own sql_mode")
    func sharedJob() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = MySQLTransferTestDialect()
            var server = Server()
            server.shown = ["TABLE `shop`.`orders`": ["orders", "CREATE TABLE `orders` (`id` int)"],
                            "TRIGGER `shop`.`orders_bi`": ["orders_bi", "ANSI_QUOTES",
                                                           "CREATE DEFINER=`admin`@`%` TRIGGER `orders_bi` BEFORE INSERT ON `orders` FOR EACH ROW BEGIN SET NEW.id = 1; END"]]
            server.tables = [("orders", "BASE TABLE")]
            server.columns = [("orders", "id", "int", "")]
            server.rows = ["orders": [["1"]]]
            server.triggers = [("orders_bi", "orders", "", "")]
            server.routines = []
            server.events = []
            let answering = server
            let session = ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, database in try answering.respond(sql, loaded, database) }
            let file = folder.appendingPathComponent("shop.sql")
            let report = try await RelationalDumpJob(scope: .database("shop"), file: file).run(session: session)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(report.documents == 2)
            #expect(text.contains("\n-- Table `orders`\nCREATE TABLE `orders` (`id` int);\n\n-- Rows of `orders`\nINSERT INTO `orders` (`id`) VALUES (1);\n"))
            #expect(text.contains("SET SESSION sql_mode = '';\nDELIMITER ;;\nCREATE TRIGGER `orders_bi` BEFORE INSERT ON `orders` FOR EACH ROW BEGIN SET NEW.id = 1; END;;\nDELIMITER ;\n"))
            #expect(!text.contains("USE `shop`") && !text.contains("DEFINER"))
            #expect(dialect.scripts.targets.isEmpty && session.connections.count == 1)
        }
    }

    @Test("A table whose emoji MySQL gives back as question marks has a comment above its CREATE saying where, after its DROP, and its rows follow; one with real question marks has none, and only tables whose statements have a “?” are looked at closer: catches a dump that restores “?” where emoji were without a word")
    func lostEmoji() async throws {
        var server = Server()
        server.tables = [("calm", "BASE TABLE"), ("faces", "BASE TABLE"), ("plain", "BASE TABLE")]
        server.columns = [("calm", "id", "int", ""), ("faces", "id", "int", ""), ("faces", "a", "varchar", ""), ("plain", "id", "int", ""), ("plain", "w", "varchar", "")]
        server.keys = [("calm", "id"), ("faces", "id"), ("plain", "id")]
        server.viewUses = []
        server.routines = []
        server.triggers = []
        server.events = []
        server.rows = ["calm": [["3"]], "faces": [["1", "a"]], "plain": [["2", "why?"]]]
        server.shown = [
            "TABLE `shop`.`calm`": ["calm", "CREATE TABLE `calm` (\n  `id` int NOT NULL,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB"],
            "TABLE `shop`.`faces`": ["faces", """
                CREATE TABLE `faces` (
                  `id` int NOT NULL,
                  `a` varchar(40) DEFAULT NULL,
                  `g` varchar(80) GENERATED ALWAYS AS (concat(`a`,_utf8mb4'????')) VIRTUAL,
                  PRIMARY KEY (`id`),
                  CONSTRAINT `ck` CHECK ((`a` <> _utf8mb4'????'))
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """],
            "TABLE `shop`.`plain`": ["plain", "CREATE TABLE `plain` (\n  `id` int NOT NULL,\n  `w` varchar(10) DEFAULT 'why?',\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB"],
        ]
        let columns = ["table_name", "name", "position", "column_default", "is_nullable", "data_type", "column_type", "column_key", "extra", "character_set", "collation",
                       "comment", "generation_expression", "srs_id"]
        server.catalog = [
            ("GENERATION_EXPRESSION AS generation_expression", "faces", columns,
             [["faces", "id", "1", nil, "NO", "int", "int", "PRI", "", nil, nil, "", "", nil],
              ["faces", "a", "2", nil, "YES", "varchar", "varchar(40)", "", "", "utf8mb4", "utf8mb4_0900_ai_ci", "", "", nil],
              ["faces", "g", "3", nil, "YES", "varchar", "varchar(80)", "", "VIRTUAL GENERATED", "utf8mb4", "utf8mb4_0900_ai_ci", "", "concat(`a`,_utf8mb4\\'\u{F0}\\')", nil]]),
            ("information_schema.CHECK_CONSTRAINTS", "faces", ["name", "enforced", "check_clause"], [["ck", "YES", "(`a` <> _utf8mb4\\'\u{F0}\\')"]]),
            ("GENERATION_EXPRESSION AS generation_expression", "plain", columns,
             [["plain", "id", "1", nil, "NO", "int", "int", "PRI", "", nil, nil, "", "", nil],
              ["plain", "w", "2", "why?", "YES", "varchar", "varchar(10)", "", "", "utf8mb4", "utf8mb4_0900_ai_ci", "", "", nil]]),
        ]
        let answering = server
        let session = ScriptedMySQLTransferSession { sql, loaded, database in try answering.respond(sql, loaded, database) }
        let (script, report) = try await RelationalTransferTest.withFolder { folder -> (String, TransferReport) in
            let file = folder.appendingPathComponent("faces.sql")
            let report = try await MySQLDatabaseDump(scope: .database("shop"), options: MySQLDatabaseDumpOptions(dropsExisting: true), file: file).run(session: session)
            return (try String(contentsOf: file, encoding: .utf8), report)
        }
        let note = "-- MySQL gave back the emoji in “g”’s expression and the check “ck” as question marks: type them again before restoring the dump.\n"
        #expect(script.contains("\n-- Table `faces`\nDROP TABLE IF EXISTS `faces`;\n" + note + "CREATE TABLE `faces` (\n"), "\(script)")
        #expect(script.components(separatedBy: "-- MySQL gave back").count == 2 && script.contains("INSERT INTO `faces` "), "\(script)")
        #expect(script.contains("\n-- Table `plain`\nDROP TABLE IF EXISTS `plain`;\nCREATE TABLE `plain` (") && script.contains("\n-- Table `calm`\nDROP TABLE IF EXISTS `calm`;\nCREATE TABLE `calm` ("),
                "\(script)")
        #expect(report.documents == 3 && report.issues.isEmpty, "\(report.issues)")
        let closer = session.sentSQL.filter { $0.contains("GENERATION_EXPRESSION AS generation_expression") || $0.contains("CHECK_CONSTRAINTS") }
        #expect(closer.count == 3 && !closer.contains { $0.contains("'calm'") } && closer.filter { $0.contains("'faces'") }.count == 2, "\(closer)")
    }

    @Test("A body that ends in a comment, or holds a string that only ends where its own sql_mode says (NO_BACKSLASH_ESCAPES), reads back from the script as the one statement it is: catches a restore that runs on past a routine’s delimiter, or stops in the middle of its body")
    func bodiesReadBack() async throws {
        // Each body, and the comment at its end (which a splitter may leave out).
        let bodies = [
            (#"CREATE PROCEDURE `p`() BEGIN SELECT '\'; SELECT 1; END"#, ""), (#"CREATE PROCEDURE `p`() BEGIN SELECT "\"; SELECT 1; END"#, ""),
            ("CREATE PROCEDURE `p`() BEGIN SELECT 1; END", " -- done"), ("CREATE PROCEDURE `p`() SELECT 1", " # it's done"),
            ("CREATE PROCEDURE `p`() BEGIN SELECT ';;'; END", " /* ok */"), ("CREATE PROCEDURE `p`() BEGIN SELECT 'a;b'; END", ""),
        ]
        for (core, comment) in bodies {
            let body = core + comment
            var server = Server()
            server.tables = [("orders", "BASE TABLE")]
            server.columns = [("orders", "id", "int", "")]
            server.rows = ["orders": [["1"]]]
            server.routines = [("p", "PROCEDURE", "NO_BACKSLASH_ESCAPES", "utf8mb4_0900_ai_ci"), ("q", "PROCEDURE", "", "utf8mb4_0900_ai_ci")]
            server.triggers = []
            server.events = []
            server.shown = ["TABLE `shop`.`orders`": ["orders", "CREATE TABLE `orders` (`id` int)"], "PROCEDURE `shop`.`p`": ["p", "NO_BACKSLASH_ESCAPES", body],
                            "PROCEDURE `shop`.`q`": ["q", "", "CREATE PROCEDURE `q`() SELECT 2"]]
            let answering = server
            let session = ScriptedMySQLTransferSession { sql, loaded, database in try answering.respond(sql, loaded, database) }
            let script = try await RelationalTransferTest.withFolder { folder -> String in
                let file = folder.appendingPathComponent("bodies.sql")
                _ = try await MySQLDatabaseDump(scope: .database("shop"), file: file).run(session: session)
                return try String(contentsOf: file, encoding: .utf8)
            }
            let statements = try MySQLDialect(server: nil).batches(in: script).map { MySQLTransferSQL.trimmedStatement($0.text) }
            let first = try #require(statements.firstIndex { $0.hasPrefix(core) }, "\(body): \(statements)")
            // Whatever comes after the body is a comment.
            #expect(["", comment, " /*'*/", " /*\"*/"].contains(String(statements[first].dropFirst(core.count))), "\(statements[first])")
            guard statements.indices.contains(first + 1) else { continue }
            #expect(statements[first + 1].hasPrefix("SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO'") && statements.contains("CREATE PROCEDURE `q`() SELECT 2"),
                    "\(body): \(statements.dropFirst(first))")
        }
    }

    @Test("A dump of several databases makes every table before any routine, and every routine before any view, whichever database they’re in: catches a view of the first database that reads a table, or calls a function, of a later one")
    func viewsAcrossDatabases() async throws {
        var server = Server()
        server.databases = ["blog", "shop"]
        server.tables = [("orders", "BASE TABLE")]
        server.otherTables = ["blog": [("a_posts", "VIEW"), ("posts", "VIEW")]]
        server.viewUses = []
        // blog.a_posts reads blog.posts, which reads shop.orders.
        server.otherViewUses = [["blog", "a_posts", "blog", "posts"], ["blog", "posts", "shop", "orders"]]
        server.triggers = [("orders_bi", "orders", "", "utf8mb4_0900_ai_ci")]
        let answering = server
        let session = ScriptedMySQLTransferSession { sql, loaded, database in try answering.respond(sql, loaded, database) }
        var definitions = Self.definitions
        definitions.statements["blog.a_posts"] = ["CREATE VIEW `a_posts` AS select 1 from `posts`"]
        definitions.statements["blog.posts"] = ["CREATE VIEW `posts` AS select `total_of`(1) from `shop`.`orders`"]
        let found = definitions
        let text = try await RelationalTransferTest.withFolder { folder -> String in
            let file = folder.appendingPathComponent("both.sql")
            _ = try await MySQLDatabaseDump(scope: .schemas(database: "", ["blog", "shop"]), file: file).run(session: session, definitions: found, now: Self.now,
                                                                                                         stop: TransferStopSignal(), progress: { _ in })
            return try String(contentsOf: file, encoding: .utf8)
        }
        let marks = ["CREATE DATABASE /*!32312 IF NOT EXISTS*/ `blog`", "CREATE DATABASE /*!32312 IF NOT EXISTS*/ `shop`", "CREATE TABLE `orders`", "INSERT INTO `orders`",
                     "FUNCTION `total_of`", "VIEW `posts`", "VIEW `a_posts`", "TRIGGER `orders_bi`", "EVENT `nightly`"]
        let positions = marks.map { Self.position($0, in: text) }
        #expect(positions == positions.sorted() && !positions.contains(Int.max), "\(positions)")
        // Each is made in its own database, and read there too.
        #expect(Self.position("USE `blog`;", in: String(text.dropFirst(Self.position("FUNCTION `total_of`", in: text)))) < Int.max)
        let dedicated = try #require(session.connections.first { $0.isDedicated }?.connection)
        #expect(dedicated.sentSQL.contains("USE `blog`") && dedicated.sentSQL.contains("USE `shop`"))
    }

    @Test("Views are put after the views they read, and a cycle keeps the order it has: catches a view made before the one it selects from")
    func viewOrder() {
        #expect(MySQLDatabaseDumpCatalog.dependencyOrder(["a", "b", "c"], uses: ["a": ["c"], "c": ["b"]]) == ["b", "c", "a"])
        #expect(MySQLDatabaseDumpCatalog.dependencyOrder(["a", "b"], uses: ["a": ["b"], "b": ["a"]]) == ["b", "a"])
    }
}

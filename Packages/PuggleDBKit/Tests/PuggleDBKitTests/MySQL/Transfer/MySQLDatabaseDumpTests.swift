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

        func respond(_ sql: String, _ loaded: [UInt8]?, _ database: String) throws -> [RelationalEvent] {
            func rows(_ list: [[String?]], _ names: [String]) -> [RelationalEvent] { Scripted.resultSet(names, list) }
            if sql.contains("information_schema.SCHEMATA") {
                let name = sql.components(separatedBy: "'").dropFirst().first ?? ""
                return rows(databases.contains(name) ? [[name]] : [], ["SCHEMA_NAME"])
            }
            if sql.hasPrefix("SHOW CREATE DATABASE") {
                let name = sql.components(separatedBy: "`")[1]
                return rows([[name, "CREATE DATABASE /*!32312 IF NOT EXISTS*/ `\(name)` /*!40100 DEFAULT CHARACTER SET utf8mb4 */"]], ["Database", "Create Database"])
            }
            if sql.contains("information_schema.TABLES") { return rows(tables.map { [$0.0, $0.1] }, ["TABLE_NAME", "TABLE_TYPE"]) }
            if sql.contains("information_schema.COLUMNS") { return rows(columns.map { [$0.0, $0.1, $0.2, $0.3] }, ["TABLE_NAME", "COLUMN_NAME", "DATA_TYPE", "EXTRA"]) }
            if sql.contains("information_schema.STATISTICS") { return rows(keys.map { [$0.0, $0.1] }, ["TABLE_NAME", "COLUMN_NAME"]) }
            if sql.contains("VIEW_TABLE_USAGE") { return rows(viewUses.map { [$0.0, $0.1] }, ["VIEW_NAME", "TABLE_NAME"]) }
            if sql.contains("information_schema.ROUTINES") { return rows(routines.map { [$0.0, $0.1, $0.2, $0.3] }, ["ROUTINE_NAME", "ROUTINE_TYPE", "SQL_MODE", "COLLATION_CONNECTION"]) }
            if sql.contains("information_schema.TRIGGERS") {
                return rows(triggers.map { [$0.0, $0.1, $0.2, $0.3] }, ["TRIGGER_NAME", "EVENT_OBJECT_TABLE", "SQL_MODE", "COLLATION_CONNECTION"])
            }
            if sql.contains("information_schema.EVENTS") { return rows(events.map { [$0.0, $0.1, $0.2, $0.3] }, ["EVENT_NAME", "SQL_MODE", "COLLATION_CONNECTION", "TIME_ZONE"]) }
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
        #expect(Array(dedicated.sentSQL.prefix(3)) == ["SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", "SET SESSION time_zone = '+00:00'",
                                                       "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY"])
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
        #expect(report.documents == 9 && report.output != nil && !report.wasStopped)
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

    @Test("A table changed while the dump reads it fails the dump with a sentence and leaves no file: catches a raw “retry transaction”")
    func changedTable() async throws {
        var server = Server()
        server.failingSelect = 1412
        await #expect(throws: TransferError("shop.customers changed while the dump was reading, so its rows can’t be read from the dump’s snapshot. "
                                            + "Dump again when no one is changing its structure.")) {
            _ = try await Self.dump(server: server)
        }
    }

    @Test("The shared dump job hands a MySQL session’s dump to MySQL’s, which takes each object’s statements from the scripting without its USE, DROP and SET: catches a MySQL dump written as Generate Scripts")
    func sharedJob() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = MySQLTransferTestDialect()
            dialect.scripts.set("USE `shop`;\nDROP TABLE IF EXISTS `orders`;\nSET @x = 1;\nCREATE TABLE `orders` (`id` int);\n", for: "orders")
            dialect.scripts.set("DELIMITER //\nCREATE TRIGGER `orders_bi` BEFORE INSERT ON `orders` FOR EACH ROW BEGIN SET NEW.id = 1; END//\nDELIMITER ;\n", for: "orders_bi")
            var server = Server()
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
            #expect(!text.contains("USE `shop`") && !text.contains("SET @x"))
        }
    }

    @Test("Views are put after the views they read, and a cycle keeps the order it has: catches a view made before the one it selects from")
    func viewOrder() {
        #expect(MySQLDatabaseDumpCatalog.dependencyOrder(["a", "b", "c"], uses: ["a": ["c"], "c": ["b"]]) == ["b", "c", "a"])
        #expect(MySQLDatabaseDumpCatalog.dependencyOrder(["a", "b"], uses: ["a": ["b"], "b": ["a"]]) == ["b", "a"])
    }
}

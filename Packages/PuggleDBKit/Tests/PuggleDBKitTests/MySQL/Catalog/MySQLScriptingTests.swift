import Foundation
import Testing
@testable import PuggleDBKit

/// Script As, Generate Scripts and dependencies against a scripted server: each kind’s scripts, the order objects are
/// made in, `sql_mode` around routines, rows as INSERTs, streaming, and what uses what.
@Suite("MySQL scripting", .timeLimit(.minutes(1)))
struct MySQLScriptingTests {
    typealias Fake = MySQLCatalogFake

    static let dialect = MySQLDialect(server: Fake.mysql80)
    static func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "", name: name) }
    static func procedure(_ name: String) -> RelationalRoutine {
        RelationalRoutine(database: "shop", schema: "", name: name, routineID: "PROCEDURE", kind: .procedure)
    }
    static func function(_ name: String) -> RelationalRoutine {
        RelationalRoutine(database: "shop", schema: "", name: name, routineID: "FUNCTION", kind: .function)
    }

    // MARK: Script As

    @Test("Each kind offers the scripts that make sense for it: catches ALTER offered for a table, or EXECUTE for a function")
    func kinds() {
        #expect(Self.dialect.scriptKinds(for: .object(Self.ref("t"), .table)) == [.create, .drop, .dropAndCreate, .select, .insert, .update, .delete])
        #expect(Self.dialect.scriptKinds(for: .object(Self.ref("v"), .view)) == [.create, .alter, .createOrAlter, .drop, .dropAndCreate, .select])
        #expect(Self.dialect.scriptKinds(for: .routine(Self.procedure("p"))) == [.create, .drop, .dropAndCreate, .execute])
        #expect(Self.dialect.scriptKinds(for: .routine(Self.function("f"))) == [.create, .drop, .dropAndCreate, .select])
        #expect(Self.dialect.scriptKinds(for: .other(kind: "event", database: "shop", schema: nil, name: "e", parent: nil)) == [.create, .alter, .drop, .dropAndCreate])
        #expect(Self.dialect.scriptKinds(for: .other(kind: "database", database: "shop", schema: nil, name: "shop", parent: nil)) == [.create, .drop])
        #expect(Self.dialect.scriptKinds(for: .schema(database: "shop", name: "dbo")).isEmpty)
    }

    static let createKid = """
        CREATE TABLE `kid` (
          `id` int NOT NULL AUTO_INCREMENT,
          `name` varchar(20) DEFAULT NULL,
          PRIMARY KEY (`id`),
          KEY `idx_name` (`name`)
        ) ENGINE=InnoDB AUTO_INCREMENT=3 DEFAULT CHARSET=utf8mb4
        """

    static func scriptSession() -> ScriptedRelationalSession {
        Fake.session(rules: [
            .init("SHOW CREATE TABLE `shop`.`kid`", Fake.showCreateTable("kid", createKid)),
            .init("SHOW CREATE VIEW `shop`.`v`", Fake.showCreateView("v", "CREATE ALGORITHM=UNDEFINED DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW `v` AS select 1 AS `one`")),
            .init("SHOW CREATE PROCEDURE `shop`.`p`", Fake.showCreateRoutine("p", "CREATE DEFINER=`admin`@`%` PROCEDURE `p`(IN pid INT)\nBEGIN SELECT pid; SELECT 2; END",
                                                                          sqlMode: "ANSI_QUOTES")),
            .init("SHOW CREATE FUNCTION `shop`.`f`", Fake.showCreateRoutine("f", kind: "Function",
                                                                         "CREATE DEFINER=`admin`@`%` FUNCTION `f`(x INT) RETURNS int\n    DETERMINISTIC\nRETURN x * 2")),
            .init("SHOW CREATE TRIGGER `shop`.`trg`", Fake.showCreateTrigger("trg", "CREATE DEFINER=`admin`@`%` TRIGGER `trg` BEFORE INSERT ON `kid` FOR EACH ROW SET NEW.name = trim(NEW.name)")),
            .init("SHOW CREATE EVENT `shop`.`e`", Fake.showCreateEvent("e", "CREATE DEFINER=`admin`@`%` EVENT `e` ON SCHEDULE EVERY 1 DAY DO DELETE FROM kid")),
            .init("FROM information_schema.TRIGGERS", Fake.table([["name": "trg", "table_name": "kid", "event": "INSERT", "timing": "BEFORE", "action_order": "1",
                                                                   "body": "SET NEW.name = trim(NEW.name)", "definer": "admin@%", "sql_mode": "", "created": nil]])),
            .init("FROM information_schema.COLUMNS", Fake.table([
                Fake.column("id", table: "kid", position: 1, type: "int", nullable: false, key: "PRI", extra: "auto_increment"),
                Fake.column("name", table: "kid", position: 2, type: "varchar(20)", collation: "utf8mb4_0900_ai_ci"),
                Fake.column("twice", table: "kid", position: 3, type: "int", extra: "VIRTUAL GENERATED", generation: "(`id` * 2)"),
                Fake.column("secret", table: "kid", position: 4, type: "int", extra: "INVISIBLE"),
            ])),
            .init("REFERENTIAL_CONSTRAINTS", Fake.empty()),
            .init("FROM information_schema.ROUTINES", Fake.table([["name": "p", "routine_type": "PROCEDURE", "definer": "admin@%"]])),
            .init("FROM information_schema.PARAMETERS", Fake.table([
                ["routine": "p", "routine_type": "PROCEDURE", "position": "1", "mode": "IN", "name": "pid", "type": "int"],
                ["routine": "p", "routine_type": "PROCEDURE", "position": "2", "mode": "OUT", "name": "total", "type": "decimal(10,2)"],
                ["routine": "p", "routine_type": "PROCEDURE", "position": "3", "mode": "INOUT", "name": "note", "type": "varchar(20)"],
            ])),
        ])
    }

    /// The lines that set a script’s `sql_mode` and the line that puts the session’s own back.
    static func settingMode(_ mode: String) -> String {
        "SET @puggledb_sql_mode = @@SESSION.sql_mode;\nSET SESSION sql_mode = '\(mode)';\n"
    }
    static let restoringMode = "\n\nSET SESSION sql_mode = @puggledb_sql_mode;\n"

    @Test("CREATE scripts come from SHOW CREATE without DEFINER unless owners are asked for, with IF NOT EXISTS, without secondary indexes, and with a table’s triggers, each routine and trigger in the sql_mode it was made with: catches a script that needs SET_USER_ID, or a procedure made again in a console’s own mode")
    func create() async throws {
        let session = Self.scriptSession()
        let table = try await Self.dialect.script(.create, for: .object(Self.ref("kid"), .table),
                                                  options: RelationalScriptOptions(includeUse: true, checkExistence: true, includeIndexes: false), session: session)
        #expect(table == """
            USE `shop`;

            CREATE TABLE IF NOT EXISTS `kid` (
              `id` int NOT NULL AUTO_INCREMENT,
              `name` varchar(20) DEFAULT NULL,
              PRIMARY KEY (`id`)
            ) ENGINE=InnoDB AUTO_INCREMENT=3 DEFAULT CHARSET=utf8mb4;

            SET @puggledb_sql_mode = @@SESSION.sql_mode;
            SET SESSION sql_mode = 'STRICT_TRANS_TABLES';
            CREATE TRIGGER IF NOT EXISTS `trg` BEFORE INSERT ON `kid` FOR EACH ROW SET NEW.name = trim(NEW.name);

            SET SESSION sql_mode = @puggledb_sql_mode;

            """)
        let owned = try await Self.dialect.script(.create, for: .routine(Self.procedure("p")), options: RelationalScriptOptions(includeOwner: true), session: session)
        #expect(owned == Self.settingMode("ANSI_QUOTES") + "DELIMITER //\nCREATE DEFINER=`admin`@`%` PROCEDURE `p`(IN pid INT)\nBEGIN SELECT pid; SELECT 2; END//\nDELIMITER ;"
                + Self.restoringMode)
        let function = try await Self.dialect.script(.create, for: .routine(Self.function("f")), options: RelationalScriptOptions(), session: session)
        #expect(function == Self.settingMode("STRICT_TRANS_TABLES") + "CREATE FUNCTION `f`(x INT) RETURNS int\n    DETERMINISTIC\nRETURN x * 2;" + Self.restoringMode)
        let both = try await Self.dialect.script(.dropAndCreate, for: .routine(Self.function("f")), options: RelationalScriptOptions(), session: session)
        #expect(both == "DROP FUNCTION IF EXISTS `f`;\n\n" + function)
        // Definitions are read on a connection of the script’s own, in UTC with names in backticks.
        let place = try #require(session.sentSQL.firstIndex(of: MySQLScriptReading.setup))
        #expect(place < session.sentSQL.firstIndex { $0.hasPrefix("SHOW CREATE TABLE") } ?? -1)
    }

    @Test("Script As makes a table whose TIMESTAMP default is read in UTC in UTC, one that reads otherwise in another sql_mode in the neutral one, and an event in its own mode and time zone, and puts the session’s own back after: catches a default or a schedule moved by a console’s time zone")
    func createSettings() async throws {
        let session = Fake.session(rules: [
            .init("FROM information_schema.TRIGGERS", Fake.table([])),
            .init("SHOW CREATE TABLE `shop`.`log`", Fake.showCreateTable("log", "CREATE TABLE `log` (\n  `at` timestamp NOT NULL DEFAULT '2038-01-19 03:14:07',\n  `s` varchar(9) DEFAULT 'a\\\\b'\n)")),
            .init("SHOW CREATE EVENT `shop`.`e`", Fake.rows(["Event", "sql_mode", "time_zone", "Create Event", "character_set_client", "collation_connection", "Database Collation"],
                                                        [["e", "ANSI", "America/New_York", "CREATE DEFINER=`a`@`%` EVENT `e` ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 00:00:00' DO DELETE FROM t",
                                                          "utf8mb4", "utf8mb4_0900_ai_ci", "utf8mb4_0900_ai_ci"]])),
        ])
        let table = try await Self.dialect.script(.create, for: .object(Self.ref("log"), .table), options: RelationalScriptOptions(), session: session)
        #expect(table == """
            SET @puggledb_sql_mode = @@SESSION.sql_mode;
            SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO';
            SET @puggledb_time_zone = @@SESSION.time_zone;
            SET SESSION time_zone = '+00:00';
            CREATE TABLE `log` (
              `at` timestamp NOT NULL DEFAULT '2038-01-19 03:14:07',
              `s` varchar(9) DEFAULT 'a\\\\b'
            );

            SET SESSION sql_mode = @puggledb_sql_mode;
            SET SESSION time_zone = @puggledb_time_zone;

            """)
        let event = RelationalDefinitionTarget.other(kind: "event", database: "shop", schema: nil, name: "e", parent: nil)
        let expected = """
            SET @puggledb_sql_mode = @@SESSION.sql_mode;
            SET SESSION sql_mode = 'ANSI';
            SET @puggledb_time_zone = @@SESSION.time_zone;
            SET SESSION time_zone = 'America/New_York';
            %@

            SET SESSION sql_mode = @puggledb_sql_mode;
            SET SESSION time_zone = @puggledb_time_zone;

            """
        #expect(try await Self.dialect.script(.create, for: event, options: RelationalScriptOptions(), session: session)
                == expected.replacingOccurrences(of: "%@", with: "CREATE EVENT `e` ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 00:00:00' DO DELETE FROM t;"))
        #expect(try await Self.dialect.script(.alter, for: event, options: RelationalScriptOptions(), session: session)
                == expected.replacingOccurrences(of: "%@", with: "ALTER EVENT `e` ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 00:00:00' DO DELETE FROM t;"))
        // The connection it read them on is closed.
        #expect(session.sentSQL.filter { $0 == MySQLScriptReading.setup }.count == 3)
    }

    @Test("A script’s definitions and rows are read on a connection to their own database, of two whose names differ only in how an accent is written too: catches the second one’s read on the first one’s connection")
    func readingPerDatabase() async throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let session = Fake.session(rules: [.init("SELECT 1", Fake.ok)])
        let reading = MySQLScriptReading(session)
        for database in [composed, decomposed, composed] {
            try await reading.withConnection(to: database) { connection in _ = try await connection.execute("SELECT 1") }
        }
        await reading.close()
        let ran = session.calls.filter { $0.sql == "SELECT 1" }
        #expect(ran.map { Array($0.database.unicodeScalars) } == [composed, decomposed, composed].map { Array($0.unicodeScalars) })
        // A connection of its own each time the database changes.
        #expect(session.sentSQL.filter { $0 == MySQLScriptReading.setup }.count == 3)
    }

    @Test("DROP scripts name objects without their database, and DROP and CREATE guards the drop: catches a restored script dropping the source database’s table")
    func drops() async throws {
        let session = Self.scriptSession()
        #expect(try await Self.dialect.script(.drop, for: .object(Self.ref("kid"), .table), options: RelationalScriptOptions(), session: session)
            == "DROP TABLE `kid`;\n")
        let both = try await Self.dialect.script(.dropAndCreate, for: .object(Self.ref("v"), .view), options: RelationalScriptOptions(), session: session)
        #expect(both == "DROP VIEW IF EXISTS `v`;\n\nCREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v` AS select 1 AS `one`;\n")
        #expect(try await Self.dialect.script(.drop, for: .index(Self.ref("kid"), "idx_name"), options: RelationalScriptOptions(), session: session)
            == "DROP INDEX `idx_name` ON `kid`;\n")
        #expect(try await Self.dialect.script(.drop, for: .other(kind: "user", database: nil, schema: nil, name: "`jane`@`%`", parent: nil),
                                              options: RelationalScriptOptions(checkExistence: true), session: session) == "DROP USER IF EXISTS `jane`@`%`;\n")
        await #expect(throws: MySQLCatalogError.self) {
            try await Self.dialect.script(.alter, for: .object(Self.ref("kid"), .table), options: RelationalScriptOptions(), session: session)
        }
    }

    @Test("A view’s CREATE OR ALTER and ALTER, and an event’s ALTER, come from their CREATE: catches ALTER VIEW without its query")
    func alter() async throws {
        let session = Self.scriptSession()
        #expect(try await Self.dialect.script(.createOrAlter, for: .object(Self.ref("v"), .view), options: RelationalScriptOptions(), session: session)
            == "CREATE OR REPLACE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v` AS select 1 AS `one`;\n")
        #expect(try await Self.dialect.script(.alter, for: .object(Self.ref("v"), .view), options: RelationalScriptOptions(), session: session)
            == "ALTER ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v` AS select 1 AS `one`;\n")
        #expect(try await Self.dialect.script(.alter, for: .other(kind: "event", database: "shop", schema: nil, name: "e", parent: nil),
                                              options: RelationalScriptOptions(), session: session)
            == Self.settingMode("STRICT_TRANS_TABLES") + "SET @puggledb_time_zone = @@SESSION.time_zone;\nSET SESSION time_zone = 'SYSTEM';\n"
                + "ALTER EVENT `e` ON SCHEDULE EVERY 1 DAY DO DELETE FROM kid;" + Self.restoringMode.dropLast() + "\nSET SESSION time_zone = @puggledb_time_zone;\n")
    }

    @Test("SELECT, INSERT, UPDATE and DELETE templates skip invisible, generated and AUTO_INCREMENT columns where they should, with Specify Values parameters: catches an INSERT into a generated column")
    func templates() async throws {
        let session = Self.scriptSession()
        let kid = RelationalDefinitionTarget.object(Self.ref("kid"), .table)
        #expect(try await Self.dialect.script(.select, for: kid, options: RelationalScriptOptions(), session: session)
            == "SELECT\n  `id`,\n  `name`,\n  `twice`\nFROM `kid`;\n")
        #expect(try await Self.dialect.script(.insert, for: kid, options: RelationalScriptOptions(), session: session)
            == "INSERT INTO `kid` (\n  `name`,\n  `secret`\n)\nVALUES (\n  <name, varchar(20),>,\n  <secret, int,>\n);\n")
        #expect(try await Self.dialect.script(.update, for: kid, options: RelationalScriptOptions(), session: session)
            == "UPDATE `kid`\nSET\n  `name` = <name, varchar(20),>,\n  `secret` = <secret, int,>\nWHERE <Search Conditions, ,>;\n")
        #expect(try await Self.dialect.script(.delete, for: kid, options: RelationalScriptOptions(), session: session)
            == "DELETE FROM `kid`\nWHERE <Search Conditions, ,>;\n")
    }

    @Test("A procedure’s EXECUTE calls it with IN values as parameters and OUT and INOUT ones through variables it selects after: catches OUT values that can’t be read")
    func execute() async throws {
        let script = try await Self.dialect.script(.execute, for: .routine(Self.procedure("p")), options: RelationalScriptOptions(), session: Self.scriptSession())
        #expect(script == "SET @note = <note, varchar(20),>;\nCALL `p`(<pid, int,>, @total, @note);\nSELECT @total AS `total`, @note AS `note`;\n")
        let info = MySQLRoutineInfo(routine: Self.procedure("p"), parameters: [
            MySQLRoutineParameter(position: 1, mode: "IN", name: "pid", type: "int"), MySQLRoutineParameter(position: 2, mode: "IN", name: "label", type: "varchar(10)"),
            MySQLRoutineParameter(position: 3, mode: "OUT", name: "total", type: "decimal(10,2)"),
        ])
        #expect(MySQLScripting.callStatements(info, values: ["pid": "7", "label": "it's"], server: Fake.mysql80)
            == ["SET @total = NULL", "CALL `shop`.`p`(7, 'it''s', @total)", "SELECT @total AS `total`"])
    }

    @Test("Template parameters and variables hold nothing of a name but letters, digits and spaces, each its own: catches a column’s name that ends the script’s statement")
    func craftedTemplates() {
        #expect(MySQLScriptingBuilder.templateParameter("a\n, int,>); DROP TABLE t; -- ", type: "int") == "<a   int     DROP TABLE t  -, int,>")
        #expect(MySQLScriptingBuilder.templateParameter("it's #1 /* \\", type: "varchar(20)") == "<it s  1, varchar(20),>")
        #expect(MySQLScriptingBuilder.templateParameter("Größe", type: "enum('a;''b')") == "<Größe, enum,>")
        #expect(MySQLScriptingBuilder.templateParameter("2024", type: "decimal(10,2)") == "<value 2024, decimal,>" && MySQLScriptingBuilder.templateParameter("`", type: "") == "<value, ,>")
        #expect(MySQLScriptingBuilder.templateParameters([("a'b", "int"), ("a`b", "int"), ("A b", "text")]) == ["<a b, int,>", "<a b 2, int,>", "<A b 3, text,>"])
        for name in ["it's", "a\"b", "x`; DROP TABLE t", "a--b", "a/*b", "a#b", "a\\", "\u{D4E}'"] {
            let template = MySQLScriptingBuilder.templateParameter(name, type: "enum('x')")
            #expect(SQLServerTemplates.parameters(in: template).count == 1, "\(template)")
            #expect(MySQLSplit("SELECT " + template).statements.count == 1)
            #expect(!MySQLSplit(template).source.tokens.contains { $0.kind == .string || $0.kind == .quotedName || $0.kind == .comment }, "\(template)")
        }
        // A letter that joins the quote after it is one character with it.
        #expect(MySQLScriptingBuilder.variableName("\u{D4E}' x").unicodeScalars.map(\.value) == "\u{D4E}__x".unicodeScalars.map(\.value))
        #expect(MySQLScriptingBuilder.variableName("prénom$1-a") == "prénom$1_a")
    }

    @Test("An edit of a view keeps the column names it was given and the account it runs as: catches a column renamed, or a definer changed, by an edit")
    func viewDraft() {
        let ref = Self.ref("v")
        let details = MySQLTableDetails(details: RelationalTableDetails(object: RelationalObject(ref: ref, kind: .view), columns: []),
                                        view: MySQLViewInfo(definer: "o`b@x@10.0.%", query: "select 1 AS `1` WITH LOCAL CHECK OPTION"),
                                        createStatement: "CREATE ALGORITHM=UNDEFINED DEFINER=`o``b@x`@`10.0.%` SQL SECURITY DEFINER VIEW `v` (`first one`) AS select 1 AS `1` WITH LOCAL CHECK OPTION")
        let draft = MySQLViewDraft(details)
        #expect(draft.columns == ["first one"] && draft.definer == "o`b@x@10.0.%" && draft.checkOption == "LOCAL")
        #expect(draft.statement == "CREATE OR REPLACE ALGORITHM = UNDEFINED DEFINER = `o``b@x`@`10.0.%` SQL SECURITY DEFINER VIEW `shop`.`v` (`first one`) AS select 1 AS `1` WITH LOCAL CHECK OPTION")
        #expect(MySQLViewDraft(view: ref, query: "SELECT 1").statement.hasPrefix("CREATE ALGORITHM = UNDEFINED DEFINER = CURRENT_USER "))
    }

    // MARK: Generate Scripts

    /// A database with two tables in a foreign key cycle, a parent and child, a view on a view, a function a view uses,
    /// a procedure, a trigger and an event.
    static func generateSession(rows: [[String?]] = []) -> ScriptedRelationalSession {
        Fake.session(rules: [
            .init("SHOW CREATE TABLE `shop`.`parent`", Fake.showCreateTable("parent", "CREATE TABLE `parent` (\n  `id` int NOT NULL,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB")),
            .init("SHOW CREATE TABLE `shop`.`kid`", Fake.showCreateTable("kid", "CREATE TABLE `kid` (\n  `id` int NOT NULL,\n  `parent_id` int DEFAULT NULL,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB")),
            .init("SHOW CREATE VIEW `shop`.`v1`", Fake.showCreateView("v1", "CREATE ALGORITHM=UNDEFINED DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW `v1` AS select `f`(1) AS `one`")),
            .init("SHOW CREATE VIEW `shop`.`v2`", Fake.showCreateView("v2", "CREATE ALGORITHM=UNDEFINED DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW `v2` AS select `one` from `v1`")),
            .init("SHOW CREATE FUNCTION `shop`.`f`", Fake.showCreateRoutine("f", kind: "Function", "CREATE DEFINER=`admin`@`%` FUNCTION `f`(x INT) RETURNS int DETERMINISTIC RETURN x",
                                                                         sqlMode: "STRICT_TRANS_TABLES")),
            .init("SHOW CREATE PROCEDURE `shop`.`p`", Fake.showCreateRoutine("p", "CREATE DEFINER=`admin`@`%` PROCEDURE `p`()\nBEGIN SELECT 1; END", sqlMode: "ANSI_QUOTES")),
            .init("SHOW CREATE TRIGGER `shop`.`trg`", Fake.showCreateTrigger("trg", "CREATE DEFINER=`admin`@`%` TRIGGER `trg` BEFORE INSERT ON `kid` FOR EACH ROW SET NEW.id = NEW.id",
                                                                          sqlMode: "STRICT_TRANS_TABLES")),
            .init("SHOW CREATE EVENT `shop`.`e`", respond: { _, _ in Fake.error(1539, "Unknown event 'e'") }),
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.table([
                Fake.foreignKey("fk_kid_parent", table: "kid", column: "parent_id", referencedTable: "parent", referencedColumn: "id"),
            ])),
            .init("FROM information_schema.VIEW_TABLE_USAGE", Fake.table([["view_schema": "shop", "view_name": "v2", "table_schema": "shop", "table_name": "v1"]])),
            .init("FROM information_schema.COLUMNS", Fake.table([
                Fake.column("id", table: "kid", position: 1, type: "int", nullable: false, key: "PRI"),
                Fake.column("parent_id", table: "kid", position: 2, type: "int"),
                Fake.column("bin", table: "kid", position: 3, type: "varbinary(4)"),
                Fake.column("bits", table: "kid", position: 4, type: "bit(4)"),
                Fake.column("note", table: "kid", position: 5, type: "varchar(20)", collation: "utf8mb4_0900_ai_ci"),
                Fake.column("twice", table: "kid", position: 6, type: "int", extra: "STORED GENERATED", generation: "(`id` * 2)"),
            ])),
            .init("SELECT `id`, `parent_id`, HEX(`bin`), `bits` + 0, `note` FROM `shop`.`kid` ORDER BY `id`",
                  Fake.rows(["id", "parent_id", "HEX(`bin`)", "`bits` + 0", "note"], rows)),
        ])
    }

    static let generateTargets: [RelationalDefinitionTarget] = [
        .other(kind: "event", database: "shop", schema: nil, name: "e", parent: nil), .trigger(ref("kid"), "trg"), .object(ref("v2"), .view),
        .routine(procedure("p")), .object(ref("kid"), .table), .object(ref("v1"), .view), .routine(function("f")), .object(ref("parent"), .table),
    ]

    @Test("Generate Scripts makes tables by their foreign keys, functions before the views that call them, views in use order, then procedures, triggers and events, each with its sql_mode: catches a view made before what it uses")
    func order() async throws {
        let session = Self.generateSession()
        let updates = LockedValue<[TransferProgress]>([])
        let script = try await Self.dialect.scriptObjects(Self.generateTargets, options: RelationalScriptOptions(), session: session) { progress in
            updates.withLock { $0.append(progress) }
        }
        #expect(script == """
            CREATE TABLE `parent` (
              `id` int NOT NULL,
              PRIMARY KEY (`id`)
            ) ENGINE=InnoDB;

            CREATE TABLE `kid` (
              `id` int NOT NULL,
              `parent_id` int DEFAULT NULL,
              PRIMARY KEY (`id`)
            ) ENGINE=InnoDB;

            SET @puggledb_sql_mode = @@SESSION.sql_mode;
            SET SESSION sql_mode = 'STRICT_TRANS_TABLES';
            CREATE FUNCTION `f`(x INT) RETURNS int DETERMINISTIC RETURN x;

            CREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v1` AS select `f`(1) AS `one`;

            CREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v2` AS select `one` from `v1`;

            SET SESSION sql_mode = 'ANSI_QUOTES';
            DELIMITER //
            CREATE PROCEDURE `p`()
            BEGIN SELECT 1; END//
            DELIMITER ;

            SET SESSION sql_mode = 'STRICT_TRANS_TABLES';
            CREATE TRIGGER `trg` BEFORE INSERT ON `kid` FOR EACH ROW SET NEW.id = NEW.id;

            -- “e” wasn’t scripted: Unknown event 'e'

            SET SESSION sql_mode = @puggledb_sql_mode;

            """)
        let last = try #require(updates.withLock { $0.last })
        #expect(last.documents == 8 && last.expectedDocuments == 8)
    }

    @Test("A routine made in the session’s own sql_mode is scripted with it all the same, once: catches a routine made again in another session’s mode")
    func sessionModeRoutines() async throws {
        let mode = Fake.mysql80.sqlMode
        let session = Fake.session(rules: [
            .init("SHOW CREATE PROCEDURE `shop`.`p`", Fake.showCreateRoutine("p", "CREATE DEFINER=`admin`@`%` PROCEDURE `p`() SELECT 1", sqlMode: mode)),
            .init("SHOW CREATE FUNCTION `shop`.`f`", Fake.showCreateRoutine("f", kind: "Function", "CREATE DEFINER=`admin`@`%` FUNCTION `f`() RETURNS int RETURN 1", sqlMode: mode)),
        ])
        let script = try await Self.dialect.scriptObjects([.routine(Self.procedure("p")), .routine(Self.function("f"))], options: RelationalScriptOptions(),
                                                          session: session) { _ in }
        #expect(script == """
            SET @puggledb_sql_mode = @@SESSION.sql_mode;
            SET SESSION sql_mode = '\(mode)';
            CREATE FUNCTION `f`() RETURNS int RETURN 1;

            CREATE PROCEDURE `p`() SELECT 1;

            SET SESSION sql_mode = @puggledb_sql_mode;

            """)
    }

    @Test("Objects whose names are canonically equivalent are each scripted: catches one of two tables left out of a script")
    func equivalentNames() async throws {
        let names = ["\u{E9}", "e\u{301}"]
        let session = Fake.session(rules: names.map { name in
            .init("SHOW CREATE VIEW `shop`.`\(name)`", respond: { sql, _ in
                // The scalars asked for, which the marker's comparison doesn't tell apart.
                let asked = names.first { Array(sql.utf8).suffix($0.utf8.count + 1) == Array(($0 + "`").utf8)[...] } ?? name
                return Fake.showCreateView(asked, "CREATE VIEW `\(asked)` AS select 1 AS `one`")
            })
        } + [.init("VIEW_TABLE_USAGE", Fake.empty())])
        let targets = names.map { RelationalDefinitionTarget.object(Self.ref($0), .view) }
        let script = try await Self.dialect.scriptObjects(targets + targets, options: RelationalScriptOptions(), session: session) { _ in }
        #expect(Array(script.utf8) == Array(names.map { "CREATE VIEW `\($0)` AS select 1 AS `one`;\n" }.joined(separator: "\n").utf8), "\(script.debugDescription)")
        #expect(try await MySQLScripting.order(targets + targets, session: session).targets.count == 2)
    }

    /// Three triggers on one table in the order they fire (c, a, b), another on it, and one on another table.
    static func triggerSession() -> ScriptedRelationalSession {
        func trigger(_ name: String, _ order: Int, table: String = "t", timing: String = "BEFORE") -> [String: String?] {
            ["name": name, "table_name": table, "event": "INSERT", "timing": timing, "action_order": String(order), "sql_mode": "ANSI_QUOTES"]
        }
        let names = ["c", "a", "b", "late", "x"]
        return Fake.session(rules: names.map { name in
            .init("SHOW CREATE TRIGGER `shop`.`\(name)`", Fake.showCreateTrigger(name, "CREATE DEFINER=`o`@`%` TRIGGER `\(name)` BEFORE INSERT ON `t` FOR EACH ROW BEGIN SET @\"FOR EACH ROW\" = 1; END", sqlMode: "ANSI_QUOTES"))
        } + [.init("FROM information_schema.TRIGGERS", Fake.table([trigger("c", 1), trigger("a", 2), trigger("b", 3), trigger("late", 1, timing: "AFTER"),
                                                                  trigger("x", 1, table: "u")]))])
    }

    @Test("Generate Scripts makes triggers in the order they fire, whatever order they’re chosen in: catches triggers that fire by name after a script is run")
    func triggerOrder() async throws {
        let targets = ["x", "a", "late", "b", "c"].map { RelationalDefinitionTarget.trigger(Self.ref($0 == "x" ? "u" : "t"), $0) }
        let script = try await Self.dialect.scriptObjects(targets, options: RelationalScriptOptions(), session: Self.triggerSession()) { _ in }
        let made = script.components(separatedBy: "TRIGGER `").dropFirst().map { String($0.prefix { $0 != "`" }) }
        #expect(made == ["c", "a", "b", "late", "x"])
        #expect(try await MySQLScripting.order(targets, session: Self.triggerSession()).targets
            == ["c", "a", "b", "late", "x"].map { .trigger(Self.ref($0 == "x" ? "u" : "t"), $0) })
    }

    @Test("DROP and CREATE of a trigger keeps its place among the ones that fire with it, in the sql_mode it was made with, and CREATE alone names none: catches a trigger made again that fires last")
    func triggerPlace() async throws {
        func script(_ name: String, _ kind: RelationalScriptKind = .dropAndCreate) async throws -> String {
            try await Self.dialect.script(kind, for: .trigger(Self.ref("t"), name), options: RelationalScriptOptions(), session: Self.triggerSession())
        }
        func made(_ name: String, _ place: String) -> String {
            "DROP TRIGGER IF EXISTS `\(name)`;\n\n" + Self.settingMode("ANSI_QUOTES")
                + "DELIMITER //\nCREATE TRIGGER `\(name)` BEFORE INSERT ON `t` FOR EACH ROW\(place) BEGIN SET @\"FOR EACH ROW\" = 1; END//\nDELIMITER ;" + Self.restoringMode
        }
        #expect(try await script("c") == made("c", " PRECEDES `a`"))
        #expect(try await script("a") == made("a", " FOLLOWS `c`"))
        #expect(try await script("b") == made("b", " FOLLOWS `a`"))
        #expect(try await script("late") == made("late", ""))
        #expect(!(try await script("a", .create)).contains("FOLLOWS"))
        let unnamed = RelationalDefinitionTarget.other(kind: "trigger", database: "shop", schema: nil, name: "a", parent: nil)
        #expect(try await Self.dialect.script(.dropAndCreate, for: unnamed, options: RelationalScriptOptions(), session: Self.triggerSession()) == made("a", " FOLLOWS `c`"))
    }

    @Test("Tables whose foreign keys form a cycle are made with foreign key checks off, the session’s setting put back after: catches a CREATE TABLE refused for a table not made yet")
    func cycles() async throws {
        let session = Fake.session(rules: [
            .init("SHOW CREATE TABLE `shop`.`a`", Fake.showCreateTable("a", "CREATE TABLE `a` (\n  `id` int NOT NULL,\n  PRIMARY KEY (`id`)\n)")),
            .init("SHOW CREATE TABLE `shop`.`b`", Fake.showCreateTable("b", "CREATE TABLE `b` (\n  `id` int NOT NULL,\n  PRIMARY KEY (`id`)\n)")),
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.table([
                Fake.foreignKey("fk_a", table: "a", column: "b_id", referencedTable: "b", referencedColumn: "id"),
                Fake.foreignKey("fk_b", table: "b", column: "a_id", referencedTable: "a", referencedColumn: "id"),
            ])),
        ])
        let script = try await Self.dialect.scriptObjects([.object(Self.ref("a"), .table), .object(Self.ref("b"), .table)], options: RelationalScriptOptions(),
                                                          session: session) { _ in }
        #expect(script.hasPrefix("SET @puggledb_foreign_key_checks = @@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS = 0;\n"))
        #expect(script.hasSuffix("SET FOREIGN_KEY_CHECKS = @puggledb_foreign_key_checks;\n"))
        #expect(MySQLScriptingOrder.topological(["a", "b", "c"], key: { $0 }, uses: ["a": ["c"]]) == (["b", "c", "a"], false))
    }

    @Test("Tables and views whose names differ only in how an accent is written are ordered as the two objects MySQL keeps them as: catches a table made before the table its foreign key points at")
    func equivalentNamesOrder() async throws {
        let (composed, decomposed) = ("caf\u{E9}", "cafe\u{301}")
        let session = Fake.session(rules: [
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.table([
                Fake.foreignKey("fk", table: decomposed, column: "c_id", referencedTable: composed, referencedColumn: "id"),
            ])),
            .init("VIEW_TABLE_USAGE", Fake.table([["view_name": "v" + decomposed, "table_schema": "shop", "table_name": "v" + composed]])),
        ])
        let order = try await MySQLScriptingOrder.make([.table(Self.ref(decomposed)), .table(Self.ref(composed)), .view(Self.ref("v" + decomposed)),
                                                        .view(Self.ref("v" + composed))], database: "shop", session: session)
        func names(_ subjects: [MySQLScriptSubject]) -> [[Unicode.Scalar]] {
            subjects.compactMap { subject -> [Unicode.Scalar]? in
                switch subject {
                case .table(let ref), .view(let ref): Array(ref.name.unicodeScalars)
                default: nil
                }
            }
        }
        #expect(names(order.tables) == [Array(composed.unicodeScalars), Array(decomposed.unicodeScalars)] && !order.hasCycle)
        #expect(names(order.rest) == [Array(("v" + composed).unicodeScalars), Array(("v" + decomposed).unicodeScalars)] && order.notes.isEmpty)
    }

    @Test("A foreign key or a view’s use of a table in another database whose name differs from the script’s only in how an accent is written orders none of the script’s own tables and views: catches tables made out of order for a key that points elsewhere")
    func twinDatabaseOrder() async throws {
        let (composed, decomposed) = ("caf\u{E9}", "cafe\u{301}")
        let session = Fake.session(defaultDatabase: composed, rules: [
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.table([
                Fake.foreignKey("fk", table: "a", column: "b_id", schema: decomposed, referencedTable: "b", referencedColumn: "id"),
            ])),
            .init("VIEW_TABLE_USAGE", Fake.table([["view_name": "va", "table_schema": decomposed, "table_name": "vb"]])),
        ])
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: composed, schema: "", name: name) }
        let order = try await MySQLScriptingOrder.make([.table(ref("a")), .table(ref("b")), .view(ref("va")), .view(ref("vb"))], database: composed, session: session)
        func names(_ subjects: [MySQLScriptSubject]) -> [String] {
            subjects.compactMap { subject -> String? in
                switch subject {
                case .table(let ref), .view(let ref): ref.name
                default: nil
                }
            }
        }
        #expect(names(order.tables) == ["a", "b"] && names(order.rest) == ["va", "vb"] && !order.hasCycle, "\(names(order.tables)) \(names(order.rest))")
        // In the script's own database, they do.
        let here = Fake.session(defaultDatabase: composed, rules: [
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.table([
                Fake.foreignKey("fk", table: "a", column: "b_id", schema: composed, referencedTable: "b", referencedColumn: "id"),
            ])),
            .init("VIEW_TABLE_USAGE", Fake.table([["view_name": "va", "table_schema": composed, "table_name": "vb"]])),
        ])
        let ordered = try await MySQLScriptingOrder.make([.table(ref("a")), .table(ref("b")), .view(ref("va")), .view(ref("vb"))], database: composed, session: here)
        #expect(names(ordered.tables) == ["b", "a"] && names(ordered.rest) == ["vb", "va"], "\(names(ordered.tables)) \(names(ordered.rest))")
    }

    @Test("Rows become multi-row INSERTs in key order, binary as hexadecimal, BIT as numbers, text quoted, NULL as NULL, generated columns left out, a database’s scripts with USE: catches a dump that can’t be loaded back")
    func data() async throws {
        let rows: [[String?]] = [["1", nil, "00FF", "5", "it's \\ \"q\""], ["2", "1", "", nil, nil], ["3", "1", nil, "0", "x"]]
        let session = Self.generateSession(rows: rows)
        let script = try await Self.dialect.scriptObjects([.object(Self.ref("kid"), .table)],
                                                          options: RelationalScriptOptions(includeUse: true, data: .dataOnly, rowsPerInsert: 2),
                                                          session: session) { _ in }
        #expect(script == """
            USE `shop`;

            SET @puggledb_foreign_key_checks = @@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS = 0;

            SET @puggledb_sql_mode = @@SESSION.sql_mode;
            SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO';

            INSERT INTO `kid` (`id`, `parent_id`, `bin`, `bits`, `note`) VALUES
            (1, NULL, 0x00FF, 5, 'it''s \\\\ "q"'),
            (2, 1, X'', NULL, NULL);

            INSERT INTO `kid` (`id`, `parent_id`, `bin`, `bits`, `note`) VALUES
            (3, 1, NULL, 0, 'x');

            SET FOREIGN_KEY_CHECKS = @puggledb_foreign_key_checks;

            SET SESSION sql_mode = @puggledb_sql_mode;

            """)
    }

    @Test("Rows from a server with NO_BACKSLASH_ESCAPES are written for the mode the script sets, and so are definitions with backslashes or zero dates: catches a value that ends its string early and runs the rest")
    func backslashes() async throws {
        let server = MySQLServerInfo(versionString: "8.4.13", sqlMode: "STRICT_TRANS_TABLES,NO_BACKSLASH_ESCAPES")
        let session = Fake.session(server: server, rules: [
            .init("SHOW CREATE TABLE `shop`.`kid`", Fake.showCreateTable("kid", "CREATE TABLE `kid` (\n  `id` int NOT NULL,\n  `note` varchar(20) DEFAULT 'C:\\\\x'\n)")),
            .init("SHOW CREATE TABLE `shop`.`old`", Fake.showCreateTable("old", "CREATE TABLE `old` (\n  `made` datetime NOT NULL DEFAULT '0000-00-00 00:00:00'\n)")),
            .init("SHOW CREATE VIEW `shop`.`v`", Fake.showCreateView("v", "CREATE VIEW `v` AS select 1 AS `one`")),
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.empty()),
            .init("FROM information_schema.COLUMNS", Fake.table([Fake.column("note", table: "kid", position: 1, type: "varchar(20)", collation: "utf8mb4_0900_ai_ci")])),
            .init("SELECT `note` FROM `shop`.`kid`", Fake.rows(["note"], [["C:\\new\\' OR 1=1"], ["it's"]])),
        ])
        let dialect = MySQLDialect(server: server)
        let rows = try await dialect.scriptObjects([.object(Self.ref("kid"), .table)], options: RelationalScriptOptions(data: .dataOnly), session: session) { _ in }
        #expect(rows.contains("SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO';") && rows.contains("('C:\\\\new\\\\'' OR 1=1'),\n('it''s');"))
        let schema = try await dialect.scriptObjects([.object(Self.ref("kid"), .table), .object(Self.ref("v"), .view)], options: RelationalScriptOptions(), session: session) { _ in }
        #expect(schema.hasPrefix("SET @puggledb_sql_mode = @@SESSION.sql_mode;\nSET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO';\nCREATE TABLE `kid` ("))
        let old = try await dialect.scriptObjects([.object(Self.ref("old"), .table)], options: RelationalScriptOptions(), session: session) { _ in }
        #expect(old.contains("SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO';\nCREATE TABLE `old` ("))
        let plain = try await dialect.scriptObjects([.object(Self.ref("v"), .view)], options: RelationalScriptOptions(), session: session) { _ in }
        #expect(plain == "CREATE VIEW `v` AS select 1 AS `one`;\n")
    }

    @Test("Definitions and rows are read in UTC with backtick names, on connections of the script’s own, and the script sets time_zone around TIMESTAMPs: catches a TIMESTAMP, or its default, moved by the difference between two sessions’ time zones")
    func timeZones() async throws {
        let session = Fake.session(rules: [
            .init("SHOW CREATE TABLE `shop`.`log`", Fake.showCreateTable("log", "CREATE TABLE `log` (\n  `at` timestamp NOT NULL DEFAULT '2038-01-19 03:14:07',\n  `d` datetime DEFAULT '2038-01-19 03:14:07'\n)")),
            .init("SHOW CREATE TABLE `shop`.`plain`", Fake.showCreateTable("plain", "CREATE TABLE `plain` (\n  ` timestamp` varchar(9) DEFAULT ' timestamp DEFAULT ',\n  `at` timestamp NULL DEFAULT CURRENT_TIMESTAMP\n)")),
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.empty()),
            .init("FROM information_schema.COLUMNS", Fake.table([Fake.column("at", table: "log", position: 1, type: "timestamp", nullable: false)])),
            .init("SELECT `at` FROM `shop`.`log`", Fake.rows(["at"], [["2026-11-01 05:30:00"]])),
        ])
        let script = try await Self.dialect.scriptObjects([.object(Self.ref("log"), .table)], options: RelationalScriptOptions(data: .schemaAndData), session: session) { _ in }
        #expect(script == """
            SET @puggledb_foreign_key_checks = @@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS = 0;

            SET @puggledb_time_zone = @@SESSION.time_zone;
            SET SESSION time_zone = '+00:00';
            CREATE TABLE `log` (
              `at` timestamp NOT NULL DEFAULT '2038-01-19 03:14:07',
              `d` datetime DEFAULT '2038-01-19 03:14:07'
            );

            SET @puggledb_sql_mode = @@SESSION.sql_mode;
            SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO';

            INSERT INTO `log` (`at`) VALUES
            ('2026-11-01 05:30:00');

            SET FOREIGN_KEY_CHECKS = @puggledb_foreign_key_checks;

            SET SESSION time_zone = @puggledb_time_zone;

            SET SESSION sql_mode = @puggledb_sql_mode;

            """)
        #expect(session.sentSQL.filter { $0 == MySQLScriptReading.setup }.count == 1)
        #expect(MySQLStatementSafety.refusal(forStatement: MySQLScriptReading.setup) == nil)
        let place = try #require(session.sentSQL.firstIndex(of: MySQLScriptReading.setup))
        #expect(place < session.sentSQL.firstIndex { $0.hasPrefix("SHOW CREATE TABLE") } ?? -1)
        let plain = try await Self.dialect.scriptObjects([.object(Self.ref("plain"), .table)], options: RelationalScriptOptions(), session: session) { _ in }
        #expect(plain.hasPrefix("CREATE TABLE `plain` (") && !plain.contains("time_zone"))
    }

    @Test("An event is made in its own time zone, put back after: catches a schedule moved by the session the script is run in")
    func eventTimeZones() async throws {
        let session = Fake.session(rules: [
            .init("SHOW CREATE EVENT `shop`.`e`", Fake.rows(["Event", "sql_mode", "time_zone", "Create Event", "character_set_client", "collation_connection", "Database Collation"],
                                                        [["e", "ANSI", "America/New_York", "CREATE DEFINER=`a`@`%` EVENT `e` ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 00:00:00' DO DELETE FROM t",
                                                          "utf8mb4", "utf8mb4_0900_ai_ci", "utf8mb4_0900_ai_ci"]])),
        ])
        let script = try await Self.dialect.scriptObjects([.other(kind: "event", database: "shop", schema: nil, name: "e", parent: nil)], options: RelationalScriptOptions(), session: session) { _ in }
        #expect(script == """
            SET @puggledb_sql_mode = @@SESSION.sql_mode;
            SET SESSION sql_mode = 'ANSI';
            SET @puggledb_time_zone = @@SESSION.time_zone;
            SET SESSION time_zone = 'America/New_York';
            CREATE EVENT `e` ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 00:00:00' DO DELETE FROM t;

            SET SESSION sql_mode = @puggledb_sql_mode;
            SET SESSION time_zone = @puggledb_time_zone;

            """)
    }

    @Test("The streaming form hands over pieces that join into the same script: catches a dump that differs from the script it previews")
    func streaming() async throws {
        let pieces = LockedValue<[String]>([])
        try await Self.dialect.scriptObjects(Self.generateTargets, options: RelationalScriptOptions(), session: Self.generateSession(), progress: { _ in }) { piece in
            pieces.withLock { $0.append(piece) }
        }
        let whole = try await Self.dialect.scriptObjects(Self.generateTargets, options: RelationalScriptOptions(), session: Self.generateSession()) { _ in }
        #expect(pieces.withLock { $0.count } > 5 && pieces.withLock { $0.joined() } == whole)
        let order = try await MySQLScripting.order(Self.generateTargets, session: Self.generateSession())
        #expect(order.targets.first == .object(Self.ref("parent"), .table) && order.targets.last == .other(kind: "event", database: "shop", schema: nil, name: "e", parent: nil))
    }

    // MARK: Dependencies

    @Test("Dependencies follow foreign keys both ways, the views that use a table, its triggers, and the note on bodies MySQL doesn’t track: catches a view missing from what uses its table")
    func dependencies() async throws {
        let session = Fake.session(rules: [
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.table([
                Fake.foreignKey("fk_kid_parent", table: "kid", column: "parent_id", referencedTable: "parent", referencedColumn: "id"),
            ])),
            .init("WHERE REFERENCED_TABLE_SCHEMA", Fake.table([["table_schema": "shop", "table_name": "grandkid", "name": "fk_g", "column_name": "kid_id",
                                                               "referenced_column": "id", "position": "1"]])),
            .init("FROM information_schema.VIEW_TABLE_USAGE WHERE TABLE_SCHEMA = 'shop' AND TABLE_NAME = 'kid'",
                  Fake.table([["view_schema": "shop", "view_name": "v_kids", "table_schema": "shop", "table_name": "kid"]])),
            .init("FROM information_schema.TRIGGERS", Fake.table([["name": "trg", "table_name": "kid", "event": "INSERT", "timing": "BEFORE", "action_order": "1",
                                                                   "body": "", "definer": "", "sql_mode": "", "created": nil]])),
        ])
        let found = try await Self.dialect.dependencies(of: .object(Self.ref("kid"), .table), session: session)
        #expect(found.uses == [.object(Self.ref("parent"), .table)])
        #expect(found.usedBy == [.object(Self.ref("grandkid"), .table), .object(Self.ref("v_kids"), .view), .trigger(Self.ref("kid"), "trg")])
        #expect(found.note == MySQLScriptingDependencies.note)
        let routine = try await Self.dialect.dependencies(of: .routine(Self.procedure("p")), session: session)
        #expect(routine.uses.isEmpty && routine.usedBy.isEmpty && routine.note?.contains("doesn’t track") == true)
    }

    @Test("A view’s dependencies give each object it uses in two databases whose names differ only in how an accent is written as what it is in its own database: catches one database never asked, its view taken for a table")
    func dependenciesInTwinDatabases() async throws {
        let (composed, decomposed) = ("caf\u{E9}", "cafe\u{301}")
        let session = Fake.session(rules: [
            .init("FROM information_schema.VIEW_TABLE_USAGE WHERE VIEW_SCHEMA", Fake.table([
                ["view_schema": "shop", "view_name": "both", "table_schema": composed, "table_name": "menu"],
                ["view_schema": "shop", "view_name": "both", "table_schema": decomposed, "table_name": "menu"],
            ])),
            .init("FROM information_schema.VIEW_TABLE_USAGE WHERE TABLE_SCHEMA", Fake.empty()),
            .init("VIEW_ROUTINE_USAGE", Fake.empty()),
            .init("FROM information_schema.TABLES", respond: { _, database in
                Fake.table([Fake.object("menu", type: ScalarName.same(database, decomposed) ? "VIEW" : "BASE TABLE")])
            }),
        ])
        let found = try await Self.dialect.dependencies(of: .object(Self.ref("both"), .view), session: session)
        let menus = [composed, decomposed].map { RelationalObjectRef(database: $0, schema: "", name: "menu") }
        #expect(found.uses == [.object(menus[0], .table), .object(menus[1], .view)], "\(found.uses)")
        let asked = session.calls.filter { $0.sql.contains("FROM information_schema.TABLES") }.map { Array($0.database.utf8) }
        #expect(asked == [Array(composed.utf8), Array(decomposed.utf8)], "\(asked)")
    }

    @Test("Generate Scripts lists tables, functions, views, procedures, triggers and events by group, and Select Top names the visible columns: catches events missing from the chooser")
    func chooser() async throws {
        let session = Fake.session(rules: [
            .init("FROM information_schema.TABLES", Fake.table([Fake.object("kid"), Fake.object("v", type: "VIEW")])),
            .init("FROM information_schema.ROUTINES", Fake.table([["name": "p", "routine_type": "PROCEDURE"], ["name": "f", "routine_type": "FUNCTION"]])),
            .init("FROM information_schema.PARAMETERS", Fake.empty()),
            .init("FROM information_schema.TRIGGERS", Fake.table([["name": "trg", "table_name": "kid", "event": "INSERT", "timing": "BEFORE", "action_order": "1"]])),
            .init("FROM information_schema.EVENTS", Fake.table([["name": "e", "event_type": "RECURRING", "interval_value": "1", "interval_field": "DAY",
                                                                 "status": "ENABLED"]])),
            .init("FROM information_schema.COLUMNS", Fake.table([Fake.column("id", table: "kid", position: 1, type: "int"),
                                                                 Fake.column("secret", table: "kid", position: 2, type: "int", extra: "INVISIBLE")])),
            .init("REFERENTIAL_CONSTRAINTS", Fake.empty()),
        ])
        let objects = try await MySQLScripting.scriptableObjects(in: "shop", session: session)
        #expect(objects.map(\.group) == [.tables, .functions, .views, .procedures, .triggers, .events])
        #expect(objects.first { $0.group == .triggers }?.displayName == "kid.trg")
        #expect(try await MySQLScripting.selectTopSQL(Self.ref("kid"), rows: 100, session: session) == "SELECT `id`\nFROM `shop`.`kid`\nLIMIT 100")
    }
}

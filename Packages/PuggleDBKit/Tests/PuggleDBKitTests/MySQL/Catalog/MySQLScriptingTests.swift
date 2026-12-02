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

    @Test("CREATE scripts come from SHOW CREATE without DEFINER unless owners are asked for, with IF NOT EXISTS, without secondary indexes, and with a table’s triggers: catches a script that needs SET_USER_ID")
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

            CREATE TRIGGER IF NOT EXISTS `trg` BEFORE INSERT ON `kid` FOR EACH ROW SET NEW.name = trim(NEW.name);

            """)
        let owned = try await Self.dialect.script(.create, for: .routine(Self.procedure("p")), options: RelationalScriptOptions(includeOwner: true), session: session)
        #expect(owned == "DELIMITER //\nCREATE DEFINER=`admin`@`%` PROCEDURE `p`(IN pid INT)\nBEGIN SELECT pid; SELECT 2; END//\nDELIMITER ;\n")
        let function = try await Self.dialect.script(.create, for: .routine(Self.function("f")), options: RelationalScriptOptions(), session: session)
        #expect(function == "CREATE FUNCTION `f`(x INT) RETURNS int\n    DETERMINISTIC\nRETURN x * 2;\n")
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
            == "ALTER EVENT `e` ON SCHEDULE EVERY 1 DAY DO DELETE FROM kid;\n")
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

import Foundation
import Testing
@testable import PuggleDBKit

/// The SQL the structure tab and the create, alter and drop forms run on MySQL: column definitions with every
/// attribute, tables, indexes, constraints, drops, renames, comments and databases, and refusals for what MySQL can’t
/// do.
@Suite("MySQL DDL", .timeLimit(.minutes(1)))
struct MySQLDDLTests {
    static let dialect = MySQLDialect(server: MySQLCatalogFake.mysql80)
    static let orders = RelationalObjectRef(database: "shop", schema: "", name: "orders")

    // MARK: Columns

    @Test("A column definition writes its type, collation, nullability, default, ON UPDATE, visibility, AUTO_INCREMENT and comment in MySQL’s order: catches a MODIFY that drops ON UPDATE or INVISIBLE")
    func columnDefinitions() {
        func definition(_ draft: RelationalColumnDraft, invisible: Bool = false) -> String {
            MySQLDDLStatements.columnDefinition(draft, isInvisible: invisible, server: MySQLCatalogFake.mysql80)
        }
        #expect(definition(RelationalColumnDraft(name: "id", type: "bigint unsigned", isNullable: false, identity: .init()))
            == "`id` bigint unsigned NOT NULL AUTO_INCREMENT")
        #expect(definition(RelationalColumnDraft(name: "name", type: "varchar(40)", defaultExpression: "'it''s'", collation: "latin1_swedish_ci", comment: "it's"))
            == "`name` varchar(40) COLLATE latin1_swedish_ci NULL DEFAULT 'it''s' COMMENT 'it''s'")
        #expect(definition(RelationalColumnDraft(name: "made", type: "datetime(3)", isNullable: false,
                                                 defaultExpression: "CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)"), invisible: true)
            == "`made` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) INVISIBLE")
        #expect(definition(RelationalColumnDraft(name: "w", type: "timestamp", isNullable: false, defaultExpression: "ON UPDATE CURRENT_TIMESTAMP"))
            == "`w` timestamp NOT NULL ON UPDATE CURRENT_TIMESTAMP")
        #expect(definition(RelationalColumnDraft(name: "token", type: "char(36)", defaultExpression: "uuid()")) == "`token` char(36) NULL DEFAULT (uuid())")
        #expect(definition(RelationalColumnDraft(name: "flags", type: "bit(4)", defaultExpression: "b'101'")) == "`flags` bit(4) NULL DEFAULT b'101'")
        #expect(definition(RelationalColumnDraft(name: "g", type: "point SRID 4326", isNullable: false)) == "`g` point SRID 4326 NOT NULL")
        #expect(definition(RelationalColumnDraft(name: "total", type: "decimal(12,2)", computedExpression: "price * 2", isPersisted: true))
            == "`total` decimal(12,2) GENERATED ALWAYS AS (price * 2) STORED NULL")
        #expect(definition(RelationalColumnDraft(name: "v", type: "int", isNullable: false, computedExpression: "(a + 1)"), invisible: true)
            == "`v` int GENERATED ALWAYS AS (a + 1) VIRTUAL NOT NULL INVISIBLE")
    }

    @Test("A name with white space at its ends is written as it is, in its definition, keys and changes alike: catches a change to a column that changes the one named without the space")
    func spacedNames() {
        let columns = [RelationalColumnInfo(name: "a", position: 1, type: RelationalColumnType(name: "int", category: .integer)),
                       RelationalColumnInfo(name: " a", position: 2, type: RelationalColumnType(name: "int", category: .integer))]
        let details = RelationalTableDetails(object: RelationalObject(ref: Self.orders, kind: .table), columns: columns)
        let plan = Self.dialect.mySQLPlan([.setComment(column: " a", text: "x")], for: details)
        #expect(plan.statements.count == 1 && plan.statements[0].contains("MODIFY COLUMN ` a` int NULL COMMENT 'x'"), "\(plan.statements)")
        let table = MySQLTableDraft(table: Self.orders, columns: [RelationalColumnDraft(name: " a", type: "int", isNullable: false)], primaryKey: [" a"],
                                    indexes: [RelationalIndexDraft(name: "a\u{A0}", keys: [RelationalIndexKey(column: " a")])],
                                    constraints: [RelationalConstraintDraft(name: " c", kind: .check, expression: "1"),
                                                  RelationalConstraintDraft(name: " ", kind: .unique, columns: [" a"]),
                                                  RelationalConstraintDraft(name: "u\u{A0}", kind: .unique, columns: [" a"])])
        #expect(Self.dialect.createTable(table) == ["""
            CREATE TABLE `shop`.`orders` (
              ` a` int NOT NULL,
              PRIMARY KEY (` a`),
              UNIQUE KEY (` a`),
              UNIQUE KEY `u\u{A0}` (` a`),
              KEY `a\u{A0}` (` a`),
              CONSTRAINT ` c` CHECK (1)
            )
            """])
        #expect(Self.dialect.addColumn(RelationalColumnDraft(name: " n", type: "int", identity: .init()), to: Self.orders)
            == ["ALTER TABLE `shop`.`orders` ADD COLUMN ` n` int NOT NULL AUTO_INCREMENT, ADD UNIQUE KEY ` n` (` n`)"])
    }

    @Test("An edit finds its column by the scalars of its name: catches a change to the other of two columns whose names are canonically equivalent")
    func equivalentNames() {
        let names = ["\u{E9}", "e\u{301}"]
        let details = RelationalTableDetails(object: RelationalObject(ref: Self.orders, kind: .table), columns: names.enumerated().map {
            RelationalColumnInfo(name: $1, position: $0 + 1, type: RelationalColumnType(name: $0 == 0 ? "int" : "date", category: .other))
        })
        for (name, type) in zip(names, ["int", "date"]) {
            let plan = Self.dialect.mySQLPlan([.renameColumn(name: name, to: "x")], for: details).statements.first ?? ""
            #expect(Array(plan.utf8).starts(with: Array("ALTER TABLE `shop`.`orders`\n  RENAME COLUMN `\(name)` TO `x`".utf8)), "\(plan)")
            let moved = Self.dialect.mySQLPlan([.moveColumn(name: name, to: 1)], for: details).statements.first ?? ""
            #expect(moved.isEmpty || moved.contains("` \(type) NULL"), "\(moved)")
        }
    }

    @Test("New names with characters past U+FFFF are refused before they’re sent: catches an emoji MySQL makes a question mark of, naming another object")
    func emojiNames() {
        let face = "🙂t", dialect = Self.dialect
        let table = RelationalObjectRef(database: "shop", schema: "", name: face)
        let column = RelationalColumnDraft(name: face, type: "int")
        let details = RelationalTableDetails(object: RelationalObject(ref: Self.orders, kind: .table),
                                             columns: [RelationalColumnInfo(name: "a", position: 1, type: RelationalColumnType(name: "int", category: .integer))])
        let refused: [[String]] = [
            dialect.createTable(table, columns: [RelationalColumnDraft(name: "a", type: "int")], comment: ""), dialect.createTable(Self.orders, columns: [column], comment: ""),
            dialect.createTable(MySQLTableDraft(table: Self.orders, columns: [column])), dialect.addColumn(column, to: Self.orders),
            dialect.createIndex(RelationalIndexDraft(name: face, keys: [RelationalIndexKey(column: "a")]), on: Self.orders),
            dialect.addConstraint(RelationalConstraintDraft(name: face, kind: .unique, columns: ["a"]), to: Self.orders), dialect.rename(Self.orders, kind: .table, to: face),
            dialect.createDatabase(face, options: [:]), dialect.createSchema(face, owner: ""),
            dialect.createView(MySQLViewDraft(view: table, query: "SELECT 1")), dialect.createView(MySQLViewDraft(view: Self.orders, columns: [face], query: "SELECT 1")),
            dialect.createRoutine(MySQLRoutineDraft(database: "shop", name: face, body: "SELECT 1")),
            dialect.createTrigger(MySQLTriggerDraft(table: Self.orders, name: face, body: "SET @a = 1")),
            dialect.createEvent(MySQLEventDraft(database: "shop", name: face, schedule: .at("2030-01-01"), body: "DO 1")),
            dialect.plan([.renameColumn(name: "a", to: face)], for: details).statements, dialect.plan([.addColumn(column)], for: details).statements,
            dialect.plan([.alterColumn(name: "a", draft: column)], for: details).statements,
            dialect.plan([.addIndex(RelationalIndexDraft(name: face, keys: [RelationalIndexKey(column: "a")]))], for: details).statements,
        ]
        for statements in refused { #expect(statements.first?.hasPrefix("SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'MySQL’s names can’t hold emoji") == true, "\(statements)") }
        #expect(MySQLTableDraft(table: table, columns: [RelationalColumnDraft(name: "a", type: "int")]).problem?.contains("emoji") == true)
        #expect(MySQLTriggerDraft(table: Self.orders, name: face, body: "SET @a = 1").problem(server: nil)?.contains("emoji") == true)
        // Emoji in the first 65,536 characters, and emoji in values, are MySQL’s to keep.
        #expect(dialect.createDatabase("☃\u{FE0F}", options: [:]) == ["CREATE DATABASE `☃\u{FE0F}`"])
        #expect(dialect.addColumn(RelationalColumnDraft(name: "a", type: "text", defaultExpression: "('🙂')"), to: Self.orders).first?.contains("ADD COLUMN `a` text NULL DEFAULT ('🙂')") == true)
        #expect((MySQLQuoting.nameProblem(face) ?? "").count <= 128)
    }

    @Test("New comments with characters past U+FFFF are refused before they’re sent, on tables, columns, indexes, routines and events: catches a comment MySQL saves with a question mark for each emoji")
    func emojiComments() {
        let face = "a 🙂 face", dialect = Self.dialect
        let column = RelationalColumnDraft(name: "a", type: "int", comment: face)
        let plain = RelationalColumnDraft(name: "a", type: "int")
        let index = RelationalIndexDraft(name: "i", keys: [RelationalIndexKey(column: "a")], comment: face)
        let routine = RelationalRoutine(database: "shop", schema: "", name: "p", routineID: "PROCEDURE", kind: .procedure)
        let event = RelationalDefinitionTarget.other(kind: "event", database: "shop", schema: nil, name: "e", parent: nil)
        let details = RelationalTableDetails(object: RelationalObject(ref: Self.orders, kind: .table),
                                             columns: [RelationalColumnInfo(name: "a", position: 1, type: RelationalColumnType(name: "int", category: .integer))])
        let tableDetails = MySQLTableDetails(details: details)
        let refused: [[String]] = [
            dialect.createTable(Self.orders, columns: [plain], comment: face), dialect.createTable(Self.orders, columns: [column], comment: ""),
            dialect.createTable(MySQLTableDraft(table: Self.orders, columns: [column])),
            dialect.createTable(MySQLTableDraft(table: Self.orders, columns: [plain], options: MySQLTableOptions(comment: face))),
            dialect.createTable(MySQLTableDraft(table: Self.orders, columns: [plain], indexes: [index])),
            dialect.createTable(MySQLTableDraft(table: Self.orders, columns: [plain], partitioning: "PARTITION BY HASH (a) (PARTITION p0 COMMENT = '\(face)')")),
            dialect.addColumn(column, to: Self.orders), dialect.createIndex(index, on: Self.orders),
            dialect.setComment(face, on: .object(Self.orders, .table)), dialect.setComment(face, on: .routine(routine)), dialect.setComment(face, on: event),
            dialect.createRoutine(MySQLRoutineDraft(database: "shop", name: "p", comment: face, body: "SELECT 1")),
            dialect.createEvent(MySQLEventDraft(database: "shop", name: "e", schedule: .at("2030-01-01 00:00:00"), comment: face, body: "DO 1")),
            dialect.plan([.setComment(column: "a", text: face)], for: details).statements, dialect.plan([.setComment(column: nil, text: face)], for: details).statements,
            dialect.plan([.addColumn(RelationalColumnDraft(name: "b", type: "int", comment: face))], for: details).statements,
            dialect.plan([.alterColumn(name: "a", draft: column)], for: details).statements, dialect.plan([.addIndex(index)], for: details).statements,
            MySQLScripting.optionsPlan(from: MySQLTableOptions(), to: MySQLTableOptions(comment: face), for: tableDetails, server: MySQLCatalogFake.mysql80).statements,
        ]
        for statements in refused {
            #expect(statements.first?.hasPrefix("SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'MySQL’s comments can’t hold emoji") == true, "\(statements)")
        }
        // The forms say so before anything is sent.
        #expect(MySQLTableDraft(table: Self.orders, columns: [column]).problem?.contains("emoji") == true)
        #expect(MySQLTableDraft(table: Self.orders, columns: [plain], options: MySQLTableOptions(comment: face)).problem?.contains("emoji") == true)
        #expect(MySQLRoutineDraft(database: "shop", name: "p", comment: face, body: "SELECT 1").problem(server: nil)?.contains("emoji") == true)
        #expect(MySQLEventDraft(database: "shop", name: "e", schedule: .at("2030-01-01 00:00:00"), comment: face, body: "DO 1").problem?.contains("emoji") == true)
        // A routine’s comment changed in place says so too.
        let old = MySQLRoutineDraft(database: "shop", name: "p", body: "SELECT 1")
        var changed = old
        changed.comment = face
        #expect(changed.alterStatement(from: old, server: nil)?.hasPrefix("SIGNAL SQLSTATE '45000'") == true)
        // Characters up to U+FFFF, emoji among them, and emoji in a partition’s values, are kept.
        #expect(dialect.setComment("☃\u{FE0F} snow", on: .object(Self.orders, .table)) == ["ALTER TABLE `shop`.`orders` COMMENT = '☃\u{FE0F} snow'"])
        #expect(MySQLTableDraft(table: Self.orders, columns: [RelationalColumnDraft(name: "s", type: "varchar(9)")],
                                partitioning: "PARTITION BY LIST COLUMNS (s) (PARTITION p0 VALUES IN ('🙂') COMMENT 'plain')").problem == nil)
        #expect((MySQLQuoting.commentProblem(face) ?? "").count <= 128 && MySQLQuoting.commentProblem("☃") == nil)
    }

    @Test("ENUM and SET labels with a backslash, a NUL or a line break are written for a session that reads backslashes as text, so a MODIFY keeps them: catches a label made two backslashes by a change to its column’s comment")
    func labelsWithBackslashes() async throws {
        var server = MySQLCatalogFake.mysql80
        server.sqlMode += ",NO_BACKSLASH_ESCAPES"
        let columns = [MySQLCatalogFake.column("kind", position: 1, type: "enum('a\\\\b','x\\ny','it''s','z\\0')", collation: "utf8mb4_0900_ai_ci"),
                       MySQLCatalogFake.column("tags", position: 2, type: "set('p\\\\q','r')", collation: "utf8mb4_0900_ai_ci")]
        let rules = MySQLCatalogReaderTests.detailRules(indexes: [], columns: columns)
        for (info, written) in [(server, ["enum('a\\b','x\ny','it''s','z\u{0}')", "set('p\\q','r')"]),
                                (MySQLCatalogFake.mysql80, ["enum('a\\\\b','x\\ny','it''s','z\\0')", "set('p\\\\q','r')"])] {
            let details = try await MySQLCatalogReader(server: info).mysqlDetails(of: Self.orders, session: MySQLCatalogFake.session(server: info, rules: rules))
            #expect(details.details.columns.map(\.type.name) == written)
            let plan = MySQLDialect(server: info).mySQLPlan([.setComment(column: "kind", text: "k"), .setComment(column: "tags", text: "t")], for: details.details)
            let statement = plan.statements.joined(separator: "\n")
            #expect(statement.contains("MODIFY COLUMN `kind` " + written[0]) && statement.contains("MODIFY COLUMN `tags` " + written[1]), "\(statement)")
        }
    }

    @Test("Defaults are bare for literals and timestamp functions and in parentheses for other expressions, with ON UPDATE split off past quotes: catches DEFAULT uuid() failing to parse")
    func defaults() {
        #expect(MySQLDDLStatements.defaultClause("'a ON UPDATE b'") == "DEFAULT 'a ON UPDATE b'")
        #expect(MySQLDDLStatements.defaultClause("NULL ON UPDATE CURRENT_TIMESTAMP") == "DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP")
        #expect(MySQLDDLStatements.defaultClause("_utf8mb4'x'") == "DEFAULT _utf8mb4'x'")
        #expect(MySQLDDLStatements.defaultClause("-1.5e3") == "DEFAULT -1.5e3")
        #expect(MySQLDDLStatements.defaultClause("0x0A") == "DEFAULT 0x0A")
        #expect(MySQLDDLStatements.defaultClause("now()") == "DEFAULT now()")
        #expect(MySQLDDLStatements.defaultClause("'a' + 'b'") == "DEFAULT ('a' + 'b')")
        #expect(MySQLDDLStatements.defaultClause("(rand() * 2)") == "DEFAULT (rand() * 2)")
        #expect(MySQLDDLStatements.defaultClause("  ") == nil)
    }

    // MARK: Tables

    @Test("CREATE TABLE makes its AUTO_INCREMENT column the primary key and keeps the comment; ADD COLUMN gives one a unique key: catches error 1075 on a new table")
    func tables() {
        let statements = Self.dialect.createTable(Self.orders, columns: [RelationalColumnDraft(name: "id", type: "int", isNullable: false, identity: .init()),
                                                                         RelationalColumnDraft(name: "note", type: "text")], comment: "it's")
        #expect(statements == ["CREATE TABLE `shop`.`orders` (\n  `id` int NOT NULL AUTO_INCREMENT,\n  `note` text NULL,\n  PRIMARY KEY (`id`)\n) COMMENT = 'it''s'"])
        #expect(Self.dialect.addColumn(RelationalColumnDraft(name: "n", type: "int", identity: .init()), to: Self.orders)
            == ["ALTER TABLE `shop`.`orders` ADD COLUMN `n` int NOT NULL AUTO_INCREMENT, ADD UNIQUE KEY `n` (`n`)"])
        #expect(Self.dialect.dropColumn("n", from: Self.orders, cascade: true) == ["ALTER TABLE `shop`.`orders` DROP COLUMN `n`"])
    }

    @Test("A table draft writes the whole table in one CREATE TABLE, and says what MySQL would refuse: catches an AUTO_INCREMENT column that isn’t a key")
    func tableDraft() {
        var draft = MySQLTableDraft(
            table: Self.orders,
            columns: [RelationalColumnDraft(name: "id", type: "int", isNullable: false, identity: .init()), RelationalColumnDraft(name: "c", type: "int"),
                      RelationalColumnDraft(name: "s", type: "int", defaultExpression: "7")],
            invisibleColumns: ["s"], primaryKey: ["id"],
            indexes: [RelationalIndexDraft(name: "ft", keys: [RelationalIndexKey(column: "c")], method: "FULLTEXT")],
            constraints: [RelationalConstraintDraft(name: "uq", kind: .unique, columns: ["c"]),
                          RelationalConstraintDraft(name: "fk", kind: .foreignKey, columns: ["c"],
                                                    foreignKey: RelationalForeignKeyTarget(table: RelationalObjectRef(database: "shop", schema: "", name: "c"), columns: ["id"]),
                                                    onDelete: .cascade),
                          RelationalConstraintDraft(name: "chk", kind: .check, expression: "c > 0")],
            options: MySQLTableOptions(engine: "InnoDB", characterSet: "utf8mb4", comment: "it's", autoIncrement: 100),
            partitioning: "PARTITION BY HASH (id) PARTITIONS 4", ifNotExists: true)
        #expect(draft.problem == nil)
        #expect(draft.createStatement(server: MySQLCatalogFake.mysql80) == """
            CREATE TABLE IF NOT EXISTS `shop`.`orders` (
              `id` int NOT NULL AUTO_INCREMENT,
              `c` int NULL,
              `s` int NULL DEFAULT 7 INVISIBLE,
              PRIMARY KEY (`id`),
              UNIQUE KEY `uq` (`c`),
              FULLTEXT KEY `ft` (`c`),
              CONSTRAINT `fk` FOREIGN KEY (`c`) REFERENCES `c` (`id`) ON DELETE CASCADE,
              CONSTRAINT `chk` CHECK (c > 0)
            ) ENGINE=InnoDB AUTO_INCREMENT=100 DEFAULT CHARSET=utf8mb4 COMMENT='it''s'
            PARTITION BY HASH (id) PARTITIONS 4
            """)
        draft.primaryKey = []
        draft.constraints = []
        #expect(draft.problem?.contains("must be the first column of a key") == true)
        draft.columns.append(RelationalColumnDraft(name: "ID", type: "int"))
        #expect(draft.problem == "Two columns have the same name.")
    }

    // MARK: Indexes

    @Test("CREATE INDEX writes prefixes, expressions, DESC, kinds and options, building online without blocking where it can: catches a functional part without its parentheses")
    func indexes() {
        let keys = [RelationalIndexKey(column: "`name`(10)", isDescending: true, isExpression: true), RelationalIndexKey(column: "lower(`email`)", isExpression: true),
                    RelationalIndexKey(column: "price")]
        #expect(Self.dialect.createIndex(RelationalIndexDraft(name: "idx", keys: keys, isUnique: true, method: "BTREE", isOnline: true,
                                                              options: ["INVISIBLE": ""], comment: "it's"), on: Self.orders)
            == ["CREATE UNIQUE INDEX `idx` ON `shop`.`orders` (`name`(10) DESC, (lower(`email`)), `price`) USING BTREE COMMENT 'it''s' INVISIBLE ALGORITHM = INPLACE LOCK = NONE"])
        #expect(Self.dialect.createIndex(RelationalIndexDraft(name: "ft", keys: [RelationalIndexKey(column: "body")], method: "FULLTEXT", isOnline: true,
                                                              options: ["WITH PARSER": "ngram"]), on: Self.orders)
            == ["CREATE FULLTEXT INDEX `ft` ON `shop`.`orders` (`body`) WITH PARSER ngram ALGORITHM = INPLACE LOCK = SHARED"])
        #expect(MySQLDDLStatements.isPrefixPart("`a``b`(5)") && MySQLDDLStatements.isPrefixPart("body(100)") && !MySQLDDLStatements.isPrefixPart("abs(price)"))
    }

    @Test("What MySQL indexes can’t do fails with a SIGNAL that says so, cut to MySQL’s 128 characters: catches a filtered index made without its filter")
    func indexRefusals() {
        let filtered = Self.dialect.createIndex(RelationalIndexDraft(name: "f", keys: [RelationalIndexKey(column: "a")], predicate: "a > 0"), on: Self.orders)
        #expect(filtered == ["SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'MySQL indexes can’t have a WHERE condition, so the index “f” wasn’t made.'"])
        let included = Self.dialect.createIndex(RelationalIndexDraft(name: "i", keys: [RelationalIndexKey(column: "a")], includedColumns: ["b"]), on: Self.orders)
        #expect(included.first?.contains("can’t include columns that aren’t keys") == true)
        let long = MySQLDDLStatements.refusal(String(repeating: "x", count: 200))
        #expect(long.hasSuffix(String(repeating: "x", count: 127) + "…'"))
    }

    // MARK: Constraints

    @Test("Constraints are added with ALTER TABLE: keys, foreign keys with their actions across databases, checks, defaults, and an unchecked foreign key with checks off: catches a default added as a named constraint MySQL doesn’t have")
    func constraints() {
        let other = RelationalObjectRef(database: "crm", schema: "", name: "customers")
        #expect(Self.dialect.addConstraint(RelationalConstraintDraft(kind: .primaryKey, columns: ["id"]), to: Self.orders)
            == ["ALTER TABLE `shop`.`orders` ADD PRIMARY KEY (`id`)"])
        #expect(Self.dialect.addConstraint(RelationalConstraintDraft(name: "uq", kind: .unique, columns: ["a", "b"]), to: Self.orders)
            == ["ALTER TABLE `shop`.`orders` ADD CONSTRAINT `uq` UNIQUE KEY `uq` (`a`, `b`)"])
        #expect(Self.dialect.addConstraint(RelationalConstraintDraft(name: "fk", kind: .foreignKey, columns: ["customer_id"],
                                                                     foreignKey: RelationalForeignKeyTarget(table: other, columns: ["id"]), onUpdate: .cascade,
                                                                     onDelete: .setNull), to: Self.orders)
            == ["ALTER TABLE `shop`.`orders` ADD CONSTRAINT `fk` FOREIGN KEY (`customer_id`) REFERENCES `crm`.`customers` (`id`) ON DELETE SET NULL ON UPDATE CASCADE"])
        #expect(Self.dialect.addConstraint(RelationalConstraintDraft(name: "chk", kind: .check, expression: "price >= 0"), to: Self.orders)
            == ["ALTER TABLE `shop`.`orders` ADD CONSTRAINT `chk` CHECK (price >= 0)"])
        #expect(Self.dialect.addConstraint(RelationalConstraintDraft(kind: .default, columns: ["a"], expression: "uuid()"), to: Self.orders)
            == ["ALTER TABLE `shop`.`orders` ALTER COLUMN `a` SET DEFAULT (uuid())"])
        let unchecked = Self.dialect.addConstraint(RelationalConstraintDraft(name: "fk", kind: .foreignKey, columns: ["a"],
                                                                             foreignKey: RelationalForeignKeyTarget(table: other, columns: ["id"]),
                                                                             checksExistingRows: false), to: Self.orders)
        #expect(unchecked.first == "SET FOREIGN_KEY_CHECKS = 0" && unchecked.last == "SET FOREIGN_KEY_CHECKS = 1" && unchecked.count == 3)
        #expect(Self.dialect.addConstraint(RelationalConstraintDraft(kind: .exclusion, columns: ["a"]), to: Self.orders).first?.hasPrefix("SIGNAL") == true)
        #expect(Self.dialect.addConstraint(RelationalConstraintDraft(kind: .unique, columns: ["a"], isDeferrable: true), to: Self.orders).first?
            .contains("can’t be deferred") == true)
    }

    // MARK: Views, routines, triggers and events

    @Test("Views, routines, triggers and events are made for whoever runs the statement, with their options: catches a DEFINER that needs SET_USER_ID")
    func objects() {
        let view = MySQLViewDraft(view: Self.orders, algorithm: "merge", securityType: "invoker", columns: ["a"], query: "SELECT 1;", checkOption: "local",
                                  replaces: true)
        #expect(Self.dialect.createView(view)
            == ["CREATE OR REPLACE ALGORITHM = MERGE DEFINER = CURRENT_USER SQL SECURITY INVOKER VIEW `shop`.`orders` (`a`) AS SELECT 1 WITH LOCAL CHECK OPTION"])
        let details = MySQLTableDetails(details: RelationalTableDetails(object: RelationalObject(ref: Self.orders, kind: .view), columns: []),
                                        view: MySQLViewInfo(algorithm: "TEMPTABLE", checkOption: "CASCADED", query: "select 1 AS `one` WITH CASCADED CHECK OPTION"))
        let edit = MySQLViewDraft(details)
        #expect(edit.query == "select 1 AS `one`" && edit.checkOption == "CASCADED" && edit.replaces && edit.algorithm == "TEMPTABLE")
        let procedure = MySQLRoutineDraft(database: "shop", name: "p", parameters: [MySQLRoutineParameter(position: 1, mode: "IN", name: "pid", type: "int"),
                                                                                   MySQLRoutineParameter(position: 2, mode: "OUT", name: "n", type: "bigint")],
                                          securityType: "INVOKER", comment: "counts", body: "BEGIN SELECT COUNT(*) INTO n FROM kid WHERE parent_id = pid; END;")
        #expect(Self.dialect.createRoutine(procedure) == ["""
            CREATE DEFINER = CURRENT_USER PROCEDURE `shop`.`p`(IN `pid` int, OUT `n` bigint)
            COMMENT 'counts'
            NOT DETERMINISTIC
            CONTAINS SQL
            SQL SECURITY INVOKER
            BEGIN SELECT COUNT(*) INTO n FROM kid WHERE parent_id = pid; END
            """])
        let function = MySQLRoutineDraft(database: "shop", name: "f", kind: .function, parameters: [MySQLRoutineParameter(position: 1, mode: "IN", name: "x", type: "int")],
                                         returns: "int", isDeterministic: true, dataAccess: "no sql", body: "RETURN x * 2")
        #expect(Self.dialect.createRoutine(function).first?.hasPrefix("CREATE DEFINER = CURRENT_USER FUNCTION `shop`.`f`(`x` int) RETURNS int\nDETERMINISTIC\nNO SQL") == true)
        let trigger = MySQLTriggerDraft(table: Self.orders, name: "trg", timing: "after", event: "update", order: .follows("trg0"), body: "SET @n = @n + 1")
        #expect(Self.dialect.createTrigger(trigger)
            == ["CREATE DEFINER = CURRENT_USER TRIGGER `shop`.`trg` AFTER UPDATE ON `shop`.`orders` FOR EACH ROW FOLLOWS `trg0`\nSET @n = @n + 1"])
        let event = MySQLEventDraft(database: "shop", name: "e", schedule: .every(value: "1", field: "HOUR", starts: nil, ends: "2031-01-01 00:00:00"),
                                    preservesOnCompletion: true, isEnabled: false, comment: "it's", body: "DELETE FROM kid")
        #expect(Self.dialect.createEvent(event) == ["""
            CREATE DEFINER = CURRENT_USER EVENT `shop`.`e`
            ON SCHEDULE EVERY 1 HOUR ENDS '2031-01-01 00:00:00'
            ON COMPLETION PRESERVE
            DISABLE
            COMMENT 'it''s'
            DO DELETE FROM kid
            """])
        #expect(MySQLEventDraft.enable(true, database: "shop", name: "e") == "ALTER EVENT `shop`.`e` ENABLE")
    }

    // MARK: Drops, renames, truncation, comments and databases

    @Test("Drops name each kind as MySQL does, and what it lacks fails with a sentence: catches DROP INDEX PRIMARY, or a drop that ignores the constraint’s kind")
    func drops() {
        let routine = RelationalRoutine(database: "shop", schema: "", name: "f", routineID: "FUNCTION", kind: .function)
        #expect(Self.dialect.drop(.object(Self.orders, .table), cascade: true) == ["DROP TABLE `shop`.`orders`"])
        #expect(Self.dialect.drop(.object(Self.orders, .view), cascade: false) == ["DROP VIEW `shop`.`orders`"])
        #expect(Self.dialect.drop(.routine(routine), cascade: false) == ["DROP FUNCTION `shop`.`f`"])
        #expect(Self.dialect.drop(.index(Self.orders, "PRIMARY"), cascade: false) == ["ALTER TABLE `shop`.`orders` DROP PRIMARY KEY"])
        #expect(Self.dialect.drop(.index(Self.orders, "idx"), cascade: false) == ["DROP INDEX `idx` ON `shop`.`orders`"])
        #expect(Self.dialect.drop(.constraint(Self.orders, "fk"), cascade: false) == ["ALTER TABLE `shop`.`orders` DROP CONSTRAINT `fk`"])
        #expect(MySQLDialect(server: MySQLCatalogFake.server("8.0.18")).drop(.constraint(Self.orders, "fk"), cascade: false)
            == ["ALTER TABLE `shop`.`orders` DROP FOREIGN KEY `fk`"])
        #expect(Self.dialect.drop(.trigger(Self.orders, "trg"), cascade: false) == ["DROP TRIGGER `shop`.`trg`"])
        #expect(Self.dialect.drop(.database("shop"), cascade: false) == ["DROP DATABASE `shop`"])
        #expect(Self.dialect.drop(.other(kind: "event", database: "shop", schema: nil, name: "e", parent: nil), cascade: false) == ["DROP EVENT `shop`.`e`"])
        #expect(Self.dialect.drop(.other(kind: "foreignKey", database: "shop", schema: nil, name: "fk", parent: Self.orders), cascade: false)
            == ["ALTER TABLE `shop`.`orders` DROP FOREIGN KEY `fk`"])
        #expect(Self.dialect.drop(.other(kind: "checkConstraint", database: "shop", schema: nil, name: "c", parent: Self.orders), cascade: false)
            == ["ALTER TABLE `shop`.`orders` DROP CHECK `c`"])
        #expect(Self.dialect.drop(.other(kind: "role", database: nil, schema: nil, name: "`r`@`%`", parent: nil), cascade: false) == ["DROP ROLE `r`@`%`"])
        #expect(Self.dialect.drop(.schema(database: "shop", name: "dbo"), cascade: false).first?.hasPrefix("SIGNAL") == true)
        #expect(Self.dialect.drop(.object(Self.orders, .sequence), cascade: false).first?.hasPrefix("SIGNAL") == true)
    }

    @Test("Renames, truncation, comments and databases use MySQL’s statements, and a column comment points to the structure tab: catches COMMENT ON, which MySQL doesn’t have")
    func others() {
        #expect(Self.dialect.rename(Self.orders, kind: .view, to: "v2") == ["RENAME TABLE `shop`.`orders` TO `shop`.`v2`"])
        #expect(Self.dialect.rename(Self.orders, kind: .sequence, to: "s").first?.hasPrefix("SIGNAL") == true)
        #expect(Self.dialect.truncate([Self.orders], options: ["CASCADE"]) == ["TRUNCATE TABLE `shop`.`orders`"])
        #expect(Self.dialect.setComment("it's", on: .object(Self.orders, .table)) == ["ALTER TABLE `shop`.`orders` COMMENT = 'it''s'"])
        let routine = RelationalRoutine(database: "shop", schema: "", name: "p", routineID: "PROCEDURE", kind: .procedure)
        #expect(Self.dialect.setComment("", on: .routine(routine)) == ["ALTER PROCEDURE `shop`.`p` COMMENT ''"])
        #expect(Self.dialect.setComment("x", on: .other(kind: "event", database: "shop", schema: nil, name: "e", parent: nil))
            == ["ALTER EVENT `shop`.`e` COMMENT 'x'"])
        #expect(Self.dialect.setComment("x", on: .other(kind: "column", database: "shop", schema: nil, name: "c", parent: Self.orders)).first?
            .contains("change it in the table’s structure") == true)
        #expect(Self.dialect.createDatabase("shop", options: ["CHARSET": "utf8mb4", "COLLATE": "utf8mb4_bin", "ENCRYPTION": "n"])
            == ["CREATE DATABASE `shop` CHARACTER SET utf8mb4 COLLATE utf8mb4_bin ENCRYPTION 'N'"])
        #expect(Self.dialect.createSchema("crm", owner: "jane") == ["CREATE DATABASE `crm`"])
        let options = Self.dialect.ddlOptions
        #expect(options.maxIdentifierLength == 64 && !options.dropsCascade && options.indexMethods.first == "BTREE" && options.columnTypes.contains("json"))
    }
}

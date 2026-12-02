import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog’s own SQL text: quoting, literals, patterns, `information_schema`’s escaped expressions, `SHOW CREATE`
/// replies and the edits scripts make to them, and MySQL’s type names.
@Suite("MySQL catalog text", .timeLimit(.minutes(1)))
struct MySQLCatalogTextTests {
    typealias Text = MySQLCatalogText

    // MARK: Names and literals

    @Test("Names are backtick-quoted with backticks doubled, and qualified by their database: catches a name with a backtick breaking a statement")
    func quoting() {
        #expect(Text.quote("order`s") == "`order``s`")
        #expect(Text.qualified(RelationalObjectRef(database: "shop", schema: "", name: "orders")) == "`shop`.`orders`")
        #expect(Text.qualified("", "orders") == "`orders`")
        #expect(Text.account(user: "jane", host: "%") == "'jane'@'%'")
    }

    @Test("Catalog literals double quotes and write text with a backslash as hexadecimal: catches a name that reads differently under NO_BACKSLASH_ESCAPES")
    func literals() {
        #expect(Text.literal("it's") == "'it''s'")
        #expect(Text.literal("a\\b") == "_utf8mb4 X'615C62'")
        #expect(Text.scriptLiteral("it's \\ x\n") == "'it''s \\\\ x\\n'")
        #expect(Text.scriptLiteral("it's \\ x", noBackslashEscapes: true) == "'it''s \\ x'")
        #expect(Text.noBackslashEscapes(MySQLServerInfo(versionString: "8.0.46", sqlMode: "ANSI_QUOTES,NO_BACKSLASH_ESCAPES")))
        #expect(!Text.noBackslashEscapes(MySQLCatalogFake.mysql80))
    }

    @Test("Search patterns are lower case, match anywhere, and escape LIKE’s wildcards with !: catches “_” matching any character")
    func patterns() {
        #expect(Text.searchPattern("Order_Lines") == "%order!_lines%")
        #expect(Text.searchPattern("cust*id") == "%cust%id%")
        #expect(Text.likeEscaped("100%!") == "100!%!!")
    }

    @Test("Expressions lose information_schema’s extra escaping and stay balanced: catches a default written with \\' that fails to run")
    func expressions() {
        #expect(Text.unescapedExpression("concat(_utf8mb4\\'a\\',_utf8mb4\\'\\\\\\'b\\')") == "concat(_utf8mb4'a',_utf8mb4'\\'b')")
        #expect(Text.unescapedExpression("((`price` >= 0) and (`name` <> _utf8mb4\\'it\\\\\\'s\\'))") == "((`price` >= 0) and (`name` <> _utf8mb4'it\\'s'))")
        #expect(Text.isParenthesized("(rand() * 2)"))
        #expect(!Text.isParenthesized("(a) + (b)"))
        #expect(Text.isParenthesized("('(' + x)"))
        #expect(Text.parenthesized("rand() * 2") == "(rand() * 2)")
        #expect(Text.parenthesized("(rand() * 2)") == "(rand() * 2)")
    }

    // MARK: SHOW CREATE

    @Test("A DEFINER clause comes out of views, routines, triggers and events, whatever the account’s quotes: catches scripts that need SET_USER_ID to run")
    func definers() {
        let view = MySQLCreateStatement(text: "CREATE ALGORITHM=UNDEFINED DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW `v` AS select 1 AS `one`")
        #expect(view.withoutDefiner == "CREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v` AS select 1 AS `one`")
        let procedure = MySQLCreateStatement(text: "CREATE DEFINER=`a``dmin`@`10.0.%` PROCEDURE `p`()\nBEGIN SELECT 1; END")
        #expect(procedure.withoutDefiner == "CREATE PROCEDURE `p`()\nBEGIN SELECT 1; END")
        let trigger = MySQLCreateStatement(text: "CREATE DEFINER='view'@'%' TRIGGER `t` BEFORE INSERT ON `x` FOR EACH ROW SET NEW.a = 1")
        #expect(trigger.withoutDefiner == "CREATE TRIGGER `t` BEFORE INSERT ON `x` FOR EACH ROW SET NEW.a = 1")
        #expect(MySQLCreateStatement(text: "CREATE TABLE `t` (\n  `a` int\n) ENGINE=InnoDB").withoutDefiner == "CREATE TABLE `t` (\n  `a` int\n) ENGINE=InnoDB")
    }

    @Test("IF NOT EXISTS goes after the kind of object, and only routines and triggers wait for 8.0.29: catches a guard older servers reject")
    func ifNotExists() {
        let table = MySQLCreateStatement(text: "CREATE TABLE `t` (\n  `a` int\n)")
        #expect(table.ifNotExists(server: MySQLCatalogFake.server("8.0.20")) == "CREATE TABLE IF NOT EXISTS `t` (\n  `a` int\n)")
        let procedure = MySQLCreateStatement(text: "CREATE DEFINER=`admin`@`%` PROCEDURE `p`() SELECT 1")
        #expect(procedure.ifNotExists(server: MySQLCatalogFake.mysql80) == "CREATE DEFINER=`admin`@`%` PROCEDURE IF NOT EXISTS `p`() SELECT 1")
        #expect(procedure.ifNotExists(server: MySQLCatalogFake.server("8.0.28")) == nil)
        #expect(MySQLCreateStatement(text: "CREATE VIEW `v` AS select 1").ifNotExists(server: nil) == nil)
        #expect(MySQLCreateStatement(text: "CREATE VIEW `v` AS select 1").orReplace == "CREATE OR REPLACE VIEW `v` AS select 1")
        #expect(MySQLCreateStatement(text: "CREATE EVENT `e` ON SCHEDULE EVERY 1 DAY DO SELECT 1").asAlter == "ALTER EVENT `e` ON SCHEDULE EVERY 1 DAY DO SELECT 1")
    }

    @Test("A view’s query and algorithm are read past its name and column list: catches a column list read as the query")
    func viewParts() {
        let view = MySQLCreateStatement(text: "CREATE ALGORITHM=MERGE DEFINER=`admin`@`%` SQL SECURITY INVOKER VIEW `my view` (`a`,`b`) AS select 1 AS `a`,2 AS `b` WITH CASCADED CHECK OPTION")
        #expect(view.viewQuery == "select 1 AS `a`,2 AS `b` WITH CASCADED CHECK OPTION")
        #expect(view.viewAlgorithm == "MERGE")
        #expect(MySQLCreateStatement(text: "CREATE VIEW `v` AS select `t`.`as` from `t`").viewQuery == "select `t`.`as` from `t`")
    }

    @Test("A table statement splits into definitions, options and partitioning, with its AUTO_INCREMENT and tablespace: catches indexes left in a script that asked without them")
    func tableParts() throws {
        let text = """
            CREATE TABLE `part` (
              `id` int NOT NULL AUTO_INCREMENT,
              `name` varchar(20) DEFAULT 'a,b',
              PRIMARY KEY (`id`),
              KEY `idx_name` (`name`),
              FULLTEXT KEY `ft` (`name`),
              CONSTRAINT `fk` FOREIGN KEY (`id`) REFERENCES `other` (`id`)
            ) /*!50100 TABLESPACE `ts``1` */ ENGINE=InnoDB AUTO_INCREMENT=42 DEFAULT CHARSET=utf8mb4
            /*!50100 PARTITION BY HASH (`id`)
            PARTITIONS 4 */
            """
        let statement = MySQLCreateStatement(text: text)
        let parts = try #require(statement.tableParts)
        #expect(parts.definitions.count == 6)
        #expect(parts.definitions.filter(MySQLCreateStatement.isSecondaryIndex) == ["KEY `idx_name` (`name`)", "FULLTEXT KEY `ft` (`name`)"])
        #expect(parts.definitions.filter(MySQLCreateStatement.isForeignKey).count == 1)
        #expect(parts.partitioning == "PARTITION BY HASH (`id`)\nPARTITIONS 4")
        #expect(statement.autoIncrement == 42)
        #expect(statement.tablespace == "ts`1")
        var trimmed = parts
        trimmed.definitions.removeAll(where: MySQLCreateStatement.isSecondaryIndex)
        #expect(MySQLCreateStatement.table(trimmed).contains("PRIMARY KEY (`id`),\n  CONSTRAINT `fk`"))
    }

    @Test("Bodies with semicolons go between DELIMITER lines with a delimiter they don’t hold, on a line of its own after a comment: catches a procedure split at its first semicolon")
    func delimiters() {
        #expect(MySQLCreateStatement.scripted("CREATE TABLE `t` (`a` int);") == "CREATE TABLE `t` (`a` int);")
        #expect(MySQLCreateStatement.scripted("CREATE PROCEDURE `p`() BEGIN SELECT 1; END") == "DELIMITER //\nCREATE PROCEDURE `p`() BEGIN SELECT 1; END//\nDELIMITER ;")
        #expect(MySQLCreateStatement.scripted("CREATE PROCEDURE `p`() BEGIN SELECT '//'; END") == "DELIMITER $$\nCREATE PROCEDURE `p`() BEGIN SELECT '//'; END$$\nDELIMITER ;")
        #expect(MySQLCreateStatement.scripted("CREATE PROCEDURE `p`() BEGIN SELECT 1; END -- done") == "DELIMITER //\nCREATE PROCEDURE `p`() BEGIN SELECT 1; END -- done\n//\nDELIMITER ;")
    }

    @Test("SHOW CREATE replies give their statement and settings, and a hidden definition throws a sentence: catches a NULL definition read as an empty procedure")
    func replies() throws {
        let result = Scripted.result(["Procedure", "sql_mode", "Create Procedure", "character_set_client", "collation_connection", "Database Collation"],
                                     [["p", "ANSI_QUOTES", "CREATE PROCEDURE `p`() SELECT 1;", "utf8mb4", "utf8mb4_0900_ai_ci", "utf8mb4_0900_ai_ci"]])
        let statement = try MySQLCreateStatement(result: result, what: "the procedure")
        #expect(statement.text == "CREATE PROCEDURE `p`() SELECT 1")
        #expect(statement.sqlMode == "ANSI_QUOTES")
        let hidden = Scripted.result(["Procedure", "sql_mode", "Create Procedure"], [["p", "", nil]])
        #expect(throws: MySQLCatalogError.self) { try MySQLCreateStatement(result: hidden, what: "the procedure") }
    }

    // MARK: Types

    @Test("Type names give their base, category, ENUM labels and a spatial column’s SRID: catches TINYINT(1) shown as a checkbox it can’t keep")
    func typeNames() {
        #expect(MySQLCatalogTypeNames.baseType("int(5) unsigned zerofill") == "int")
        #expect(MySQLCatalogTypeNames.baseType("double precision") == "double precision")
        #expect(MySQLCatalogTypeNames.columnType("tinyint(1)").category == .integer)
        #expect(MySQLCatalogTypeNames.columnType("bit(4)").category == .bitString)
        #expect(MySQLCatalogTypeNames.columnType("datetime(3)").category == .timestamp)
        #expect(MySQLCatalogTypeNames.columnType("set('a','b')").category == .other)
        let status = MySQLCatalogTypeNames.columnType("enum('new','it''s done')")
        #expect(status.category == .enumeration && status.enumLabels == ["new", "it's done"])
        let point = MySQLCatalogTypeNames.columnType("point", srid: 4326)
        #expect(point.name == "point SRID 4326" && point.category == .spatial)
        #expect(MySQLCatalogTypeNames.splitSRID("point SRID 4326") == ("point", "4326"))
        #expect(MySQLCatalogTypeNames.characterSet(ofCollation: "latin1_swedish_ci") == "latin1")
    }
}

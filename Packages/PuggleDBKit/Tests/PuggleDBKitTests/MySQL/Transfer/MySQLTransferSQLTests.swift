import Foundation
import Testing
@testable import PuggleDBKit

/// The SQL MySQL’s transfers write themselves: names, literals, DEFINER and trigger-order removal, DELIMITER blocks,
/// `sql_mode`, the LOAD DATA file and statement, and the types and identities the shared transfers ask MySQL for.
@Suite("MySQL transfer SQL", .timeLimit(.minutes(1)))
struct MySQLTransferSQLTests {
    // MARK: Names and literals

    @Test("Names are backtick-quoted with backticks doubled, and qualified by their database: catches a table name that breaks the statement")
    func names() {
        #expect(MySQLTransferSQL.quote("order`s") == "`order``s`")
        #expect(MySQLTransferSQL.qualifiedName(RelationalObjectRef(database: "shop", schema: "", name: "orders")) == "`shop`.`orders`")
        #expect(MySQLTransferSQL.qualifiedName(RelationalObjectRef(database: "", schema: "", name: "orders")) == "`orders`")
    }

    @Test("Literals for PuggleDB’s own statements read the same with or without backslash escapes: catches a database name with a backslash read differently")
    func literals() {
        #expect(MySQLTransferSQL.literal("it's") == "'it''s'")
        #expect(MySQLTransferSQL.literal("a\\b") == "_utf8mb4 X'615C62'")
        #expect(MySQLTransferSQL.literal("") == "''")
    }

    @Test("A backtick, quote, backslash or semicolon that a mark joins is still one to the server, so it’s doubled, escaped or kept whole like any other: catches a name or a value that ends its quotes and runs the rest as SQL",
          arguments: [("", "\u{301}"), ("", "\u{FE0F}"), ("", "\u{200C}"), ("\u{600}", "")])
    func marksBesideQuotes(before: String, after: String) throws {
        func scalars(_ text: String) -> [Unicode.Scalar] { Array(text.unicodeScalars) }
        let (backtick, quote, backslash, semicolon) = ("`", "'", "\\", ";")
        let name = MySQLTransferSQL.quote("x" + before + backtick + after + " WHERE 1=0")
        #expect(scalars(name) == scalars("`x" + before + backtick + backtick + after + " WHERE 1=0`"))
        let qualified = MySQLTransferSQL.qualifiedName(RelationalObjectRef(database: "d" + before + backtick + after, schema: "", name: "t"))
        #expect(scalars(qualified) == scalars("`d" + before + backtick + backtick + after + "`.`t`"))
        let text = MySQLTransferSQL.literal("x" + before + quote + after + " OR 1=1")
        #expect(scalars(text) == scalars("'x" + before + quote + quote + after + " OR 1=1'"))
        let escaped = MySQLTransferSQL.literal("x" + before + backslash + after)
        #expect(escaped.hasPrefix("_utf8mb4 X'78") && !MySQLQuoting.contains("\\", in: escaped))
        #expect(scalars(MySQLCreateTable.unquote("`x" + before + backtick + backtick + after + "`")) == scalars("x" + before + backtick + after))
        #expect(scalars(MySQLCreateTable.unquote("`" + after + "x`")) == scalars(after + "x"))
        // A semicolon in a body, and one that would end it at the delimiter.
        for inside in [semicolon, semicolon + semicolon] {
            let body = "CREATE PROCEDURE p() SELECT '" + before + inside + after + "'"
            let read = try MySQLDialect(server: nil).batches(in: MySQLTransferSQL.scriptStatement(body))
            #expect(read.count == 1 && scalars(read.first?.text ?? "") == scalars(body), "\(read.map(\.text))")
        }
        #expect(MySQLTransferSQL.delimiter(for: "SELECT '" + before + semicolon + semicolon + after + "'") == "$$")
    }

    @Test("A dump’s string literals escape quotes, backslashes, NUL, line breaks and Ctrl-Z, and keep every other character: catches a value that ends its statement early or changes")
    func dataLiterals() {
        #expect(MySQLTransferSQL.dataLiteral("it's \\ done\n\r\0\u{1A} héllo 🐶") == "'it''s \\\\ done\\n\\r\\0\\Z héllo 🐶'")
        #expect(MySQLTransferSQL.hexLiteral("0A1B") == "0x0A1B")
        #expect(MySQLTransferSQL.hexLiteral("") == "''")
        #expect(MySQLTransferSQL.bitLiteral("101") == "b'101'")
    }

    @Test("Numbers are told from other text exactly as MySQL reads them unquoted: catches a quoted number or an unquoted word")
    func numbers() {
        for text in ["0", "-12", "+3.5", "12345678901234567890.0123456789", "1e10", "-2.5E-3", ".5", "5."] { #expect(MySQLTransferSQL.isNumber(text), "\(text)") }
        for text in ["", "-", "1e", "0x1F", "12a", "1.2.3", "NaN", " 1", "true"] { #expect(!MySQLTransferSQL.isNumber(text), "\(text)") }
    }

    // MARK: Rewrites

    @Test("A DEFINER clause is removed from views, routines, triggers and events, never SQL SECURITY DEFINER or text in the body: catches a dump only the definer’s account can restore")
    func definers() {
        #expect(MySQLTransferSQL.removingDefiner("CREATE ALGORITHM=UNDEFINED DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW `v` AS select 1 AS `a`")
            == "CREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v` AS select 1 AS `a`")
        #expect(MySQLTransferSQL.removingDefiner("CREATE DEFINER='jane'@'10.0.0.%' PROCEDURE `p`() BEGIN SELECT 'DEFINER=`x`@`y`'; END")
            == "CREATE PROCEDURE `p`() BEGIN SELECT 'DEFINER=`x`@`y`'; END")
        #expect(MySQLTransferSQL.removingDefiner("CREATE DEFINER=CURRENT_USER() TRIGGER t BEFORE INSERT ON o FOR EACH ROW SET NEW.a = 1")
            == "CREATE TRIGGER t BEFORE INSERT ON o FOR EACH ROW SET NEW.a = 1")
        #expect(MySQLTransferSQL.removingDefiner("CREATE DEFINER = admin@localhost EVENT e ON SCHEDULE EVERY 1 DAY DO DELETE FROM t")
            == "CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO DELETE FROM t")
        #expect(MySQLTransferSQL.removingDefiner("CREATE TABLE `t` (`DEFINER` int)") == "CREATE TABLE `t` (`DEFINER` int)")
    }

    @Test("A trigger loses FOLLOWS or PRECEDES after FOR EACH ROW, and nothing else: catches a dump naming a trigger it hasn’t made yet")
    func triggerOrder() {
        #expect(MySQLTransferSQL.removingTriggerOrder("CREATE TRIGGER `b` BEFORE INSERT ON `o` FOR EACH ROW PRECEDES `a` SET NEW.x = 1")
            == "CREATE TRIGGER `b` BEFORE INSERT ON `o` FOR EACH ROW SET NEW.x = 1")
        #expect(MySQLTransferSQL.removingTriggerOrder("CREATE TRIGGER b AFTER UPDATE ON o FOR EACH ROW follows a BEGIN END") == "CREATE TRIGGER b AFTER UPDATE ON o FOR EACH ROW BEGIN END")
        let plain = "CREATE TRIGGER b AFTER UPDATE ON o FOR EACH ROW SET @follows = 1"
        #expect(MySQLTransferSQL.removingTriggerOrder(plain) == plain)
    }

    @Test("A statement with semicolons goes between DELIMITER lines with a delimiter its text doesn’t hold, others end with a semicolon: catches a procedure split at its first semicolon")
    func delimiters() {
        #expect(MySQLTransferSQL.scriptStatement("CREATE TABLE t (a int);;\n") == "CREATE TABLE t (a int);\n")
        #expect(MySQLTransferSQL.scriptStatement("CREATE PROCEDURE p() BEGIN SELECT 1; END") == "DELIMITER ;;\nCREATE PROCEDURE p() BEGIN SELECT 1; END;;\nDELIMITER ;\n")
        #expect(MySQLTransferSQL.scriptStatement("CREATE PROCEDURE p() BEGIN SELECT ';;'; END") == "DELIMITER $$\nCREATE PROCEDURE p() BEGIN SELECT ';;'; END$$\nDELIMITER ;\n")
        #expect(MySQLTransferSQL.scriptStatement("CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO SELECT 1", compound: true).hasPrefix("DELIMITER ;;\n"))
        #expect(MySQLTransferSQL.firstWord(of: "  -- note\n /* x */ create table t") == "CREATE")
    }

    @Test("sql_mode gains and loses modes by name, in any case, and the zero-identity statements save and restore it: catches a mode added twice or lost")
    func sqlModes() {
        #expect(MySQLTransferSQL.sqlMode("STRICT_TRANS_TABLES,NO_ZERO_DATE", adding: "NO_AUTO_VALUE_ON_ZERO") == "STRICT_TRANS_TABLES,NO_ZERO_DATE,NO_AUTO_VALUE_ON_ZERO")
        #expect(MySQLTransferSQL.sqlMode("no_auto_value_on_zero", adding: "NO_AUTO_VALUE_ON_ZERO") == "no_auto_value_on_zero")
        #expect(MySQLTransferSQL.sqlMode("ANSI_QUOTES,STRICT_ALL_TABLES", removing: ["ansi_quotes"]) == "STRICT_ALL_TABLES")
        #expect(MySQLTransferSQL.sqlMode("A, NO_AUTO_VALUE_ON_ZERO", has: "no_auto_value_on_zero"))
        let statements = MySQLTransferSQL.keepingZeroIdentity(variable: "v")
        #expect(statements.enable == ["SET @v = @@SESSION.sql_mode, SESSION sql_mode = CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'NO_AUTO_VALUE_ON_ZERO')"])
        #expect(statements.disable == ["SET SESSION sql_mode = @v"])
    }

    // MARK: The LOAD DATA file

    @Test("LOAD DATA names its file, the table and every column, with bytes through UNHEX and BIT values through CONV, its terminators in hex: catches a load that misreads its own file")
    func loadDataStatement() {
        let columns = [MySQLTransferTest.column("id", "int", .integer), MySQLTransferTest.column("photo", "blob", .binary, position: 2),
                       MySQLTransferTest.column("flags", "bit(8)", .bitString, position: 3), MySQLTransferTest.column("ok", "tinyint(1)", .boolean, position: 4)]
        let plan = MySQLLoadDataPlan(table: MySQLTransferTest.orders, columns: columns, fileName: "f.tsv")
        #expect(plan.statement == "LOAD DATA LOCAL INFILE 'f.tsv' INTO TABLE `shop`.`orders` CHARACTER SET utf8mb4 FIELDS TERMINATED BY X'09' ESCAPED BY X'5C' "
            + "LINES TERMINATED BY X'0A' (`id`, @puggledb_v1, @puggledb_v2, `ok`) SET `photo` = UNHEX(@puggledb_v1), `flags` = CAST(CONV(@puggledb_v2, 2, 10) AS UNSIGNED)")
        #expect(plan.fields == [.text, .hex, .bits, .boolean])
        #expect(MySQLLoadDataPlan.field(for: MySQLTransferTest.column("b", "bit(1)", .boolean)) == .bits)
    }

    @Test("Vectors and spatial values travel the way a MySQL 9 server takes them back: a vector’s text through STRING_TO_VECTOR in LOAD DATA, and in dumps and copies vectors and geometries as their own bytes (HEX, then 0x…): catches a VECTOR column given text, which MySQL refuses (6136), or CAST to CHAR, which it can’t do")
    func vectors() {
        let columns = [MySQLTransferTest.column("id", "int", .integer), MySQLTransferTest.column("e", "vector(3)", .vector, position: 2)]
        let plan = MySQLLoadDataPlan(table: MySQLTransferTest.orders, columns: columns, fileName: "f.tsv")
        #expect(plan.fields == [.text, .vector])
        #expect(plan.statement.hasSuffix("(`id`, @puggledb_v1) SET `e` = STRING_TO_VECTOR(@puggledb_v1)"))
        var bytes: [UInt8] = []
        plan.encode(["1", "[1,2.5,-3]"], into: &bytes)
        plan.encode(["2", nil], into: &bytes)
        #expect(MySQLTransferTest.rows(ofLoadFile: bytes) == [["1", "[1,2.5,-3]"], ["2", nil]])
        #expect(MySQLDatabaseDumpData.literal(for: "vector") == .hex && MySQLDatabaseDumpData.travelsAsBytes("vector"))
        #expect(MySQLDatabaseDumpData.travelsAsBytes("point") && MySQLDatabaseDumpData.travelsAsBytes("varbinary") && !MySQLDatabaseDumpData.travelsAsBytes("json"))
        #expect(MySQLScriptingData.form(for: .vector, dataType: "vector") == .hex)
        #expect(MySQLScriptingData.selectItem("e", form: .hex) == "HEX(`e`)")
        // The INSERT writer turns a vector’s text into the vector, and a geometry’s own bytes into the geometry.
        let insert = MySQLDialect(server: nil).insertStatements(into: MySQLTransferTest.orders, columns: [
            RelationalColumn(name: "e", type: RelationalColumnType(name: "vector(3)", category: .vector)),
            RelationalColumn(name: "g", type: RelationalColumnType(name: "point", category: .spatial)),
        ], rows: [["[1,2.5,-3]", "0x000000000101000000000000000000F03F0000000000000040"], [nil, "POINT(1 2)"]], rowsPerStatement: 10)
        #expect(insert == ["INSERT INTO `shop`.`orders` (`e`, `g`) VALUES\n    (STRING_TO_VECTOR('[1,2.5,-3]'), 0x000000000101000000000000000000F03F0000000000000040),\n"
            + "    (NULL, ST_GeomFromText('POINT(1 2)', 0));"])
    }

    @Test("Every awkward value reads back from the file as itself: tabs, line breaks, backslashes, NUL, the text \\N and NULL, empty text and every character: catches a value changed or a NULL lost on the way in")
    func loadDataRoundTrip() {
        let columns = [MySQLTransferTest.column("t", "text", .text), MySQLTransferTest.column("n", "int", .integer, position: 2)]
        let plan = MySQLLoadDataPlan(table: MySQLTransferTest.orders, columns: columns)
        let rows: [RelationalRow] = [["a\tb\nc\rd\\e\0f", "1"], ["\\N", nil], ["NULL", "2"], ["", "3"], ["héllo 🐶 \u{1A}", "-4"], [nil, nil]]
        var bytes: [UInt8] = []
        for row in rows { plan.encode(row, into: &bytes) }
        #expect(MySQLTransferTest.rows(ofLoadFile: bytes) == rows)
    }

    @Test("Bytes, BIT values and booleans travel as hex, binary digits and 1 or 0 whatever text they arrive as: catches a binary value loaded as its text or a BIT loaded as characters")
    func loadDataFields() {
        #expect(MySQLLoadDataPlan.hexDigits(of: "0x0aFF") == "0aFF")
        #expect(MySQLLoadDataPlan.hexDigits(of: "0xABC") == "0ABC")
        #expect(MySQLLoadDataPlan.hexDigits(of: "0x") == "")
        #expect(MySQLLoadDataPlan.hexDigits(of: "hi") == "6869")
        #expect(MySQLLoadDataPlan.binaryDigits(of: "00000101") == "00000101")
        #expect(MySQLLoadDataPlan.binaryDigits(of: "b'101'") == "101")
        #expect(MySQLLoadDataPlan.binaryDigits(of: "0b11") == "11")
        #expect(MySQLLoadDataPlan.binaryDigits(of: "5") == "101")
        #expect(MySQLLoadDataPlan.binaryDigits(of: "true") == "1")
        #expect(MySQLLoadDataPlan.booleanDigit("FALSE") == "0")
        #expect(MySQLLoadDataPlan.booleanDigit("maybe") == nil)
    }

    // MARK: Types and identities

    @Test("An import’s guesses become MySQL’s types: tinyint(1), int, bigint, decimal within MySQL’s limits, double, date, datetime(n), char(36), json and text by length: catches a type MySQL refuses or a column too short")
    func importTypes() {
        let dialect = MySQLDialect(server: nil)
        #expect(dialect.transferTypeName(for: .boolean) == "tinyint(1)")
        #expect(dialect.transferTypeName(for: .integer) == "int")
        #expect(dialect.transferTypeName(for: .bigInteger) == "bigint")
        #expect(dialect.transferTypeName(for: .decimal(precision: 70, scale: 40)) == "decimal(65,30)")
        #expect(dialect.transferTypeName(for: .decimal(precision: 2, scale: 5)) == "decimal(5,5)")
        #expect(dialect.transferTypeName(for: .floatingPoint) == "double")
        #expect(dialect.transferTypeName(for: .date) == "date")
        #expect(dialect.transferTypeName(for: .timestamp(fractionDigits: 0)) == "datetime")
        #expect(dialect.transferTypeName(for: .timestamp(fractionDigits: 9)) == "datetime(6)")
        #expect(dialect.transferTypeName(for: .timestampWithTimeZone(fractionDigits: 3)) == "varchar(40)")
        #expect(dialect.transferTypeName(for: .uuid) == "char(36)")
        #expect(dialect.transferTypeName(for: .json) == "json")
        #expect(dialect.transferTypeName(for: .text(length: 0)) == "varchar(50)")
        #expect(dialect.transferTypeName(for: .text(length: 200)) == "varchar(255)")
        #expect(dialect.transferTypeName(for: .text(length: 300)) == "text")
        #expect(dialect.transferTypeName(for: .text(length: 20_000)) == "mediumtext")
        #expect(dialect.transferTypeName(for: .text(length: 5_000_000)) == "longtext")
        #expect(dialect.transferFractionDigits == 6)
        #expect(dialect.transferBatchSeparator == nil)
    }

    @Test("INSERTs that keep AUTO_INCREMENT values set NO_AUTO_VALUE_ON_ZERO around them, and a table’s identity is its cluster’s writer on Aurora and the server’s UUID elsewhere: catches an id of 0 renumbered, or a reader and a writer taken for two tables")
    func identities() {
        let dialect = MySQLDialect(server: MySQLServerInfo(versionString: "8.0.42", flavor: .auroraMySQL(auroraVersion: "3.10.2")))
        #expect(dialect.transferIdentityInsert(for: MySQLTransferTest.orders).enable.first?.contains("NO_AUTO_VALUE_ON_ZERO") == true)
        let aurora = dialect.transferIdentitySQL(for: MySQLTransferTest.orders) ?? ""
        #expect(aurora.contains("REPLICA_HOST_STATUS") && aurora.contains("INNODB_TABLES") && aurora.contains("t.TABLE_NAME = 'orders'"))
        let plain = MySQLDialect(server: MySQLServerInfo(versionString: "8.4.7")).transferIdentitySQL(for: MySQLTransferTest.orders) ?? ""
        #expect(plain.contains("@@server_uuid") && !plain.contains("REPLICA_HOST_STATUS"))
    }

    @Test("A bulk load refuses generated columns and leaves spatial ones to INSERTs, and the dialect says the same: catches a load the server would refuse part way")
    func refusals() {
        let generated = MySQLTransferTest.column("total", "decimal(10,2)", .decimal, computed: "(`a` * 2)")
        #expect(MySQLBulkLoader.refusal(for: [generated]) == "“total” is a computed column, which a bulk load can’t write.")
        let spatial = MySQLTransferTest.column("place", "point", .spatial)
        #expect(MySQLBulkLoader.refusal(for: [spatial])?.contains("INSERT statements") == true)
        #expect(MySQLDialect(server: nil).bulkLoadRefusal(for: [MySQLTransferTest.column("a", "int", .integer)]) == nil)
    }
}

/// `SHOW CREATE TABLE`’s text read into its parts, and made again for a copy.
@Suite("MySQL table definitions", .timeLimit(.minutes(1)))
struct MySQLCreateTableTests {
    static let orders = """
        CREATE TABLE `orders` (
          `id` int NOT NULL AUTO_INCREMENT,
          `customer_id` int DEFAULT NULL COMMENT 'who, and why;\\n',
          `total` decimal(10,2) NOT NULL DEFAULT '0.00',
          `doubled` decimal(11,2) GENERATED ALWAYS AS ((`total` * 2)) VIRTUAL,
          PRIMARY KEY (`id`),
          UNIQUE KEY `orders_number` (`customer_id`,`total`),
          KEY `customer_id` (`customer_id`),
          FULLTEXT KEY `notes` (`customer_id`),
          CONSTRAINT `orders_ibfk_1` FOREIGN KEY (`customer_id`) REFERENCES `customers` (`id`) ON DELETE CASCADE,
          CONSTRAINT `fk_other` FOREIGN KEY (`total`) REFERENCES `archive`.`totals` (`value`),
          CONSTRAINT `orders_chk_1` CHECK ((`total` >= 0))
        ) ENGINE=InnoDB AUTO_INCREMENT=11 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci
        /*!50100 PARTITION BY HASH (`id`)
        PARTITIONS 2 */
        """

    @Test("Every line is read for what it is, foreign keys with where they point: catches a copy that keeps a key it should add later, or loses a column")
    func reads() throws {
        let table = try #require(MySQLCreateTable(Self.orders))
        #expect(table.lines.count == 11)
        #expect(table.lines.first?.kind == .column(name: "id"))
        #expect(table.autoIncrementColumn == "id")
        #expect(table.foreignKeys.map(\.name) == ["orders_ibfk_1", "fk_other"])
        let other = table.foreignKeys[1]
        #expect(other.referencedDatabase == "archive" && other.referencedTable == "totals" && other.columns == "(`total`)" && other.referencedColumns == "(`value`)")
        #expect(table.foreignKeys[0].actions == "ON DELETE CASCADE")
        #expect(table.options.hasPrefix("ENGINE=InnoDB AUTO_INCREMENT=11") && table.options.hasSuffix("PARTITIONS 2 */"))
        #expect(MySQLCreateTable("CREATE VIEW v AS SELECT 1") == nil)
    }

    @Test("A copy under another name has no foreign keys, its checks renamed, indexes only when asked (the AUTO_INCREMENT column’s key always) and no counter unless identity values are kept: catches a duplicate constraint name or a table MySQL refuses")
    func copyStatement() throws {
        let table = try #require(MySQLCreateTable(Self.orders))
        let target = RelationalObjectRef(database: "archive", schema: "", name: "orders_copy")
        let statement = table.statement(for: target, renamedFrom: "orders", keepsIndexes: false, keepsCounter: false)
        #expect(statement.hasPrefix("CREATE TABLE `archive`.`orders_copy` (\n  `id` int NOT NULL AUTO_INCREMENT,\n"))
        #expect(!statement.contains("FOREIGN KEY") && !statement.contains("KEY `customer_id`") && !statement.contains("FULLTEXT"))
        #expect(statement.contains("UNIQUE KEY `orders_number`") && statement.contains("PRIMARY KEY (`id`)"))
        #expect(statement.contains("CONSTRAINT `orders_copy_chk_1` CHECK ((`total` >= 0))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4"))
        #expect(statement.contains("COMMENT 'who, and why;\\n'"))
        let same = table.statement(for: RelationalObjectRef(database: "archive", schema: "", name: "orders"), renamedFrom: "orders", keepsIndexes: true, keepsCounter: true)
        #expect(same.contains("CONSTRAINT `orders_chk_1`") && same.contains("KEY `customer_id`") && same.contains("AUTO_INCREMENT=11"))
        let keyed = try #require(MySQLCreateTable("CREATE TABLE `t` (\n  `n` int NOT NULL AUTO_INCREMENT,\n  KEY `n` (`n`)\n) ENGINE=InnoDB"))
        #expect(keyed.statement(for: target, renamedFrom: "t", keepsIndexes: false, keepsCounter: true).contains("KEY `n` (`n`)"))
        // Of two columns whose names differ only in how an accent is written, only the AUTO_INCREMENT one's key stays.
        let (composed, decomposed) = ("caf\u{E9}", "cafe\u{301}")
        let twins = try #require(MySQLCreateTable("CREATE TABLE `t` (\n  `\(composed)` int NOT NULL AUTO_INCREMENT,\n  `\(decomposed)` int NOT NULL,\n"
            + "  KEY `k1` (`\(composed)`),\n  KEY `k2` (`\(decomposed)`)\n) ENGINE=InnoDB"))
        let kept = twins.statement(for: target, renamedFrom: "t", keepsIndexes: false, keepsCounter: true)
        #expect(kept.contains("KEY `k1`") && !kept.contains("KEY `k2`"), "\(kept)")
    }

    @Test("A table, column or check whose name holds line breaks, or looks like another line of the definition, is read whole, and only a check’s own name changes: catches a copy that takes SQL in a name for its definition")
    func namesThatLookLikeLines() throws {
        let definition = "CREATE TABLE `t\n(` (\n  `id` int NOT NULL,\n  `a\n  KEY ``b` int DEFAULT NULL,\n  `c\n) ENGINE=MyISAM,` int DEFAULT NULL,\n  KEY `k` (`id`),\n"
            + "  CONSTRAINT `t_chk` CHECK ((`id` <> _utf8mb4'CONSTRAINT `t_chk`'))\n) ENGINE=InnoDB"
        let table = try #require(MySQLCreateTable(definition))
        #expect(table.lines.map(\.kind) == [.column(name: "id"), .column(name: "a\n  KEY `b"), .column(name: "c\n) ENGINE=MyISAM,"), .index(firstColumn: "id"), .check(name: "t_chk")])
        #expect(table.options == "ENGINE=InnoDB")
        let same = table.statement(for: RelationalObjectRef(database: "", schema: "", name: "t\n("), renamedFrom: "t\n(", keepsIndexes: true, keepsCounter: true)
        #expect(same == definition)
        let copy = table.statement(for: RelationalObjectRef(database: "", schema: "", name: "u"), renamedFrom: "t", keepsIndexes: false, keepsCounter: true)
        #expect(copy == "CREATE TABLE `u` (\n  `id` int NOT NULL,\n  `a\n  KEY ``b` int DEFAULT NULL,\n  `c\n) ENGINE=MyISAM,` int DEFAULT NULL,\n"
            + "  CONSTRAINT `u_chk` CHECK ((`id` <> _utf8mb4'CONSTRAINT `t_chk`'))\n) ENGINE=InnoDB")
    }

    @Test("A foreign key is added back pointing at the copy of its table, under the copy’s name: catches a copy whose key still points at the original")
    func foreignKeyStatement() throws {
        let key = try #require(MySQLForeignKeyText("CONSTRAINT `orders_ibfk_1` FOREIGN KEY (`customer_id`) REFERENCES `customers` (`id`) ON DELETE CASCADE"))
        #expect(key.referenced(in: "shop") == RelationalObjectRef(database: "shop", schema: "", name: "customers"))
        let statement = key.addStatement(to: RelationalObjectRef(database: "archive", schema: "", name: "orders"),
                                         pointingAt: RelationalObjectRef(database: "archive", schema: "", name: "customers"), name: "orders_ibfk_1")
        #expect(statement == "ALTER TABLE `archive`.`orders` ADD CONSTRAINT `orders_ibfk_1` FOREIGN KEY (`customer_id`) REFERENCES `archive`.`customers` (`id`) ON DELETE CASCADE")
    }
}

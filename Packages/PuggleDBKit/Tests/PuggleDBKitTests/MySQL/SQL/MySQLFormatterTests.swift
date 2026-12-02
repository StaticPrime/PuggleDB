import Foundation
import Testing
@testable import PuggleDBKit

/// The MySQL formatter: clauses on lines of their own, subqueries and stored programs’ blocks indented, keywords in
/// capitals, `DELIMITER` lines and delimiters kept, and nothing but layout and keyword case ever changed.
@Suite("MySQL formatting", .timeLimit(.minutes(1)))
struct MySQLFormatterTests {
    private func format(_ sql: String) -> String { MySQLSyntaxTesting.dialect.format(sql) }

    /// Statements and how they’re laid out.
    static let layouts: [(sql: String, formatted: String)] = [
        ("select a, b from t where a = 1 and b between 2 and 3 or c is null order by a desc limit 10",
         "SELECT a, b\nFROM t\nWHERE a = 1\n    AND b BETWEEN 2 AND 3\n    OR c IS NULL\nORDER BY a DESC\nLIMIT 10"),
        ("select o.id, c.name from orders o inner join customers c on c.id = o.customer_id left join notes n on n.order_id = o.id",
         "SELECT o.id, c.name\nFROM orders o\nINNER JOIN customers c ON c.id = o.customer_id\nLEFT JOIN notes n ON n.order_id = o.id"),
        ("insert into t (a, b) values (1, 'x'), (2, 'y')", "INSERT INTO t (a, b)\nVALUES\n    (1, 'x'),\n    (2, 'y')"),
        ("insert into t (a) values (1) on duplicate key update a = values(a) + 1",
         "INSERT INTO t (a)\nVALUES (1)\nON DUPLICATE KEY UPDATE a = VALUES(a) + 1"),
        ("update t set a = 1, b = 2 where id = 3", "UPDATE t\nSET a = 1, b = 2\nWHERE id = 3"),
        ("delete from t where id in (select id from u where x > 1)",
         "DELETE FROM t\nWHERE id IN (\n    SELECT id\n    FROM u\n    WHERE x > 1\n)"),
        ("with c as (select id from t), d as (select * from c) select * from d",
         "WITH c AS (\n    SELECT id\n    FROM t\n),\nd AS (\n    SELECT *\n    FROM c\n)\nSELECT *\nFROM d"),
        ("select a from t union all select b from u group by b having count(*) > 1",
         "SELECT a\nFROM t\nUNION ALL\nSELECT b\nFROM u\nGROUP BY b\nHAVING count(*) > 1"),
        ("select id, row_number() over (partition by c order by d desc) as rn from o for update",
         "SELECT id, row_number() OVER (PARTITION BY c ORDER BY d DESC) AS rn\nFROM o\nFOR UPDATE"),
        ("set @x = -1; select case when a > 0 then -1 else +1 end, @y * -2, 3 - -4 from t",
         "SET @x = -1;\nSELECT CASE WHEN a > 0 THEN -1 ELSE +1 END, @y * -2, 3 - -4\nFROM t"),
        ("select o.order_id, o.customer_id, o.order_date, o.ship_date, o.total_amount, o.status_code from shop.orders as o",
         "SELECT\n    o.order_id,\n    o.customer_id,\n    o.order_date,\n    o.ship_date,\n    o.total_amount,\n    o.status_code\nFROM shop.orders AS o"),
        ("create table t (id int not null auto_increment, name varchar(100) null, primary key (id)) engine=InnoDB",
         "CREATE TABLE t (\n    id int NOT NULL AUTO_INCREMENT,\n    name varchar(100) NULL,\n    PRIMARY KEY (id)\n) ENGINE = InnoDB"),
        ("create view v as select a from t", "CREATE VIEW v AS\nSELECT a\nFROM t"),
        ("select `order`, 'it''s', _utf8mb4'x', 0x1F, @@sql_mode, json_col->>'$.a' from `Order Lines`",
         "SELECT `order`, 'it''s', _utf8mb4'x', 0x1F, @@sql_mode, json_col ->> '$.a'\nFROM `Order Lines`"),
        ("explain select a from t", "EXPLAIN SELECT a\nFROM t"),
        ("create user 'jane'@'%' identified by 'x'", "CREATE USER 'jane'@'%' IDENTIFIED BY 'x'"),
        ("show tables from shop like 'o%'", "SHOW TABLES FROM shop LIKE 'o%'"),
    ]

    @Test("Statements are laid out clause by clause, subqueries indented, keywords in capitals: catches a query left on one long line", arguments: layouts)
    func layout(_ example: (sql: String, formatted: String)) {
        #expect(format(example.sql) == example.formatted)
    }

    @Test("A stored program’s body is laid out block by block: BEGIN … END, IF, ELSE, loops and handlers indented: catches a procedure left on one line")
    func storedProgram() {
        let sql = "create procedure p(in a int) begin declare x int default 0; declare exit handler for sqlexception begin rollback; end; "
            + "if a > 0 then set x = a; elseif a = 0 then set x = 1; else set x = 0; end if; lbl: while x > 0 do set x = x - 1; end while lbl; select x; end"
        #expect(format(sql) == """
        CREATE PROCEDURE p(IN a int)
        BEGIN
            DECLARE x int DEFAULT 0;
            DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN
                ROLLBACK;
            END;
            IF a > 0 THEN
                SET x = a;
            ELSEIF a = 0 THEN
                SET x = 1;
            ELSE
                SET x = 0;
            END IF;
            lbl: WHILE x > 0 DO
                SET x = x - 1;
            END WHILE lbl;
            SELECT x;
        END
        """)
    }

    @Test("CASE statements, REPEAT and simple bodies: WHEN on a line of its own, a trigger’s or function’s statement after its header: catches a body glued to its header")
    func moreBodies() {
        let trigger = "create trigger trg before insert on t for each row set new.a = 1"
        #expect(format(trigger) == "CREATE TRIGGER trg BEFORE INSERT ON t FOR EACH ROW\nSET new.a = 1")
        let cases = "create procedure p() begin case x when 1 then select 1; else select 2; end case; repeat set x = x + 1; until x > 5 end repeat; end"
        #expect(format(cases) == """
        CREATE PROCEDURE p()
        BEGIN
            CASE x
            WHEN 1 THEN
                SELECT 1;
            ELSE
                SELECT 2;
            END CASE;
            REPEAT
                SET x = x + 1;
            UNTIL x > 5 END REPEAT;
        END
        """)
    }

    @Test("DELIMITER lines and delimiters stay as written, on their lines, and blank lines between statements are kept: catches // moved off its END")
    func delimiters() {
        let script = "delimiter //\ncreate procedure p() begin select 1; end//\n\ndelimiter ;\nselect 2;\n"
        #expect(format(script) == "delimiter //\nCREATE PROCEDURE p()\nBEGIN\n    SELECT 1;\nEND//\n\ndelimiter ;\nSELECT 2;\n")
        #expect(format("select 1 \\G select 2;") == "SELECT 1 \\G\nSELECT 2;")
        #expect(format("DELIMITER $$\nselect 1 $$\nDELIMITER ;") == "DELIMITER $$\nSELECT 1 $$\nDELIMITER ;")
    }

    @Test("Comments stay where they were, on their line or a line of their own, and what follows a line comment carries on below it: catches code swallowed by a comment")
    func comments() {
        #expect(format("select a, -- first\n  b /* second */, c\nfrom t # the table\nwhere x = 1")
                == "SELECT a, -- first\n    b /* second */, c\nFROM t # the table\nWHERE x = 1")
        #expect(format("-- leading\nselect 1; -- trailing\n\n/* block */\nselect 2;") == "-- leading\nSELECT 1; -- trailing\n\n/* block */\nSELECT 2;")
        #expect(format("select 1 -- before the semicolon\n;") == "SELECT 1 -- before the semicolon\n;")
    }

    @Test("/*! comments and hints keep their markers and their code, laid out like the rest: catches a dump’s conditional comment broken")
    func conditionalComments() {
        #expect(format("/*!40101 set names utf8mb4 */;") == "/*!40101 SET NAMES utf8mb4 */;")
        #expect(format("select /*+ BKA(t1) NO_BKA(t2) */ a from t1") == "SELECT /*+ BKA(t1) NO_BKA(t2) */ a\nFROM t1")
    }

    @Test("Names, literals and the case of names, functions and types stay as written; only keywords change case: catches a column called status written STATUS")
    func onlyKeywordsChangeCase() {
        #expect(format("select status, Name, count(*) from `Data` d where d.type = 'Select'") == "SELECT status, Name, count(*)\nFROM `Data` d\nWHERE d.type = 'Select'")
    }

    @Test("Text that isn’t finished comes back as it was: catches a half-written query mangled while it’s typed")
    func unfinishedText() {
        for sql in ["select 'open", "select (a from t", "select a) from t", "select /* open", "select `open", "/*!40101 set names utf8"] {
            #expect(format(sql) == sql)
        }
    }

    @Test("Formatting twice changes nothing more, and the result reads as the same statements: catches a layout that drifts or splits a statement")
    func stableAndSafe() {
        for (sql, _) in Self.layouts {
            let once = format(sql)
            #expect(format(once) == once, "\(sql)")
            #expect(MySQLSyntaxTesting.statementTexts(once).count == MySQLSyntaxTesting.statementTexts(sql).count)
        }
    }
}

import Foundation
import Testing
@testable import PuggleDBKit

/// The T-SQL formatter: clauses on lines of their own, blocks and subqueries indented, keywords in capitals, and
/// nothing but layout and keyword case ever changed.
@Suite("SQL Server formatting", .timeLimit(.minutes(1)))
struct SQLServerFormatterTests {
    private func format(_ sql: String) -> String { SyntaxTesting.dialect.format(sql) }

    /// Statements and how they’re laid out.
    static let layouts: [(sql: String, formatted: String)] = [
        ("select a, b from t where a = 1 and b between 2 and 3 or c is null order by a desc",
         "SELECT a, b\nFROM t\nWHERE a = 1\n    AND b BETWEEN 2 AND 3\n    OR c IS NULL\nORDER BY a DESC"),
        ("select o.id, c.name from dbo.orders o inner join dbo.customers c on c.id = o.customer_id left join dbo.notes n on n.order_id = o.id",
         "SELECT o.id, c.name\nFROM dbo.orders o\nINNER JOIN dbo.customers c ON c.id = o.customer_id\nLEFT JOIN dbo.notes n ON n.order_id = o.id"),
        ("insert into t (a, b) values (1, 'x'), (2, 'y')", "INSERT INTO t (a, b)\nVALUES\n    (1, 'x'),\n    (2, 'y')"),
        ("update t set a = 1, b = 2 where id = 3", "UPDATE t\nSET a = 1, b = 2\nWHERE id = 3"),
        ("with c as (select id from t), d as (select * from c) select * from d where id in (select id from u)",
         "WITH c AS (\n    SELECT id\n    FROM t\n),\nd AS (\n    SELECT *\n    FROM c\n)\nSELECT *\nFROM d\nWHERE id IN (\n    SELECT id\n    FROM u\n)"),
        ("if @x = 1 begin select 1; update t set a = 1 end else if @x = 2 print 'two' else begin print 'other' end",
         "IF @x = 1\nBEGIN\n    SELECT 1;\n    UPDATE t\n    SET a = 1\nEND\nELSE IF @x = 2\n    PRINT 'two'\nELSE\nBEGIN\n    PRINT 'other'\nEND"),
        ("begin try select 1/0 end try begin catch throw; end catch", "BEGIN TRY\n    SELECT 1 / 0\nEND TRY\nBEGIN CATCH\n    THROW;\nEND CATCH"),
        ("create procedure dbo.p @id int as begin set nocount on; select * from t where id = @id end",
         "CREATE PROCEDURE dbo.p @id int\nAS\nBEGIN\n    SET NOCOUNT ON;\n    SELECT *\n    FROM t\n    WHERE id = @id\nEND"),
        ("create table dbo.t (id int not null primary key, name nvarchar(100) null)",
         "CREATE TABLE dbo.t (\n    id int NOT NULL PRIMARY KEY,\n    name nvarchar(100) NULL\n)"),
        ("merge into t using s on t.id = s.id when matched then update set t.a = s.a when not matched by target then insert (id) values (s.id);",
         "MERGE INTO t\nUSING s\nON t.id = s.id\nWHEN MATCHED THEN\n    UPDATE SET t.a = s.a\nWHEN NOT MATCHED BY TARGET THEN\n    INSERT (id) VALUES (s.id);"),
        ("select a from t union all select b from u order by 1 offset 10 rows fetch next 5 rows only",
         "SELECT a\nFROM t\nUNION ALL\nSELECT b\nFROM u\nORDER BY 1\nOFFSET 10 ROWS FETCH NEXT 5 ROWS ONLY"),
        ("select id, row_number() over (partition by c order by d desc) as rn from o for xml path('o') option (recompile)",
         "SELECT id, row_number() OVER (PARTITION BY c ORDER BY d DESC) AS rn\nFROM o\nFOR XML PATH('o')\nOPTION (RECOMPILE)"),
        ("set @x = -1; select case when a > 0 then -1 else +1 end, @y * -2, 3 - -4 from t",
         "SET @x = -1;\nSELECT CASE WHEN a > 0 THEN -1 ELSE +1 END, @y * -2, 3 - -4\nFROM t"),
        ("select o.order_id, o.customer_id, o.order_date, o.ship_date, o.total_amount, o.status_code from dbo.orders as o",
         "SELECT\n    o.order_id,\n    o.customer_id,\n    o.order_date,\n    o.ship_date,\n    o.total_amount,\n    o.status_code\nFROM dbo.orders AS o"),
        ("create view dbo.v with schemabinding as select a from dbo.t", "CREATE VIEW dbo.v WITH SCHEMABINDING\nAS\nSELECT a\nFROM dbo.t"),
        ("while @i < 10 begin set @i += 1 end", "WHILE @i < 10\nBEGIN\n    SET @i += 1\nEND"),
        ("select [Order Lines].[Total], N'it''s', 0x1F, $12.50 from [Order Lines]",
         "SELECT [Order Lines].[Total], N'it''s', 0x1F, $12.50\nFROM [Order Lines]"),
    ]

    @Test("Statements are laid out clause by clause, blocks and subqueries indented: catches a query left on one long line", arguments: layouts)
    func layout(_ example: (sql: String, formatted: String)) {
        #expect(format(example.sql) == example.formatted)
    }

    @Test("Comments stay where they were, on their line or a line of their own, and what follows a line comment carries on below it: catches code swallowed by a comment")
    func comments() {
        #expect(format("select a, -- first\n  b /* second */, c\nfrom t -- the table\nwhere x = 1")
                == "SELECT a, -- first\n    b /* second */, c\nFROM t -- the table\nWHERE x = 1")
        #expect(format("-- leading\nselect 1 -- trailing\n\n/* block */\nselect 2") == "-- leading\nSELECT 1 -- trailing\n\n/* block */\nSELECT 2")
    }

    @Test("GO lines and script commands keep lines of their own, blank lines between statements are kept, and a final line break too: catches a GO joined to a statement")
    func scriptLines() {
        #expect(format("select 1\ngo 3\n\nselect 2\n") == "SELECT 1\nGO 3\n\nSELECT 2\n")
        #expect(format(":setvar x 1\nselect $(x)\ngo") == ":setvar x 1\nSELECT $(x)\nGO")
        #expect(format("SELECT 1\r\nGO\r\nSELECT 2") == "SELECT 1\nGO\nSELECT 2")
    }

    @Test("Names, literals and the case of names and functions stay as written; only keywords change case: catches a column called name written NAME")
    func onlyKeywordsChangeCase() {
        let formatted = format("select name, Status, count(*) from [dbo].[Data] d where d.type = N'Select'")
        #expect(formatted == "SELECT name, Status, count(*)\nFROM [dbo].[Data] d\nWHERE d.type = N'Select'")
    }

    @Test("Text that isn’t finished comes back as it was: catches a half-written query mangled while it’s typed")
    func unfinishedText() {
        for sql in ["select 'open", "select (a from t", "select a) from t", "select /* open", "select [open"] {
            #expect(format(sql) == sql)
        }
    }

    @Test("Formatting twice changes nothing more, and the result reads as the same statements: catches a layout that drifts or splits a statement")
    func stableAndSafe() {
        for (sql, _) in Self.layouts {
            let once = format(sql)
            #expect(format(once) == once)
            #expect(SyntaxTesting.statementTexts(once).count == SyntaxTesting.statementTexts(sql).count)
        }
    }
}

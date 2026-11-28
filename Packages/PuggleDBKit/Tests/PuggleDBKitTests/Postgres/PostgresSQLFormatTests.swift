import Foundation
import Testing
@testable import PuggleDBKit

/// Format: SQL laid out to read, its names, literals and comments untouched.
@Suite("PostgreSQL formatting")
struct PostgresSQLFormatTests {
    @Test("A query: a clause to a line, joins on lines of their own, AND and OR starting lines, keywords in upper case")
    func select() {
        let sql = "select o.id, c.name, sum(o.total) as total from orders o join customers c on c.id = o.customer_id left outer join lines l using (order_id) "
            + "where o.status = 'paid' and o.total > 100 or c.vip group by o.id, c.name having count(*) > 1 order by total desc nulls last limit 10 offset 20;"
        #expect(PostgresSQL.format(sql) == """
        SELECT o.id, c.name, sum(o.total) AS total
        FROM orders o
        JOIN customers c ON c.id = o.customer_id
        LEFT OUTER JOIN lines l USING (order_id)
        WHERE o.status = 'paid'
          AND o.total > 100
          OR c.vip
        GROUP BY o.id, c.name
        HAVING count(*) > 1
        ORDER BY total DESC NULLS LAST
        LIMIT 10 OFFSET 20;
        """)
    }

    @Test("Sub-queries are indented inside their parentheses; BETWEEN's AND doesn't start a line")
    func subqueries() {
        let sql = "select * from (select a, b from t where x) as s join lateral (select 1) l on true where exists (select 1 from u where u.id = s.a) "
            + "and d between 1 and 2 order by 1"
        #expect(PostgresSQL.format(sql) == """
        SELECT *
        FROM (
          SELECT a, b
          FROM t
          WHERE x
        ) AS s
        JOIN LATERAL (
          SELECT 1
        ) l ON TRUE
        WHERE EXISTS (
          SELECT 1
          FROM u
          WHERE u.id = s.a
        )
          AND d BETWEEN 1 AND 2
        ORDER BY 1
        """)
    }

    @Test("WITH queries, set operations, and a long select list one item to a line with a CASE laid out")
    func withAndCase() {
        #expect(PostgresSQL.format("with recursive r(n) as (select 1 union all select n + 1 from r where n < 10), x as materialized (select 2) select * from r") == """
        WITH RECURSIVE r(n) AS (
          SELECT 1
          UNION ALL
          SELECT n + 1
          FROM r
          WHERE n < 10
        ), x AS MATERIALIZED (
          SELECT 2
        )
        SELECT *
        FROM r
        """)
        #expect(PostgresSQL.format("select case when total > 100 then 'big' when total > 10 then 'medium' else 'small' end as size, case status when 'a' then 1 end from orders") == """
        SELECT
          CASE
            WHEN total > 100 THEN 'big'
            WHEN total > 10 THEN 'medium'
            ELSE 'small'
          END AS size,
          CASE status WHEN 'a' THEN 1 END
        FROM orders
        """)
    }

    @Test("INSERT, UPDATE, DELETE and MERGE")
    func changes() {
        #expect(PostgresSQL.format("insert into orders (id, status) values (1, 'new'), (2, 'paid') on conflict (id) do update set status = excluded.status returning *") == """
        INSERT INTO orders (id, status)
        VALUES
          (1, 'new'),
          (2, 'paid')
        ON CONFLICT (id) DO UPDATE
        SET status = excluded.status
        RETURNING *
        """)
        #expect(PostgresSQL.format("insert into t (a) values (-1)") == "INSERT INTO t (a)\nVALUES (-1)")
        #expect(PostgresSQL.format("insert into t default values") == "INSERT INTO t DEFAULT VALUES")
        #expect(PostgresSQL.format("update orders set status = 'shipped', shipped_at = now() where id = any($1) returning id") == """
        UPDATE orders
        SET status = 'shipped', shipped_at = now()
        WHERE id = ANY ($1)
        RETURNING id
        """)
        #expect(PostgresSQL.format("delete from orders o using customers c where c.id = o.customer_id and c.deleted") == """
        DELETE FROM orders o
        USING customers c
        WHERE c.id = o.customer_id
          AND c.deleted
        """)
        #expect(PostgresSQL.format("merge into t using s on t.id = s.id when matched then update set a = s.a when not matched then insert (id) values (s.id)") == """
        MERGE INTO t
        USING s ON t.id = s.id
        WHEN MATCHED THEN UPDATE SET a = s.a
        WHEN NOT MATCHED THEN INSERT (id) VALUES (s.id)
        """)
    }

    @Test("CREATE TABLE's columns go one to a line; other statements stay on one line")
    func definitions() {
        #expect(PostgresSQL.format("create table if not exists public.orders (id bigint generated always as identity primary key, total numeric(10,2) not null default 0, constraint positive check (total >= 0))") == """
        CREATE TABLE IF NOT EXISTS public.orders (
          id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
          total numeric(10, 2) NOT NULL DEFAULT 0,
          CONSTRAINT positive CHECK (total >= 0)
        )
        """)
        #expect(PostgresSQL.format("alter table orders   add column note text") == "ALTER TABLE orders ADD COLUMN note text")
        #expect(PostgresSQL.format("grant select, insert on table orders to bob") == "GRANT SELECT, INSERT ON TABLE orders TO bob")
        #expect(PostgresSQL.format("create view v as select a from t") == "CREATE VIEW v AS\nSELECT a\nFROM t")
        #expect(PostgresSQL.format("explain (analyze, buffers) select 1") == "EXPLAIN (ANALYZE, BUFFERS)\nSELECT 1")
    }

    @Test("Names, literals, types, casts and operators keep their text; spacing is evened out")
    func keepingText() {
        #expect(PostgresSQL.format(#"select ',' as "Weird ; Name", E'it\'s', $$ a  b $$ from "T""#)
                    == #"SELECT ',' AS "Weird ; Name", E'it\'s', $$ a  b $$"# + "\nFROM \"T\"")
        #expect(PostgresSQL.format("select x::Timestamptz, a[1], -c, d - -1, e->>'k', +f from t") == "SELECT x::Timestamptz, a[1], -c, d - -1, e ->> 'k', +f\nFROM t")
        #expect(PostgresSQL.format("  SELECT   *\n\n  FROM   t  ") == "SELECT *\nFROM t")
        #expect(PostgresSQL.format("select my_function(1), count(*), array[1, 2] from t") == "SELECT my_function(1), count(*), ARRAY[1, 2]\nFROM t")
    }

    @Test("Comments stay where they were; statements are a blank line apart; COPY's data is left alone")
    func commentsAndScripts() {
        #expect(PostgresSQL.format("-- first\nselect 1; -- trailing\n/* between */\nselect 2;\n") == """
        -- first
        SELECT 1; -- trailing

        /* between */
        SELECT 2;

        """)
        #expect(PostgresSQL.format("select a /* why */ from t -- done") == "SELECT a /* why */\nFROM t -- done")
        #expect(PostgresSQL.format("copy t from stdin;\n1\t2\n\\.\nselect 1;") == "COPY t FROM STDIN;\n1\t2\n\\.\n\nSELECT 1;")
    }

    @Test("Text that doesn't parse comes back as it was")
    func unparsed() {
        for text in ["select 'unclosed", "select (1", "select 1)", #"select "open"#, "select /* open", "select $a$ open"] {
            #expect(PostgresSQL.format(text) == text)
        }
        #expect(PostgresSQL.format("") == "")
    }

    @Test("Formatting twice changes nothing more, and the tokens are the same but for the case of words")
    func stable() {
        let samples = [
            "select a, b from t where x in (select y from u) and z like 'a%' order by 1",
            "with a as (select 1) insert into t select * from a returning *",
            "update t set a = (select max(b) from u where u.id = t.id) where c",
            "select case when a then 1 when b then 2 end, count(*) filter (where y) over (partition by z order by w rows between unbounded preceding and current row) from t",
            "begin; lock table t in access exclusive mode; truncate t; commit;",
            "select 1 -- one\n, 2 /* two */, 3",
        ]
        for sample in samples {
            let once = PostgresSQL.format(sample)
            #expect(PostgresSQL.format(once) == once, "\(sample)")
            let before = PGSource(sample)
            let after = PGSource(once)
            #expect(before.tokens.map { before.word($0) ?? before.text(of: $0) } == after.tokens.map { after.word($0) ?? after.text(of: $0) })
        }
    }
}

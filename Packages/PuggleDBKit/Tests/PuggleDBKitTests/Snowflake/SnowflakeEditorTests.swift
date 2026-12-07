import Foundation
import Testing
@testable import PuggleDBKit

/// What Snowflake's editor shows and offers: coloring, layout, completions and Parameter Info.
@Suite("Snowflake editor")
struct SnowflakeEditorTests {
    let dialect = SnowflakeDialect()

    @Test("Coloring: keywords, functions, types, names, stages, parameters, variables, strings, numbers and comments")
    func coloring() {
        let text = "SELECT COUNT(*), \"Name\", a::NUMBER(10,2), v:path, $1, $total, :id, ? FROM @stage/x -- c\nWHERE d = $$it's$$ AND x = 1.5e3"
        let tokens = dialect.tokens(in: text)
        func kind(of piece: String, from start: Int = 0) -> RelationalTokenKind? {
            let range = (text as NSString).range(of: piece, range: NSRange(location: start, length: (text as NSString).length - start))
            return tokens.first { $0.range.location == range.location }?.kind
        }
        #expect(kind(of: "SELECT") == .keyword && kind(of: "COUNT") == .function && kind(of: "\"Name\"") == .quotedIdentifier)
        #expect(kind(of: "NUMBER") == .type && kind(of: "10") == .number && kind(of: "path") == .identifier)
        #expect(kind(of: "$1") == .variable && kind(of: "$total") == .variable && kind(of: ":id") == .parameter && kind(of: "?") == .parameter)
        #expect(kind(of: "@stage/x") == .identifier && kind(of: "-- c") == .comment && kind(of: "$$it's$$") == .string && kind(of: "1.5e3") == .number)

        let block = "DECLARE n NUMBER; BEGIN n := 1; RETURN :n; END"
        let blockTokens = dialect.tokens(in: block)
        let colon = (block as NSString).range(of: ":n").location
        #expect(blockTokens.first { $0.range.location == colon }?.kind == .variable)
        #expect(blockTokens.first { $0.range.location == 10 }?.kind == .type)
        let cast = dialect.tokens(in: "SELECT CAST(x AS VARCHAR(10)), TRY_CAST(y AS DATE)")
        #expect(cast.filter { $0.kind == .type }.count == 2)
    }

    @Test("Layout: clauses on lines of their own, keywords and types in capitals, names, paths and blocks as written")
    func format() {
        let sql = "select a, b from shop.public.orders o join lines l on l.id = o.id where a = 1 and v:Name = 'x' group by a order by b desc limit 10; "
            + "insert into t (a, b) values (1, 'x'); update t set a = 1 where b = 2"
        #expect(dialect.format(sql) == """
            SELECT a, b
            FROM shop.public.orders o
            JOIN lines l ON l.id = o.id
            WHERE a = 1 AND v:Name = 'x'
            GROUP BY a
            ORDER BY b DESC
            LIMIT 10;

            INSERT INTO t (a, b)
            VALUES (1, 'x');

            UPDATE t
            SET a = 1
            WHERE b = 2
            """)
        let create = "create or replace transient table t (id number(38,0) not null, note varchar(10) comment 'x', constraint pk primary key (id)) comment = 'y'"
        #expect(dialect.format(create) == """
            CREATE OR REPLACE TRANSIENT TABLE t (
              id NUMBER(38, 0) NOT NULL,
              note VARCHAR(10) COMMENT 'x',
              CONSTRAINT pk PRIMARY KEY (id)
            ) COMMENT = 'y'
            """)
        #expect(dialect.format("create table t as select count(*) as n from u") == "CREATE TABLE t AS\nSELECT count(*) AS n\nFROM u")
        #expect(dialect.format("-- first\nselect 1;\n-- second\nselect 2; -- after") == "-- first\nSELECT 1;\n\n-- second\nSELECT 2; -- after")
        #expect(dialect.format("begin\n  select 1;\nend;\nselect x from t where y is distinct from z")
            == "begin\n  select 1;\nend;\n\nSELECT x\nFROM t\nWHERE y IS DISTINCT FROM z")
        #expect(dialect.format("select arr[0], {'a': 1}, [1, 2] from t") == "SELECT arr[0], {'a':1}, [1, 2]\nFROM t")
        #expect(dialect.format("select 'open") == "select 'open")
    }

    @Test("Completions from the catalog: objects where a table goes, schemas after a database, columns after a table or its alias")
    func completions() {
        let orders = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")
        let lines = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "lines")
        let reps = RelationalObjectRef(database: "SHOP", schema: "SALES", name: "REPS")
        func object(_ ref: RelationalObjectRef, _ kind: RelationalObjectKind = .table) -> RelationalObject {
            RelationalObject(ref: ref, kind: kind)
        }
        let number = RelationalColumnType(name: "NUMBER(38,0)", category: .integer)
        let text = RelationalColumnType(name: "VARCHAR(16777216)", category: .text)
        let catalog = RelationalCompletionCatalog(database: "SHOP", databases: ["SHOP", "OTHER"], schemas: ["PUBLIC", "SALES"], defaultSchemas: ["PUBLIC"],
                                                  objects: [object(orders), object(lines, .view), object(reps)],
                                                  columns: [orders: [RelationalColumnInfo(name: "ID", position: 1, type: number),
                                                                     RelationalColumnInfo(name: "note", position: 2, type: text)]])
        func items(_ script: String, at cursor: Int? = nil) -> [String] {
            dialect.completions(in: script, cursor: cursor ?? (script as NSString).length, catalog: catalog).completions.items.map(\.text)
        }
        let tables = items("SELECT * FROM ")
        #expect(tables.contains("ORDERS") && tables.contains("\"lines\"") && tables.contains("PUBLIC") && tables.contains("SALES")
            && tables.contains("OTHER") && tables.contains("FLATTEN") && !tables.contains("REPS"))
        #expect(items("SELECT * FROM SALES.") == ["REPS"])
        #expect(items("SELECT * FROM SHOP.SALES.R") == ["REPS"])
        #expect(Set(items("SELECT * FROM SHOP.")) == ["PUBLIC", "SALES"])
        #expect(items("SELECT o. FROM ORDERS o", at: 9) == ["ID", "\"note\""])
        #expect(items("SELECT ORDERS.n FROM SHOP.PUBLIC.ORDERS", at: 15) == ["\"note\""])
        let inside = dialect.completions(in: "SELECT I FROM ORDERS", cursor: 8, catalog: catalog)
        #expect(inside.completions.items.map(\.text).contains("ID") && inside.completions.items.map(\.text).contains("IFF") && inside.missingColumns.isEmpty)
        #expect(dialect.completions(in: "SELECT  FROM SALES.REPS", cursor: 7, catalog: catalog).missingColumns == [reps])
        #expect(Set(items("USE DATABASE ")) == ["SHOP", "OTHER"])
        #expect(items("").contains("SELECT") && items("SELECT 1; ").contains("CREATE TABLE"))
        #expect(Set(items("SELECT 1; CREATE T")) == ["TABLE", "TRANSIENT TABLE", "TEMPORARY TABLE", "TASK"])
        #expect(Set(items("insert ")) == ["INTO", "OVERWRITE INTO", "ALL"])
    }

    @Test("Parameter Info: the innermost built-in call around the cursor, its argument, and repeating arguments")
    func signatures() throws {
        let help = try #require(SnowflakeSignatures.signatureHelp(in: "SELECT DATEADD(day, 1, ", cursor: 23))
        #expect(help.name == "DATEADD" && help.activeParameter == 2 && help.label.hasPrefix("DATEADD(date_or_time_part, value, date_or_time_expr)"))
        #expect(help.parameterRanges.map { (help.label as NSString).substring(with: $0) } == ["date_or_time_part", "value", "date_or_time_expr"])
        let inner = try #require(SnowflakeSignatures.signatureHelp(in: "SELECT IFF(x > 0, COALESCE(a, b, c", cursor: 34))
        #expect(inner.name == "COALESCE" && inner.activeParameter == 1)
        #expect(SnowflakeSignatures.signatureHelp(in: "SELECT IFF(a, b, c, d", cursor: 21)?.activeParameter == nil)
        #expect(SnowflakeSignatures.signatureHelp(in: "SELECT MY_UDF(1, ", cursor: 17) == nil)
        #expect(SnowflakeSignatures.signatureHelp(in: "SELECT IFF(a, b, c)", cursor: 19) == nil)
    }
}

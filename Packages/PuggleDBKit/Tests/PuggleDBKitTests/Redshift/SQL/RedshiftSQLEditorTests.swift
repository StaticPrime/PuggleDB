import Foundation
import Testing
@testable import PuggleDBKit

/// What Redshift's editor writes and offers: quoted names, coloring, layout, filter checks, completions and Parameter
/// Info.
@Suite("Redshift SQL editor")
struct RedshiftSQLEditorTests {
    let dialect = RedshiftDialect()

    // MARK: Names

    @Test("Names stay bare only when they're plain lower-case names; capitals, spaces, colons, @ and reserved words are quoted: catches \"Sales\" or \"IAM:Alice\" sent bare")
    func quoting() {
        for name in ["orders", "order_lines2", "_staging", "a$b", "name", "type", "owner"] {
            #expect(dialect.quoteIdentifier(name) == name, "\(name)")
        }
        let quoted: [(String, String)] = [
            ("Sales", "\"Sales\""), ("IAM:Alice", "\"IAM:Alice\""), ("alice@example.com", "\"alice@example.com\""), ("Order Lines", "\"Order Lines\""),
            ("user", "\"user\""), ("select", "\"select\""), ("group", "\"group\""), ("order", "\"order\""), ("table", "\"table\""),
            ("default", "\"default\""), ("time", "\"time\""), ("position", "\"position\""), ("qualify", "\"qualify\""), ("ORDERS", "\"ORDERS\""),
            ("a\"b", "\"a\"\"b\""), ("", "\"\""), ("1st", "\"1st\""), ("$x", "\"$x\""), ("zoë", "\"zoë\""), ("a-b", "\"a-b\""), ("a.b", "\"a.b\""),
            ("IAMR:Data Team", "\"IAMR:Data Team\""), ("a;b", "\"a;b\""), ("a'b", "\"a'b\""), ("a\\b", "\"a\\b\""),
        ]
        for (name, expected) in quoted {
            #expect(dialect.quoteIdentifier(name) == expected, "\(name)")
        }
        // Every quoted name reads back as one name with its text.
        for (name, _) in quoted {
            let source = RedshiftSQLSource(dialect.quoteIdentifier(name))
            #expect(source.tokens.count == 1 && source.name(source.tokens[0], caseSensitive: true) == name, "\(name)")
        }
    }

    @Test("Qualified names: schema and name, with the database for reading across databases, each quoted as needed")
    func qualifiedNames() {
        let orders = RelationalObjectRef(database: "dev", schema: "public", name: "Orders")
        #expect(dialect.qualifiedName(orders) == "public.\"Orders\"")
        #expect(dialect.qualifiedName(orders, includingDatabase: true) == "dev.public.\"Orders\"")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "Shared DB", schema: "user", name: "t"), includingDatabase: true) == "\"Shared DB\".\"user\".t")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "", schema: "", name: "t")) == "t")
    }

    // MARK: Coloring

    @Test("Coloring: keywords, functions, types, names, parameters, strings with backslashes, bodies, numbers and comments")
    func coloring() {
        let text = #"SELECT COUNT(*), "Name", a::NUMERIC(10,2), CAST(b AS VARCHAR(20)), DATE '2024-01-01', $1, :id, #tmp.c FROM t -- c"#
            + "\n" + #"WHERE d = $$it's$$ AND s = 'a\'b' AND x = 1.5e3 AND upper(n) = 'X' AND p.order = 1"#
        let tokens = dialect.tokens(in: text)
        func kind(of piece: String) -> RelationalTokenKind? {
            let range = (text as NSString).range(of: piece)
            return tokens.first { $0.range.location == range.location && $0.range.length == range.length }?.kind
        }
        #expect(kind(of: "SELECT") == .keyword && kind(of: "COUNT") == .function && kind(of: "\"Name\"") == .quotedIdentifier)
        #expect(kind(of: "NUMERIC") == .type && kind(of: "10") == .number && kind(of: "VARCHAR") == .type && kind(of: "DATE") == .type)
        #expect(kind(of: "$1") == .parameter && kind(of: ":id") == .parameter && kind(of: "#tmp") == .identifier)
        #expect(kind(of: "-- c") == .comment && kind(of: "$$it's$$") == .string && kind(of: #"'a\'b'"#) == .string)
        #expect(kind(of: "1.5e3") == .number && kind(of: "upper") == .function && kind(of: "order") == .identifier)
        #expect(tokens.count == RedshiftSQLSource(text).tokens.count)
        // Types after a column's name and in a function's RETURNS; a type's second word too.
        let create = dialect.tokens(in: "CREATE TABLE t (a double precision, b timestamp without time zone)")
        #expect(create.filter { $0.kind == .type }.count == 6)
    }

    // MARK: Layout

    @Test("Layout: clauses on lines of their own, keywords and types in capitals, names, strings and paths as written")
    func format() {
        let sql = #"select a, b from public.orders o join lines l on l.id = o.id where a = 1 and s = 'it\'s' group by a order by b desc limit 10; "#
            + "insert into t (a, b) values (1, 'x'); update t set a = 1 where b = 2"
        #expect(dialect.format(sql) == #"""
            SELECT a, b
            FROM public.orders o
            JOIN lines l ON l.id = o.id
            WHERE a = 1 AND s = 'it\'s'
            GROUP BY a
            ORDER BY b DESC
            LIMIT 10;

            INSERT INTO t (a, b)
            VALUES (1, 'x');

            UPDATE t
            SET a = 1
            WHERE b = 2
            """#)
        let subquery = "select * from (select a from t) x where a in (select b from u)"
        #expect(dialect.format(subquery) == """
            SELECT *
            FROM (
              SELECT a
              FROM t
            ) x
            WHERE a IN (
              SELECT b
              FROM u
            )
            """)
        #expect(dialect.format("select o.order.items[0].id from t o") == "SELECT o.order.items[0].id\nFROM t o")
    }

    @Test("Layout of a CREATE TABLE: columns one to a line, DISTSTYLE, DISTKEY and SORTKEY after them; CREATE TABLE AS and bodies as written")
    func formatCreate() {
        let create = "create table if not exists sales.orders (id bigint identity(1,1) not null, note varchar(256) encode lzo, "
            + "placed timestamp default getdate(), primary key (id)) diststyle key distkey (id) compound sortkey (placed, id)"
        #expect(dialect.format(create) == """
            CREATE TABLE IF NOT EXISTS sales.orders (
              id BIGINT IDENTITY(1, 1) NOT NULL,
              note VARCHAR(256) ENCODE LZO,
              placed TIMESTAMP DEFAULT getdate(),
              PRIMARY KEY (id)
            )
            DISTSTYLE KEY
            DISTKEY (id)
            COMPOUND SORTKEY (placed, id)
            """)
        #expect(dialect.format("create table t diststyle even as select count(*) as n from u") == "CREATE TABLE t DISTSTYLE EVEN AS\nSELECT count(*) AS n\nFROM u")
        let procedure = "create procedure p() as $$ begin  select 1; end; $$ language plpgsql"
        #expect(dialect.format(procedure) == "CREATE PROCEDURE p() AS $$ begin  select 1; end; $$ LANGUAGE plpgsql")
        #expect(dialect.format("-- head\nselect 1; /* c */ select 2") == "-- head\nSELECT 1; /* c */\n\nSELECT 2")
    }

    @Test("Layout leaves text with an unclosed string, body or comment as it is, and never changes what a script's tokens are")
    func formatKeepsTokens() {
        for text in ["select 'abc", #"select 'C:\' from t"#, "select $$ x", "select 1 /* x", "select \"a"] {
            #expect(dialect.format(text) == text)
        }
        let script = #"""
            select 'a\'b', $$x;y$$, "Mixed Name", -1, - 1, a - -1, a-->b
            from t where x = 'it''s' -- end
            ; vacuum t; create function f(int) returns int stable as $$ select $1 $$ language sql
            """#
        let formatted = dialect.format(script)
        let before = RedshiftSQLSource(script)
        let after = RedshiftSQLSource(formatted)
        #expect(before.tokens.map { before.text(of: $0).lowercased() } == after.tokens.map { after.text(of: $0).lowercased() })
    }

    // MARK: Filters

    @Test("Filter text that can't go into a statement says why and where: unclosed strings (a backslash's quote among them), bodies, names and comments, line comments, semicolons, unpaired parentheses")
    func clauseProblems() {
        func problem(_ text: String) -> (String, NSRange)? { dialect.clauseProblem(in: text).map { ($0.message, $0.range) } }
        #expect(problem("a = 'x")?.0 == "This string isn’t closed: it needs a ' at its end." && problem("a = 'x")?.1 == NSRange(location: 4, length: 1))
        #expect(problem(#"a = 'C:\'"#)?.0 == #"This string isn’t closed: Redshift reads \' as a quote inside a string, so write \\ for a backslash."#)
        #expect(problem("a = E'x")?.1 == NSRange(location: 4, length: 2))
        #expect(problem("x = $$abc")?.0 == "This dollar-quoted string isn’t closed: it needs $$ at its end." && problem("x = $$abc")?.1 == NSRange(location: 4, length: 2))
        #expect(problem("x = $q$abc")?.0 == "This dollar-quoted string isn’t closed: it needs $q$ at its end." && problem("x = $q$abc")?.1 == NSRange(location: 4, length: 3))
        #expect(problem("\"abc = 1")?.0 == "This quoted name isn’t closed: it needs a \" at its end.")
        #expect(problem("a = 1 /* x")?.0 == "This comment isn’t closed: it needs */ at its end.")
        #expect(problem("a = 1 -- x")?.0 == "A comment that runs to the line’s end would hide the rest of the statement: write /* … */ instead.")
        #expect(problem("a = 1; DROP TABLE t")?.0 == "A semicolon would end the statement here." && problem("a = 1; DROP TABLE t")?.1 == NSRange(location: 5, length: 1))
        #expect(problem("(a = 1")?.0 == "This parenthesis isn’t closed." && problem("(a = 1")?.1 == NSRange(location: 0, length: 1))
        #expect(problem("a = 1)")?.0 == "This parenthesis closes nothing." && problem("a = 1)")?.1 == NSRange(location: 5, length: 1))
        #expect(problem("a[1)")?.0 == "This parenthesis doesn’t match.")
        // The problem nearest the start comes first.
        #expect(problem("(a = 'x")?.1 == NSRange(location: 0, length: 1))
        for text in [#"a = 'it\'s'"#, "a > 1 AND b IN (1, 2)", "s = $$it's$$", "a = 1 /* note */", "\"Mixed\" = 'x;y'", "items[0] = 1"] {
            #expect(dialect.clauseProblem(in: text) == nil, "\(text)")
        }
    }

    // MARK: Completions

    private static let ordersRef = RelationalObjectRef(database: "dev", schema: "public", name: "orders")
    private static let linesRef = RelationalObjectRef(database: "dev", schema: "public", name: "order lines")

    private static let catalog = RelationalCompletionCatalog(
        database: "dev", databases: ["dev", "sales_share"], schemas: ["public", "sales", "Mixed"], defaultSchemas: ["public"],
        objects: [
            RelationalObject(ref: ordersRef, kind: .table),
            RelationalObject(ref: linesRef, kind: .table),
            RelationalObject(ref: RelationalObjectRef(database: "dev", schema: "sales", name: "region_totals"), kind: .view),
            RelationalObject(ref: RelationalObjectRef(database: "sales_share", schema: "public", name: "events"), kind: .table),
        ],
        columns: [ordersRef: [
            RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "bigint", category: .integer)),
            RelationalColumnInfo(name: "Placed At", position: 2, type: RelationalColumnType(name: "timestamp", category: .other)),
        ]],
        routines: [
            RelationalRoutine(database: "dev", schema: "public", name: "f_discount", routineID: "1", kind: .function,
                              arguments: "price numeric(10,2), rate real", result: "numeric", language: "sql", comment: "Takes a discount off."),
            RelationalRoutine(database: "dev", schema: "public", name: "sp_load", routineID: "2", kind: .procedure, arguments: "batch_id integer",
                              language: "plpgsql"),
            RelationalRoutine(database: "dev", schema: "sales", name: "sp_load", routineID: "3", kind: .procedure, arguments: "",
                              language: "plpgsql"),
        ])

    /// Completions at the `‸` in the text.
    private func complete(_ marked: String) -> (items: [String], range: NSRange, missing: [RelationalObjectRef]) {
        let cursor = (marked as NSString).range(of: "‸").location
        let text = marked.replacingOccurrences(of: "‸", with: "")
        let result = dialect.completions(in: text, cursor: cursor, catalog: Self.catalog)
        return (result.completions.items.map(\.text), result.completions.range, result.missingColumns)
    }

    @Test("Completions at a statement's start and after its first words, in the case typed")
    func completeStatements() {
        #expect(complete("SEL‸").items == ["SELECT"] && complete("SEL‸").range == NSRange(location: 0, length: 3))
        #expect(complete("sel‸").items == ["select"])
        #expect(complete("SELECT 1; VAC‸").items.contains("VACUUM SORT ONLY"))
        #expect(complete("INSERT ‸").items == ["INTO"])
        #expect(complete("SHOW ‸").items.contains("TABLES FROM SCHEMA") && complete("SHOW ‸").items.contains("search_path"))
        #expect(complete("SET ‸").items.contains("enable_case_sensitive_identifier"))
        #expect(complete("RESET ‸").items.contains("ALL"))
    }

    @Test("Completions where a table goes: the search path's tables and views, schemas, other databases, and the system views after FROM")
    func completeTables() {
        let from = complete("SELECT * FROM ‸").items
        #expect(from.contains("orders") && from.contains("\"order lines\"") && from.contains("sales") && from.contains("\"Mixed\""))
        #expect(from.contains("sales_share") && !from.contains("dev") && from.contains("svv_table_info") && from.contains("stl_load_errors"))
        // A schema's procedures aren't offered where a table goes.
        #expect(complete("SELECT * FROM sales.‸").items == ["region_totals"])
        #expect(complete("SELECT * FROM sales_share.‸").items == ["public"])
        #expect(complete("SELECT * FROM sales_share.public.‸").items == ["events"])
        #expect(complete("SELECT * FROM pg_catalog.pg_cl‸").items.contains("pg_class"))
        #expect(complete("SELECT * FROM \"Mi‸").items == ["\"Mixed\""])
        #expect(complete("INSERT INTO ord‸").items == ["orders", "\"order lines\""])
        let vacuum = complete("VACUUM ‸").items
        #expect(vacuum.contains("SORT ONLY") && vacuum.contains("orders"))
        #expect(complete("CALL ‸").items.contains("sp_load"))
        #expect(complete("USE ‸").items == ["dev", "sales_share"])
    }

    @Test("Completions of columns: after a table's alias, and in a statement's expressions; a table whose columns aren't read yet is asked for")
    func completeColumns() {
        #expect(complete("SELECT o.‸ FROM orders o").items == ["id", "\"Placed At\""])
        #expect(complete("SELECT o.i‸ FROM public.orders AS o").items == ["id"])
        let expression = complete("SELECT ‸ FROM orders WHERE id = 1").items
        #expect(expression.contains("id") && expression.contains("DATEADD") && expression.contains("f_discount") && expression.contains("CASE"))
        let missing = complete("SELECT l.‸ FROM \"order lines\" l")
        #expect(missing.items.isEmpty && missing.missing == [Self.linesRef])
    }

    @Test("Completions of types, encodings and DISTSTYLE; none inside a string, a comment or a number")
    func completeTypesAndNothing() {
        #expect(complete("SELECT a::‸").items.contains("VARCHAR(MAX)"))
        #expect(complete("SELECT CAST(a AS ‸").items.contains("SUPER"))
        #expect(complete("CREATE TABLE t (id ‸").items.contains("BIGINT"))
        #expect(complete("CREATE TABLE t (id int, note ‸").items.contains("VARCHAR"))
        #expect(complete("ALTER TABLE t ADD COLUMN c ‸").items.contains("TIMESTAMP"))
        #expect(complete("CREATE TABLE t (id int ENCODE ‸").items.contains("AZ64"))
        #expect(complete("CREATE TABLE t (id int) DISTSTYLE ‸").items == ["AUTO", "EVEN", "KEY", "ALL"])
        #expect(complete("SELECT 'abc‸").items.isEmpty)
        #expect(complete(#"SELECT 'it\'s ‸"#).items.isEmpty)
        #expect(complete("SELECT $$ x ‸").items.isEmpty)
        #expect(complete("SELECT 1 -- note ‸").items.isEmpty)
        #expect(complete("SELECT /* note ‸ */ 1").items.isEmpty)
        #expect(complete("SELECT 12‸").items.isEmpty)
    }

    // MARK: Parameter Info

    @Test("Parameter Info for built-in functions: the innermost call, the argument at the cursor, the repeating one past the end")
    func builtInSignatures() throws {
        func help(_ text: String) -> RedshiftSQLSignatureHelp? { dialect.parameterInfo(in: text, cursor: (text as NSString).length) }
        let dateadd = try #require(help("SELECT DATEADD(day, 1, "))
        #expect(dateadd.name == "DATEADD" && dateadd.activeParameter == 2 && dateadd.parameterRanges.count == 3)
        #expect((dateadd.label as NSString).substring(with: dateadd.parameterRanges[2]) == "date_or_time")
        #expect(dateadd.label.hasPrefix("DATEADD(datepart, interval, date_or_time) → ") && dateadd.summary?.isEmpty == false)
        let inner = try #require(help("SELECT NVL(a, COALESCE(b, c, d"))
        #expect(inner.name == "COALESCE" && inner.activeParameter == 1)
        #expect(help("SELECT upper(substring(name, 2")?.activeParameter == 1)
        #expect(help("SELECT left(name, 2, 3")?.activeParameter == nil)
        #expect(help("SELECT upper(a) ") == nil)
        #expect(help("SELECT 'DATEADD(day, ") == nil)
        #expect(help("SELECT (1, ") == nil)
        #expect(help("SELECT getdate(); SELECT (") == nil)
        #expect(help("SELECT upper(\n  -- the name\n  ")?.activeParameter == 0)
    }

    @Test("Parameter Info for the database's own functions and procedures, from the catalog: by the search path, CALL's procedures, overloads")
    func catalogSignatures() throws {
        func help(_ text: String) -> RedshiftSQLSignatureHelp? {
            dialect.parameterInfo(in: text, cursor: (text as NSString).length, catalog: Self.catalog)
        }
        let discount = try #require(help("SELECT f_discount(10, "))
        #expect(discount.label == "f_discount(price numeric(10,2), rate real) → numeric" && discount.activeParameter == 1)
        #expect((discount.label as NSString).substring(with: discount.parameterRanges[0]) == "price numeric(10,2)")
        #expect(discount.summary == "Takes a discount off.")
        #expect(help("SELECT public.F_DISCOUNT(1, 2, ")?.activeParameter == nil)
        let load = try #require(help("CALL sp_load("))
        #expect(load.label == "sp_load(batch_id integer)" && load.activeParameter == 0)
        #expect(help("CALL sales.sp_load(")?.label == "sp_load()")
        // A procedure isn't a function, and a table's column list isn't a call.
        #expect(help("SELECT sp_load(") == nil)
        #expect(help("INSERT INTO f_discount (a, ") == nil)
        #expect(help("SELECT my_udf(1, ") == nil)
    }

    @Test("Signature arguments split at commas outside parentheses")
    func signatureArguments() {
        #expect(RedshiftSQLSignatures.arguments("price numeric(10,2), rate real") == ["price numeric(10,2)", "rate real"])
        #expect(RedshiftSQLSignatures.arguments("").isEmpty)
        #expect(RedshiftSQLSignatures.arguments("integer") == ["integer"])
    }
}

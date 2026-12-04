import Foundation
import Testing
@testable import PuggleDBKit

/// Completions from the catalog and the script, and Parameter Info for functions and procedures.
@Suite("SQL Server completions and Parameter Info", .timeLimit(.minutes(1)))
struct SQLServerCompletionTests {
    // MARK: Fixtures

    private static func column(_ name: String, _ type: String, _ position: Int) -> RelationalColumnInfo {
        RelationalColumnInfo(name: name, position: position, type: RelationalColumnType(name: type))
    }

    private static func ref(_ schema: String, _ name: String, database: String = "shop") -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: schema, name: name)
    }

    /// A shop’s database: tables, a view and a synonym in dbo, tables in other schemas and another database, and routines.
    static let catalog = RelationalCompletionCatalog(
        database: "shop", databases: ["shop", "archive", "master"], schemas: ["dbo", "sales", "Sales Data"], defaultSchemas: ["dbo"],
        objects: [
            RelationalObject(ref: ref("dbo", "orders"), kind: .table), RelationalObject(ref: ref("dbo", "customers"), kind: .table),
            RelationalObject(ref: ref("dbo", "order_summary"), kind: .view), RelationalObject(ref: ref("dbo", "syn_orders"), kind: .synonym),
            RelationalObject(ref: ref("sales", "invoices"), kind: .table), RelationalObject(ref: ref("Sales Data", "Order Lines"), kind: .table),
            RelationalObject(ref: ref("dbo", "old_orders", database: "archive"), kind: .table),
        ],
        columns: [
            ref("dbo", "orders"): [column("id", "int", 1), column("customer_id", "int", 2), column("total", "money", 3), column("placed", "datetime2(7)", 4)],
            ref("dbo", "customers"): [column("id", "int", 1), column("name", "nvarchar(100)", 2), column("email", "nvarchar(200)", 3)],
            ref("Sales Data", "Order Lines"): [column("line no", "int", 1)],
        ],
        routines: [
            RelationalRoutine(database: "shop", schema: "dbo", name: "discount", kind: .function, arguments: "@total money", result: "money"),
            RelationalRoutine(database: "shop", schema: "dbo", name: "usp_archive", kind: .procedure, arguments: "@days int = 30, @dry_run bit = 0"),
            RelationalRoutine(database: "shop", schema: "dbo", name: "fn_recent", kind: .tableFunction, arguments: "@days int", result: "TABLE"),
        ])

    /// The completions at the `|` in `text`.
    private func complete(_ text: String, catalog: RelationalCompletionCatalog = catalog, dialect: SQLServerDialect = SyntaxTesting.dialect)
        -> (items: [ShellCompletion], range: NSRange, missing: [RelationalObjectRef]) {
        let cursor = SyntaxTesting.offset(of: "|", in: text)
        let script = text.replacingOccurrences(of: "|", with: "")
        let found = dialect.completions(in: script, cursor: cursor, catalog: catalog)
        return (found.completions.items, found.completions.range, found.missingColumns)
    }

    private func texts(_ text: String) -> [String] { complete(text).items.map(\.text) }

    // MARK: Tables

    @Test("After FROM come tables, views and synonyms, bare in the default schema, schemas, databases and table-valued functions: catches sales.invoices offered as invoices")
    func tables() {
        let items = complete("SELECT * FROM |").items
        let names = items.map(\.text)
        #expect(names.contains("orders") && names.contains("order_summary") && names.contains("sales.invoices") && names.contains("[Sales Data].[Order Lines]"))
        #expect(items.first { $0.text == "syn_orders" }?.detail == "synonym" && items.first { $0.text == "order_summary" }?.kind == .collection)
        #expect(names.contains("sales") && names.contains("archive") && names.contains("fn_recent") && names.contains("OPENJSON"))
        #expect(!names.contains("old_orders"))
        let partial = complete("SELECT * FROM ord|")
        #expect(partial.items.map(\.text).prefix(2) == ["orders", "order_summary"] && partial.range == NSRange(location: 14, length: 3))
        #expect(texts("UPDATE |").contains("customers") && texts("INSERT INTO |").contains("orders") && texts("SELECT * FROM orders o JOIN |").contains("customers"))
        #expect(texts("SELECT * FROM orders, |").contains("customers"))
    }

    @Test("After a dot come an alias’s columns, a schema’s objects, a database’s schemas or objects, and SQL Server’s catalog views: catches o. offering nothing")
    func members() {
        #expect(texts("SELECT o.| FROM dbo.orders AS o") == ["id", "customer_id", "total", "placed"])
        #expect(texts("SELECT orders.| FROM dbo.orders") == ["id", "customer_id", "total", "placed"])
        #expect(texts("SELECT * FROM sales.|") == ["invoices"])
        #expect(texts("SELECT * FROM archive.dbo.|") == ["old_orders"])
        #expect(texts("SELECT * FROM archive.|") == ["dbo"])
        #expect(texts("SELECT * FROM shop..|").contains("orders"))
        #expect(texts("SELECT * FROM sys.|").contains("tables") && texts("SELECT * FROM sys.dm_exec_r|") == ["dm_exec_requests"])
        #expect(texts("SELECT * FROM INFORMATION_SCHEMA.|").contains("COLUMNS"))
        #expect(texts("SELECT l.| FROM [Sales Data].[Order Lines] l") == ["[line no]"])
    }

    @Test("Of two tables or schemas whose names differ only in how an accent is written, or in case, each is offered after FROM and the one written as typed gives its columns and objects, as a binary collation keeps them apart; a name typed neither way still finds the first, as the usual collations do: catches one twin’s columns offered for the other, or the second twin dropped as a repeat of the first")
    func twinNames() {
        let (composed, decomposed) = ("caf\u{E9}", "cafe\u{301}")
        let catalog = RelationalCompletionCatalog(
            database: "shop", databases: ["shop"], schemas: ["dbo", "s\u{E9}", "se\u{301}"], defaultSchemas: ["dbo"],
            objects: [RelationalObject(ref: Self.ref("dbo", composed), kind: .table), RelationalObject(ref: Self.ref("dbo", decomposed), kind: .table),
                      RelationalObject(ref: Self.ref("dbo", "Orders"), kind: .table), RelationalObject(ref: Self.ref("dbo", "orders"), kind: .table),
                      RelationalObject(ref: Self.ref("s\u{E9}", "a"), kind: .table), RelationalObject(ref: Self.ref("se\u{301}", "b"), kind: .table)],
            columns: [Self.ref("dbo", composed): [Self.column("composed", "int", 1)], Self.ref("dbo", decomposed): [Self.column("decomposed", "int", 1)],
                      Self.ref("dbo", "Orders"): [Self.column("upper", "int", 1)], Self.ref("dbo", "orders"): [Self.column("lower", "int", 1)]])
        func texts(_ text: String) -> [String] { complete(text, catalog: catalog).items.map(\.text) }
        #expect(texts("SELECT t.| FROM dbo.[\(composed)] AS t") == ["composed"])
        #expect(texts("SELECT t.| FROM dbo.[\(decomposed)] AS t") == ["decomposed"])
        #expect(texts("SELECT t.| FROM [\(decomposed)] AS t") == ["decomposed"])
        #expect(texts("SELECT t.| FROM orders AS t") == ["lower"] && texts("SELECT t.| FROM Orders AS t") == ["upper"])
        #expect(texts("SELECT t.| FROM ORDERS AS t") == ["upper"])
        #expect(texts("SELECT * FROM [s\u{E9}].|") == ["a"] && texts("SELECT * FROM [se\u{301}].|") == ["b"])
        let binary = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 16, collation: "Latin1_General_100_BIN2"))
        let offered = complete("SELECT * FROM |", catalog: catalog, dialect: binary).items.map(\.text)
        #expect([composed, decomposed, "s\u{E9}", "se\u{301}"].allSatisfy { name in offered.filter { ScalarName.same($0, TSQLText.quoteIdentifier(name)) }.count == 1 },
                "\(offered)")
    }

    // MARK: Columns

    @Test("Columns of the statement’s tables come bare unless two share a name, then after their alias, with their types: catches an ambiguous id offered bare")
    func columns() {
        let items = complete("SELECT | FROM dbo.orders o JOIN dbo.customers c ON c.id = o.customer_id").items
        let names = items.map(\.text)
        #expect(names.contains("o.id") && names.contains("c.id") && !names.contains("id"))
        #expect(names.contains("customer_id") && names.contains("email") && items.first { $0.text == "total" }?.detail == "money")
        #expect(names.contains("COUNT") && names.contains("DATEADD") && names.contains("dbo.discount") == false && names.contains("discount"))
        #expect(names.contains("CASE") && items.first { $0.text == "DATEADD" }?.detail == "DATEADD(datepart, number, date) → the date’s type")
        #expect(texts("SELECT * FROM orders WHERE cus|") == ["customer_id"])
    }

    @Test("Tables whose columns aren’t read yet are asked for, once: catches columns never loaded for a table the statement uses")
    func missingColumns() {
        let found = complete("SELECT | FROM dbo.order_summary s JOIN sales.invoices i ON 1 = 1 JOIN sales.invoices i2 ON 1 = 1")
        #expect(found.missing == [Self.ref("dbo", "order_summary"), Self.ref("sales", "invoices")])
    }

    @Test("Common table expressions, derived tables, temporary tables and table variables offer the columns the script gives them: catches a CTE’s columns unknown")
    func scriptTables() {
        #expect(texts("WITH recent AS (SELECT id, total AS amount FROM orders) SELECT r.| FROM recent r") == ["id", "amount"])
        #expect(texts("WITH recent (a, b) AS (SELECT id, total FROM orders) SELECT recent.| FROM recent") == ["a", "b"])
        #expect(texts("WITH recent AS (SELECT 1 AS x) SELECT * FROM |").contains("recent"))
        #expect(texts("SELECT d.| FROM (SELECT id, name AS n FROM customers) AS d") == ["id", "n"])
        #expect(texts("CREATE TABLE #pending (a int, b varchar(10), PRIMARY KEY (a));\nSELECT x.| FROM #pending x") == ["a", "b"])
        #expect(texts("SELECT id INTO #copy FROM orders;\nSELECT * FROM #|") == ["#copy"])
        #expect(texts("DECLARE @rows TABLE (id int, label nvarchar(10));\nSELECT r.| FROM @rows r") == ["id", "label"])
    }

    @Test("INSERT’s column list offers its table’s columns, and ORDER BY the select list’s aliases: catches an INSERT list offering every table’s columns")
    func insertAndOrderBy() {
        #expect(texts("INSERT INTO dbo.orders (|") == ["id", "customer_id", "total", "placed"])
        #expect(texts("INSERT INTO dbo.orders (id, |") == ["id", "customer_id", "total", "placed"])
        #expect(texts("SELECT total AS spent FROM orders ORDER BY sp|").first == "spent")
    }

    // MARK: Procedures, variables, types and keywords

    @Test("EXEC offers procedures, the database’s and SQL Server’s, and then the procedure’s parameters: catches sp_help missing after EXEC")
    func procedures() {
        let names = texts("EXEC |")
        #expect(names.contains("usp_archive") && names.contains("sp_help") && names.contains("sp_executesql") && !names.contains("discount"))
        #expect(texts("EXEC dbo.usp_archive |") == ["@days = ", "@dry_run = "])
        #expect(Array(texts("EXEC sp_rename 'a', |").prefix(3)) == ["@objname = ", "@newname = ", "@objtype = "])
    }

    @Test("@ offers the batch’s variables declared before the cursor, and @@ the server’s globals: catches a variable from another batch offered")
    func variables() {
        let items = complete("DECLARE @old int\nGO\nDECLARE @total money, @name nvarchar(10);\nSELECT @|").items
        #expect(items.map(\.text) == ["@total", "@name"] && items.first?.detail == "money")
        #expect(texts("SELECT @@ROW|") == ["@@ROWCOUNT"])
        #expect(texts("CREATE PROCEDURE p @id int AS SELECT @|") == ["@id"])
    }

    @Test("Types follow a declared variable, CAST’s AS and a column in a table’s definition; object kinds follow CREATE: catches DECLARE @x offering tables")
    func typesAndKinds() {
        #expect(texts("DECLARE @x |").contains("int") && texts("DECLARE @x nv|") == ["nvarchar"])
        #expect(texts("SELECT CAST(total AS |").contains("decimal"))
        #expect(texts("CREATE TABLE t (id |").contains("bigint"))
        #expect(texts("CREATE |").contains("TABLE") && texts("DROP |").contains("PROCEDURE"))
    }

    @Test("A statement’s start offers statements, in lower case for a lower case word; nothing comes inside strings, comments or numbers: catches completions popping up in a string")
    func keywordsAndQuiet() {
        #expect(texts("|").contains("SELECT") && texts("SELECT 1;\n|").contains("INSERT INTO"))
        #expect(texts("sel|") == ["select"])
        #expect(texts("SELECT 'ord|'").isEmpty && texts("-- ord|").isEmpty && texts("SELECT 12|").isEmpty && texts("/* FROM | */").isEmpty)
    }

    @Test("After an open bracket, names come without brackets and replace only what follows it: catches [[Order Lines]]")
    func brackets() {
        let found = complete("SELECT * FROM [Sales Data].[Ord|")
        #expect(found.items.map(\.text) == ["Order Lines"] && found.range == NSRange(location: 28, length: 3))
    }

    @Test("Functions the server doesn’t have yet are left out: catches GREATEST offered on SQL Server 2017")
    func functionsByVersion() {
        let old = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 14))
        let new = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 16))
        let azure = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 12, engineEdition: .sqlDatabase))
        #expect(!complete("SELECT GREA|", dialect: old).items.contains { $0.text == "GREATEST" })
        #expect(complete("SELECT GREA|", dialect: new).items.contains { $0.text == "GREATEST" })
        #expect(complete("SELECT GREA|", dialect: azure).items.contains { $0.text == "GREATEST" })
    }

    // MARK: Parameter Info

    private func info(_ text: String, catalog: RelationalCompletionCatalog = catalog) -> SQLServerSignatureHelp? {
        SQLServerSignatures.signatureHelp(in: text.replacingOccurrences(of: "|", with: ""), cursor: SyntaxTesting.offset(of: "|", in: text), catalog: catalog)
    }

    @Test("Parameter Info shows the innermost call’s signature with the parameter the cursor is on: catches the outer function shown inside a nested call")
    func functionCalls() throws {
        let dateadd = try #require(info("SELECT DATEADD(day, |"))
        #expect(dateadd.signature.name == "DATEADD" && dateadd.activeParameter == 1 && dateadd.signature.label == "DATEADD(datepart, number, date) → the date’s type")
        #expect(info("SELECT DATEADD(day, DATEDIFF(day, 0, |), 0)")?.signature.name == "DATEDIFF")
        #expect(info("SELECT DATEADD(day, DATEDIFF(day, 0, |), 0)")?.activeParameter == 2)
        #expect(info("SELECT CONCAT(a, b, c, d, |")?.activeParameter == 1)
        #expect(info("SELECT IIF(CASE WHEN a = 1 THEN 1 ELSE 2 END = 1, |")?.activeParameter == 1)
        #expect(info("SELECT dbo.discount(|")?.signature.label == "dbo.discount(@total money) → money")
        #expect(info("SELECT nothing_known(|") == nil && info("SELECT 'DATEADD(|'") == nil && info("SELECT DATEADD(day, 1, x)|") == nil)
    }

    @Test("Parameter Info follows EXEC’s arguments, by position or by name, and a batch’s first statement calling a procedure: catches @newname = highlighting the first parameter")
    func procedureCalls() throws {
        let help = try #require(info("EXEC sp_help |"))
        #expect(help.signature.label == "sp_help [@objname]" && help.activeParameter == 0)
        #expect(info("EXEC sp_rename 'dbo.a', |")?.activeParameter == 1)
        #expect(info("EXEC sp_rename @newname = |")?.activeParameter == 1)
        #expect(info("EXEC dbo.usp_archive @days = 1, @dry_run = |")?.activeParameter == 1)
        #expect(info("sp_who |")?.signature.name == "sp_who" && info("SELECT 1\nsp_who |") == nil)
        #expect(info("EXEC sp_hel|") == nil)
    }

    @Test("The built-in signatures are named once each, with the procedures people use: catches a function listed twice")
    func builtInLists() {
        let functions = SQLServerSignatures.builtInFunctions.map(\.name)
        #expect(functions.count > 200 && Set(functions).count == functions.count)
        let procedures = SQLServerSignatures.systemProcedures.map(\.name)
        #expect(Set(procedures).count == procedures.count && procedures.contains("sp_executesql") && procedures.contains("sp_help"))
        #expect(SQLServerSignatures.signature(named: "SYS.SP_HELPTEXT")?.parameters.map(\.name) == ["@objname", "@columnname"])
    }

    // MARK: Inside brackets

    @Test("A name completed inside an open bracket or quote keeps its own brackets and quotes doubled: catches a table’s name that ends the brackets and runs its rest as SQL")
    func namesInsideBrackets() {
        let names = ["odd]name", "odd]" + SQLServerJoinedMarks.accent, "odd" + SQLServerJoinedMarks.sign + "]", "odd\"name"]
        var catalog = Self.catalog
        catalog.objects = names.map { RelationalObject(ref: Self.ref("dbo", $0), kind: .table) }
        func offers(_ text: String, _ name: String) -> Bool {
            complete(text, catalog: catalog).items.contains { SQLServerJoinedMarks.scalars($0.text) == SQLServerJoinedMarks.scalars(name) }
        }
        for name in names {
            #expect(offers("SELECT * FROM [od|", SQLServerJoinedMarks.doubling("]", in: name)), "\(name)")
            #expect(offers("SELECT * FROM \"od|", SQLServerJoinedMarks.doubling("\"", in: name)), "\(name)")
        }
        #expect(complete("SELECT * FROM [cust|").items.map(\.text).contains("customers"))
        // And nothing is offered inside a comment whose first character joins its dashes.
        #expect(complete("SELECT 1 --" + SQLServerJoinedMarks.accent + "|").items.isEmpty)
    }

    @Test("A routine’s signature is found by its quoted name whatever joins its brackets: catches Parameter Info lost for a name that ends in ]")
    func signatureNames() {
        let odd = "odd]" + SQLServerJoinedMarks.accent
        let catalog = RelationalCompletionCatalog(database: "shop", routines: [
            RelationalRoutine(database: "shop", schema: "dbo", name: odd, kind: .procedure, arguments: "@days int"),
        ])
        #expect(SQLServerSignatures.signature(named: "[dbo].[odd]]" + SQLServerJoinedMarks.accent + "]", catalog: catalog) != nil)
        #expect(SQLServerSignatures.signature(named: "dbo.discount", catalog: Self.catalog) != nil)
    }
}

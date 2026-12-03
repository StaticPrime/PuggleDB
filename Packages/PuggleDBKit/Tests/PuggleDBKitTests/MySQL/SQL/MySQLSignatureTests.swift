import Foundation
import Testing
@testable import PuggleDBKit

/// Parameter Info for MySQL: the call the cursor is in, its arguments read from the ways a call is written, which of a
/// function’s forms fits what’s typed, stored routines from the catalog, and the server’s help read into signatures.
/// (The help texts here are made up in its shape.)
@Suite("MySQL parameter info", .timeLimit(.minutes(1)))
struct MySQLSignatureTests {
    /// The call at the `|` in `text`.
    private func call(_ text: String, sqlMode: String = "") -> MySQLCall? {
        MySQLSignatures.call(in: text.replacingOccurrences(of: "¦", with: ""), cursor: MySQLSyntaxTesting.offset(of: "¦", in: text), sqlMode: sqlMode)
    }

    /// The name of the call at the `¦` in `text`.
    private func name(_ text: String) -> String? { call(text)?.name }

    /// The arguments of a form, as Parameter Info shows them in bold.
    private func arguments(_ form: String) -> [String]? {
        MySQLSignature(form: form).map { signature in signature.parameters.map { MySQLSyntaxTesting.text($0, in: signature.text) } }
    }

    /// The form chosen and its argument in bold (nil when none is) at the `¦` in `text`, of `forms`.
    private func help(_ text: String, _ forms: [String]) -> (form: String, argument: String?)? {
        guard let call = call(text), let help = MySQLSignatures.help(for: call, in: forms.compactMap { MySQLSignature(form: $0) }) else { return nil }
        return (help.signature.text, help.activeParameter.map { MySQLSyntaxTesting.text(help.signature.parameters[$0], in: help.signature.text) })
    }

    // MARK: Forms

    @Test("A form’s arguments are read without the brackets and dots around them: catches [, N and path] ... shown as arguments")
    func forms() {
        #expect(arguments("CONCAT(str1,str2,...)") == ["str1", "str2", "..."])
        #expect(arguments("LAG(expr [, N[, default]]) [null_treatment] over_clause") == ["expr", "N", "default"])
        #expect(arguments("JSON_SET(json_doc, path, val[, path, val] ...)") == ["json_doc", "path", "val", "path", "val"])
        #expect(arguments("JSON_ARRAY([val[, val] ...])") == ["val", "val"])
        #expect(arguments("JSON_OBJECT([key, val[, key, val] ...])") == ["key", "val", "key", "val"])
        #expect(arguments("AES_ENCRYPT(str,key_str[,init_vector][,info |\niterations])") == ["str", "key_str", "init_vector", "info | iterations"])
        #expect(arguments("GET_FORMAT({DATE|TIME|DATETIME}, {'EUR'|'USA'})") == ["{DATE|TIME|DATETIME}", "{'EUR'|'USA'}"])
        #expect(arguments("COUNT(DISTINCT expr,[expr...])") == ["DISTINCT expr", "expr"])
        #expect(arguments("SUM([DISTINCT] expr) [over_clause]") == ["[DISTINCT] expr"])
        #expect(arguments("FIELD(str, str1, str2, …)") == ["str", "str1", "str2", "…"])
        #expect(arguments("NOW()") == [] && arguments("NOW([fsp])") == ["fsp"])
        #expect(MySQLSignature(form: "ST_GeoHash(point,\nmax_length)")?.text == "ST_GeoHash(point, max_length)")
    }

    @Test("Words some functions put between their arguments separate them: catches CAST’s type never in bold")
    func separatorWords() {
        #expect(arguments("CAST(expr AS type [ARRAY])") == ["expr", "type [ARRAY]"])
        #expect(arguments("SUBSTRING(str FROM pos FOR len)") == ["str", "pos", "len"])
        #expect(arguments("EXTRACT(unit FROM date)") == ["unit", "date"])
        #expect(arguments("POSITION(substr IN str)") == ["substr", "str"])
        #expect(arguments("CHAR(N,... [USING charset_name])") == ["N", "...", "charset_name"])
        #expect(arguments("GROUP_CONCAT([DISTINCT] expr [,expr ...] [ORDER BY {col_name | expr} [ASC | DESC] [,col_name ...]] [SEPARATOR str_val])")
            == ["[DISTINCT] expr", "expr", "{col_name | expr} [ASC | DESC]", "col_name", "str_val"])
        #expect(MySQLSignature(form: "JSON_TABLE(expr, path COLUMNS (column_list) [AS] alias)")?.separators == [",", "COLUMNS", "AS"])
    }

    @Test("What isn’t a call has no signature: catches a type’s or statement’s help shown as a function’s")
    func notForms() {
        #expect(MySQLSignature(form: "DATE") == nil && MySQLSignature(form: "TIME[(fsp)]") == nil && MySQLSignature(form: "expr IN (value,...)") == nil)
        #expect(MySQLSignature(form: "INSERT [LOW_PRIORITY] [INTO] tbl_name (a)") == nil && MySQLSignature(form: "CONCAT(str1") == nil)
        #expect(MySQLSignature(form: "MATCH (col1,col2,...) AGAINST (expr [search_modifier])", part: 1)
            .map { signature in signature.parameters.map { MySQLSyntaxTesting.text($0, in: signature.text) } } == ["expr [search_modifier]"])
        #expect(MySQLSignature(form: "CONCAT(a)", part: 1) == nil)
    }

    @Test("Every built-in function PuggleDB lists reads as a call of that name: catches a function whose Parameter Info is empty")
    func vocabulary() {
        for function in MySQLVocabulary.functions {
            let signatures = MySQLSignatures.builtIn(function.name)
            #expect(!signatures.isEmpty && signatures.allSatisfy { $0.name.caseInsensitiveCompare(function.name) == .orderedSame }, "\(function.detail)")
        }
        #expect(MySQLSignatures.builtIn("convert").map(\.text) == ["CONVERT(expr, type)", "CONVERT(expr USING charset)"])
        #expect(MySQLSignatures.builtIn("order_total").isEmpty)
    }

    // MARK: Calls

    @Test("The innermost call whose parentheses hold the cursor, and only while they’re open: catches a closed call’s arguments shown")
    func innermost() {
        #expect(name("SELECT CONCAT(¦") == "CONCAT" && name("SELECT CONCAT('a', UPPER(¦b))") == "UPPER" && name("SELECT CONCAT('a', UPPER(b)¦)") == "CONCAT")
        #expect(name("SELECT CONCAT('a')¦") == nil && name("SELECT CONCAT¦('a')") == nil && name("SELECT 1¦") == nil)
        #expect(name("SELECT ROUND((1 + ¦2) * 3)") == "ROUND" && name("SELECT IF((SELECT MAX(a) FROM t WHERE b = ¦1), 1, 2)") == "IF")
        #expect(name("SELECT CONCAT('a', ¦;\nSELECT 2") == "CONCAT" && name("SELECT CONCAT('a', ; ¦SELECT 2") == nil)
        #expect(name("SELECT LEFT (¦name, 2) FROM t") == "LEFT" && name("SELECT COUNT(¦*) FROM t") == "COUNT")
    }

    @Test("Inside a string it’s still the argument being typed; inside a comment there’s none: catches Parameter Info that goes away at DATE_FORMAT’s format")
    func stringsAndComments() {
        #expect(name("SELECT DATE_FORMAT(d, '%Y-¦%m')") == "DATE_FORMAT" && name("SELECT DATE_FORMAT(d, '%Y-¦") == "DATE_FORMAT")
        #expect(name("SELECT 'CONCAT(¦'") == nil && name("SELECT CONCAT(a /* here¦ */, b)") == nil && name("SELECT CONCAT(a, -- b¦") == nil)
        #expect(name("SELECT CONCAT(a /* here */,¦ b)") == "CONCAT" && name("# CONCAT(¦") == nil)
        #expect(call("SELECT CONCAT(a, 'x, y, ¦z')")?.separators == [","])
    }

    @Test("Lists, columns, types, keys and subqueries aren’t calls: catches a table’s name looked up in the server’s help")
    func notCalls() {
        #expect(name("INSERT INTO orders (id, ¦total) VALUES (1, 2)") == nil && name("INSERT INTO orders (id) VALUES (1, ¦2)") == nil)
        #expect(name("INSERT INTO shop.orders (id, ¦") == nil && name("SELECT 1 WHERE a IN (1, ¦2)") == nil)
        #expect(name("CREATE TABLE t (id INT, name VARCHAR(1¦0))") == nil && name("CREATE TABLE t (¦id INT)") == nil)
        #expect(name("CREATE TABLE t (id INT, KEY by_id (¦id))") == nil && name("CREATE INDEX i ON orders (¦id)") == nil && name("CREATE INDEX i ON shop.orders (¦id)") == nil)
        #expect(name("SELECT * FROM (SELECT ¦1) AS t") == nil && name("SELECT CAST(a AS CHAR(¦10))") == "CAST" && name("SELECT SUM(a) OVER (¦ORDER BY b)") == nil)
        #expect(name("WITH totals (a, ¦b) AS (SELECT 1, 2) SELECT * FROM totals") == nil && name("SELECT * FROM a JOIN b USING (¦id)") == nil)
        #expect(name("SELECT d + INTERVAL (1 + ¦1) DAY") == nil && name("SELECT DATE_ADD(d, INTERVAL (1 + ¦1) DAY)") == "DATE_ADD")
        #expect(name("SELECT INTERVAL(3, 1, ¦2)") == "INTERVAL")
    }

    @Test("Arguments are counted at the call’s own level: catches commas inside a nested call counted")
    func separators() {
        #expect(call("SELECT CONCAT(a, UPPER(b), LEFT(c, 2), ¦d)")?.separators == [",", ",", ","])
        #expect(call("SELECT SUBSTRING(name FROM 2 FOR ¦3)")?.separators == ["FROM", "FOR"])
        #expect(call("SELECT CAST(a AS ¦")?.separators == ["AS"] && call("SELECT GROUP_CONCAT(a ORDER BY b SEPARATOR ¦';')")?.separators == ["ORDER", "SEPARATOR"])
        let typed = call("SELECT CONCAT(a, ¦")
        #expect(typed.map { MySQLSyntaxTesting.text($0.range, in: "SELECT CONCAT(a, ") } == "a, ")
    }

    @Test("Stored routines: CALL names a procedure, a qualified or quoted name a stored function, and USE chooses their database: catches shop.tax( looked up as a built-in")
    func routines() {
        let procedure = call("CALL top_products(¦5)")
        #expect(procedure?.name == "top_products" && procedure?.isProcedure == true && procedure?.database == nil)
        let qualified = call("SELECT shop.order_total(¦1)")
        #expect(qualified?.name == "order_total" && qualified?.database == "shop" && qualified?.isQualified == true && qualified?.isProcedure == false)
        #expect(call("CALL `my shop`.`top products`(¦")?.database == "my shop" && name("SELECT `order total`(¦1)") == "order total")
        #expect(call("USE archive;\nSELECT order_total(¦1)")?.database == "archive" && name("SELECT a, order_total(¦1) FROM t") == "order_total")
        #expect(name("SELECT a FROM t WHERE order_total(¦") == "order_total" && name("UPDATE t SET a = order_total(¦1)") == "order_total")
        let body = "CREATE FUNCTION f(a INT) RETURNS INT\nBEGIN\n  DECLARE n INT;\n  SET n = ABS(a;\n  RETURN order_total(¦a);\nEND"
        #expect(name(body) == "order_total" && name("CREATE FUNCTION f(a INT, ¦b INT) RETURNS INT RETURN 1") == nil)
        #expect(name("CREATE PROCEDURE p(a INT)\nBEGIN\n  IF (¦a > 1) THEN SELECT 1; END IF;\nEND") == nil)
    }

    @Test("MATCH and AGAINST are one call: catches AGAINST’s search taken for a function of its own")
    func match() {
        #expect(call("SELECT MATCH (a, ¦b) AGAINST ('pug')")?.part == 0 && name("SELECT MATCH (a, b) AGAINST (¦'pug')") == "MATCH")
        #expect(call("SELECT * FROM t WHERE MATCH (a, b) AGAINST ('pug' ¦IN BOOLEAN MODE)")?.part == 1)
        let forms = ["MATCH (col1,col2,...) AGAINST (expr [search_modifier])"]
        #expect(help("SELECT MATCH (a, b, ¦c) AGAINST ('pug')", forms)?.argument == "...")
        #expect(help("SELECT MATCH (a) AGAINST ('pug' IN ¦BOOLEAN MODE)", forms)?.argument == "expr [search_modifier]")
    }

    @Test("The session’s SQL mode decides what a double quote is: catches \"name\"( read as a string under ANSI_QUOTES")
    func sqlMode() {
        #expect(call("SELECT \"order total\"(¦1)", sqlMode: "ANSI_QUOTES")?.name == "order total" && name("SELECT \"order total\"(¦1)") == nil)
    }

    // MARK: The argument in bold

    @Test("The form that fits what’s typed, and its argument: catches SUBSTRING(str FROM pos) shown for commas")
    func chooses() {
        let forms = ["SUBSTRING(str,pos)", "SUBSTRING(str FROM pos)", "SUBSTRING(str,pos,len)", "SUBSTRING(str FROM pos FOR len)"]
        #expect(help("SELECT SUBSTRING(¦", forms).map { [$0.form, $0.argument ?? ""] } == ["SUBSTRING(str,pos)", "str"])
        #expect(help("SELECT SUBSTRING(a, ¦", forms).map { [$0.form, $0.argument ?? ""] } == ["SUBSTRING(str,pos)", "pos"])
        #expect(help("SELECT SUBSTRING(a, 1, ¦", forms).map { [$0.form, $0.argument ?? ""] } == ["SUBSTRING(str,pos,len)", "len"])
        #expect(help("SELECT SUBSTRING(a FROM ¦", forms).map { [$0.form, $0.argument ?? ""] } == ["SUBSTRING(str FROM pos)", "pos"])
        #expect(help("SELECT SUBSTRING(a FROM 1 FOR ¦", forms).map { [$0.form, $0.argument ?? ""] } == ["SUBSTRING(str FROM pos FOR len)", "len"])
        let past = help("SELECT SUBSTRING(a, 1, 2, ¦", forms)
        #expect(past?.form == "SUBSTRING(str,pos,len)" && past?.argument == nil)
        #expect(help("SELECT IF(a IN (1), ¦b, c)", ["IF(expr1,expr2,expr3)"])?.argument == "expr2")
        #expect(help("SELECT NOW(¦)", ["NOW()"]).map { [$0.form, $0.argument ?? "none"] } == ["NOW()", "none"])
    }

    @Test("Repeated arguments take every one after them, a pair at a time where they come in pairs: catches JSON_SET’s sixth argument past the end")
    func repeats() {
        #expect(help("SELECT CONCAT(a, b, c, ¦d)", ["CONCAT(str1,str2,...)"])?.argument == "...")
        func position(_ text: String) -> Int? {
            call(text).flatMap { MySQLSignatures.help(for: $0, in: [MySQLSignature(form: "JSON_SET(json_doc, path, val[, path, val] ...)")!])?.activeParameter }
        }
        #expect(position("SELECT JSON_SET(a, b, c, ¦d)") == 3 && position("SELECT JSON_SET(a, b, c, d, e, ¦f)") == 3 && position("SELECT JSON_SET(a, b, c, d, e, f, ¦g)") == 4)
        #expect(help("SELECT JSON_SEARCH(a, b, c, d, e, ¦f)", ["JSON_SEARCH(json_doc, one_or_all, search_str[, escape_char[, path] ...])"])?.argument == "path")
        #expect(help("SELECT CHAR(77, 121, 83 USING ¦utf8mb4)", ["CHAR(N,... [USING charset_name])"])?.argument == "charset_name")
        let forms = ["GROUP_CONCAT(expr)", "GROUP_CONCAT([DISTINCT] expr [,expr ...] [ORDER BY {col_name | expr} [ASC | DESC] [,col_name ...]] [SEPARATOR str_val])"]
        #expect(help("SELECT GROUP_CONCAT(a ORDER BY b SEPARATOR ¦';')", forms)?.argument == "str_val")
        #expect(help("SELECT GROUP_CONCAT(¦a)", forms)?.form == "GROUP_CONCAT(expr)")
    }

    // MARK: Routines

    @Test("A stored routine’s signature has its parameters with their types, what a function returns, and its comment: catches decimal(10,2) split at its comma")
    func routineSignatures() {
        let function = RelationalRoutine(database: "shop", schema: "", name: "order total", kind: .function,
                                         arguments: "wanted int unsigned, size enum('a,b','c)'), rate decimal(10,2)", result: "decimal(12,2)", comment: "What it costs.\nMore.")
        let signature = MySQLSignature(function)
        #expect(signature.text == "`order total`(wanted int unsigned, size enum('a,b','c)'), rate decimal(10,2)) → decimal(12,2)" && signature.summary == "What it costs.")
        #expect(signature.parameters.map { MySQLSyntaxTesting.text($0, in: signature.text) } == ["wanted int unsigned", "size enum('a,b','c)')", "rate decimal(10,2)"])
        let procedure = MySQLSignature(RelationalRoutine(database: "shop", schema: "", name: "p", kind: .procedure, arguments: "IN pid int, OUT n bigint"))
        #expect(procedure.text == "p(IN pid int, OUT n bigint)" && procedure.parameters.count == 2 && procedure.summary == nil)
        #expect(MySQLSignature(RelationalRoutine(database: "shop", schema: "", name: "q", kind: .procedure)).parameters.isEmpty)
    }

    @Test("The catalog’s routine a call names, by its kind and database, a built-in function first: catches a procedure shown for a function of the same name")
    func finding() {
        let catalog = RelationalCompletionCatalog(database: "shop", routines: [
            RelationalRoutine(database: "shop", schema: "", name: "tax", kind: .procedure, arguments: "IN a int"),
            RelationalRoutine(database: "shop", schema: "", name: "tax", kind: .function, arguments: "amount decimal(10,2)", result: "decimal(10,2)"),
            RelationalRoutine(database: "shop", schema: "", name: "upper", kind: .function, arguments: "a int", result: "int"),
        ])
        func found(_ text: String) -> RelationalRoutine? { call(text).flatMap { MySQLSignatures.routine(called: $0, in: catalog) } }
        #expect(found("SELECT tax(¦1)")?.kind == .function && found("CALL TAX(¦1)")?.kind == .procedure && found("SELECT shop.tax(¦1)")?.kind == .function)
        #expect(found("SELECT UPPER(¦a)") == nil && found("SELECT shop.upper(¦a)")?.arguments == "a int")
        #expect(found("SELECT archive.tax(¦1)") == nil && found("USE archive; SELECT tax(¦1)") == nil && found("SELECT missing(¦1)") == nil)
    }

    // MARK: The server’s help

    @Test("A help topic’s forms and first sentence: catches the second form’s own paragraph, or a note about the call, read as something else")
    func topics() {
        let text = "Syntax:\nJOINUP(str1,str2,...)\n\nJOINUP(str1 USING charset)\n\nPuts its arguments together, in a row. It\nkeeps their order.\n\nJOINUP() takes any number.\n\nURL: https://example.com/joinup.html\n\n"
        let signatures = MySQLFunctionHelp.signatures(of: "joinup", description: text)
        #expect(signatures.map(\.text) == ["JOINUP(str1,str2,...)", "JOINUP(str1 USING charset)"])
        #expect(signatures.allSatisfy { $0.summary == "Puts its arguments together, in a row." })
        let wrapped = MySQLFunctionHelp.signatures(of: "PIECE", description: "Syntax:\nPIECE(str,pos), PIECE(str FROM pos), PIECE(str,pos,len), PIECE(str\nFROM pos FOR len)\n\nA part of str.\n")
        #expect(wrapped.map(\.text) == ["PIECE(str,pos)", "PIECE(str FROM pos)", "PIECE(str,pos,len)", "PIECE(str FROM pos FOR len)"])
        #expect(MySQLFunctionHelp.signatures(of: "LESS", description: "MORE(a), LESS(a,b), a LESS b\n\nkeyword: [a]\n\no A point.\n\nThe following applies:\n\nIt is less. Or more.").map(\.text) == ["LESS(a,b)"])
        #expect(MySQLFunctionHelp.signatures(of: "LESS", description: "LESS(a)\n\nkeyword: [a]\n\no A point.\n\nThe following applies:\n\nIt is less. Or more.").first?.summary == "It is less.")
        #expect(MySQLFunctionHelp.signatures(of: "DATE", description: "DATE\n\nA date.\n").isEmpty
            && MySQLFunctionHelp.signatures(of: "INSERT", description: "Syntax:\nINSERT [LOW_PRIORITY]\n    [INTO] tbl_name (a, b)\n\nPuts rows in.\n").isEmpty)
    }

    /// One topic, as the server replies to HELP.
    private static func topic(_ name: String, _ description: String) -> [RelationalEvent] {
        MySQLCatalogFake.rows(["name", "description", "example"], [[name, description, ""]])
    }

    @Test("The server’s help is asked for the name, then the function of that name when it’s a type’s or a statement’s: catches DATE shown as a type")
    func asksTheServer() async throws {
        let session = MySQLCatalogFake.session(rules: [
            MySQLCatalogFake.Rule("HELP 'DATE'", Self.topic("DATE", "DATE\n\nA date.\n")),
            MySQLCatalogFake.Rule("HELP 'DATE FUNCTION'", Self.topic("DATE FUNCTION", "Syntax:\nDATE(expr)\n\nThe date in expr.\n")),
            MySQLCatalogFake.Rule("HELP 'IF'", MySQLCatalogFake.rows(["name", "is_it_category"], [["IF FUNCTION", "N"], ["IF STATEMENT", "N"]])),
            MySQLCatalogFake.Rule("HELP 'IF FUNCTION'", Self.topic("IF FUNCTION", "Syntax:\nIF(expr1,expr2,expr3)\n\nOne or the other.\n")),
            MySQLCatalogFake.Rule("HELP 'contents'", MySQLCatalogFake.rows(["source_category_name", "name", "is_it_category"], [["Contents", "Functions", "Y"]])),
            MySQLCatalogFake.Rule("HELP", MySQLCatalogFake.rows(["name", "is_it_category"], [])),
        ])
        #expect(try await MySQLFunctionHelp.signatures(of: "DATE", session: session).map(\.text) == ["DATE(expr)"])
        #expect(try await MySQLFunctionHelp.signatures(of: "IF", session: session).first?.summary == "One or the other.")
        #expect(session.sentSQL == ["HELP 'DATE'", "HELP 'DATE FUNCTION'", "HELP 'IF'", "HELP 'IF FUNCTION'"] && session.calls.allSatisfy { $0.database.isEmpty })
        #expect(try await MySQLFunctionHelp.signatures(of: "order_total", session: session).isEmpty)
        #expect(Array(session.sentSQL.suffix(3)) == ["HELP 'order_total'", "HELP 'order_total FUNCTION'", "HELP 'order_total()'"])
        // A name that can’t be a built-in function’s isn’t asked about.
        let asked = session.sentSQL.count
        #expect(try await MySQLFunctionHelp.signatures(of: "it's", session: session).isEmpty && session.sentSQL.count == asked)
        #expect(try await MySQLFunctionHelp.hasTopics(session: session))
        let empty = MySQLCatalogFake.session(rules: [MySQLCatalogFake.Rule("HELP", MySQLCatalogFake.rows(["name", "is_it_category"], []))])
        #expect(try await !MySQLFunctionHelp.hasTopics(session: empty))
    }
}

/// The server’s help on every live server the run started: it says how the functions PuggleDB’s consoles complete are
/// called, to an ordinary account too.
@Suite("Live: MySQL parameter info", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLSignatureTests {
    @Test("The server’s help gives the ways a function is called, whatever its name is shared with, and nothing for a function it doesn’t know: catches a topic PuggleDB can’t read",
          arguments: MySQLLive.Server.allCases)
    func readsHelp(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let session = try await MySQLLive.session(for: server)
        #expect(try await MySQLFunctionHelp.hasTopics(session: session))
        let expected: [(function: String, form: String, arguments: Int)] = [
            ("CONCAT", "CONCAT(str1,str2,...)", 3), ("DATE", "DATE(expr)", 1), ("IF", "IF(expr1,expr2,expr3)", 3), ("INSERT", "INSERT(str,pos,len,newstr)", 4),
            ("REPLACE", "REPLACE(str,from_str,to_str)", 3), ("CHAR", "CHAR(N,... [USING charset_name])", 3), ("SUBSTRING", "SUBSTRING(str,pos)", 2),
            ("JSON_SET", "JSON_SET(json_doc, path, val[, path, val] ...)", 5), ("LAG", "LAG(expr [, N[, default]]) [null_treatment] over_clause", 3),
            ("MATCH", "MATCH (col1,col2,...) AGAINST (expr [search_modifier])", 3), ("ST_Distance_Sphere", "ST_Distance_Sphere(g1, g2 [, radius])", 3),
        ]
        for (function, form, arguments) in expected {
            let signatures = try await MySQLFunctionHelp.signatures(of: function, session: session)
            #expect(signatures.first?.text == form && signatures.first?.parameters.count == arguments && signatures.first?.summary?.hasSuffix(".") == true,
                    "\(server): \(signatures.map(\.text)) \(signatures.first?.summary ?? "no summary")")
        }
        #expect(try await MySQLFunctionHelp.signatures(of: "puggledb_t_missing", session: session).isEmpty)
        // The functions PuggleDB lists that the server’s help knows, all but a few.
        var unknown: [String] = []
        for function in MySQLVocabulary.functions {
            if try await MySQLFunctionHelp.signatures(of: function.name, session: session).isEmpty { unknown.append(function.name) }
        }
        #expect(unknown.count < 8, "\(server) has no help for \(unknown.joined(separator: ", "))")
        await session.disconnect()
    }

    @Test("An ordinary account may ask for help: catches HELP refused where SELECT on the help tables is", arguments: MySQLLive.Server.allCases)
    func ordinaryAccount(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), let session = try await MySQLLive.limitedSession(for: server) else { return }
        #expect(try await MySQLFunctionHelp.signatures(of: "CONCAT", session: session).first?.text == "CONCAT(str1,str2,...)")
        await session.disconnect()
    }
}

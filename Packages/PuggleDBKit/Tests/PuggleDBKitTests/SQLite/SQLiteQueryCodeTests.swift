import Foundation
import Testing
@testable import PuggleDBKit

@Suite("SQLite Query Code")
struct SQLiteQueryCodeTests {
    private let integer = RelationalColumnType(name: "INTEGER", category: .integer)
    private let real = RelationalColumnType(name: "REAL", category: .floatingPoint)
    private let blob = RelationalColumnType(name: "BLOB", category: .binary)

    /// The comment at the top of a program, its lines joined.
    private func notes(_ program: String) -> String {
        program.split(separator: "\n").drop { $0 == "<?php" }.prefix { $0.hasPrefix("// ") || $0.hasPrefix("# ") }
            .map { $0.hasPrefix("# ") ? $0.dropFirst(2) : $0.dropFirst(3) }.joined(separator: " ")
    }

    @Test("Parameters by position, number and name get their values as the console binds them, written ? or by name for C#")
    func parameters() {
        let sql = "SELECT * FROM orders WHERE id = ? AND customer = :customer OR note = ?3 OR customer = :customer -- ?"
        let parameters = [
            RelationalParameter(value: "7", type: integer),
            RelationalParameter(name: ":customer", value: "Oslo"),
            RelationalParameter(value: "1.5", type: real),
            RelationalParameter(value: "0x00FF", type: blob),
        ]
        let input = SQLiteQueryCodeInput(sql: sql, parameters: parameters, profile: SQLiteProfile(path: "/tmp/shop.sqlite"))
        #expect(input.placeholders.map(\.number) == [1, 2, 3, 2])
        #expect(input.missing.isEmpty)
        let anonymous = input.anonymous
        #expect(anonymous.sql == "SELECT * FROM orders WHERE id = ? AND customer = ? OR note = ? OR customer = ? -- ?")
        #expect(anonymous.values == [.integer(7), .text("Oslo"), .blob([0x00, 0xFF]), .text("Oslo")])
        let named = input.named
        #expect(named.sql == "SELECT * FROM orders WHERE id = ?1 AND customer = :customer OR note = ?3 OR customer = :customer -- ?")
        #expect(named.values.map(\.name) == ["?1", ":customer", "?3"])

        // A gap in the numbers closes up for the library that binds by name; a parameter without a value goes as NULL.
        let gap = SQLiteQueryCodeInput(sql: "SELECT ?5, @name, ?5", parameters: [RelationalParameter(value: "x", type: real)],
                                       profile: SQLiteProfile(path: "/tmp/shop.sqlite"))
        #expect(gap.named.sql == "SELECT ?1, @name, ?1")
        #expect(gap.named.values.map(\.name) == ["?1", "@name"])
        #expect(gap.anonymous.values == [.null, .null, .null])
        #expect(gap.missing == ["?5", "@name"])
        let program = SQLiteQueryCode.generate(sql: "SELECT ?5, @name, ?5", parameters: [], profile: SQLiteProfile(path: "/tmp/shop.sqlite"), language: .python)
        #expect(notes(program) == "The parameters ?5 and @name have no values here, so the program sends NULL for them.")
        #expect(program.contains("PARAMETERS = (None, None, None)"))
    }

    @Test("Of several statements the program runs the first and says so; a trigger's body is one statement; rows or changes")
    func statements() {
        let profile = SQLiteProfile(path: "/tmp/shop.sqlite")
        let several = SQLiteQueryCodeInput(sql: "UPDATE orders SET total = ?; SELECT ?;", parameters: [RelationalParameter(value: "1")], profile: profile)
        #expect(several.statementCount == 2)
        #expect(several.anonymous.sql == "UPDATE orders SET total = ?")
        #expect(several.anonymous.values == [.text("1")])
        #expect(!several.returnsRows)
        let program = SQLiteQueryCode.generate(sql: "UPDATE orders SET total = 1; SELECT 2", parameters: [], profile: profile, language: .ruby)
        #expect(notes(program).hasPrefix("The SQL holds 2 statements, and sqlite3 runs one at a time: this program runs the first."))

        let trigger = "CREATE TRIGGER t AFTER INSERT ON orders BEGIN UPDATE c SET n = CASE WHEN 1 THEN 2 END; DELETE FROM d; END;"
        #expect(SQLiteQueryCodeInput(sql: trigger, parameters: [], profile: profile).statementCount == 1)
        for (sql, returns) in [("WITH x AS (SELECT 1) SELECT * FROM x", true), ("WITH x AS (SELECT 1) DELETE FROM t WHERE id IN x", false),
                               ("DELETE FROM t RETURNING id", true), ("PRAGMA table_info(t)", true), ("INSERT INTO t SELECT 1", false),
                               ("VALUES (1)", true), ("CREATE TABLE t (a)", false)] {
            #expect(SQLiteQueryCodeInput(sql: sql, parameters: [], profile: profile).returnsRows == returns, "\(sql)")
        }
    }

    @Test("Each program opens the file the connection's way, with its attachments, and says what its library can't do")
    func programs() {
        let attachment = SQLiteAttachment(schemaName: "archive", path: "/tmp/old data.sqlite", isReadOnly: true)
        let profile = SQLiteProfile(path: "/tmp/my shop.sqlite", isImmutable: true, busyTimeoutMilliseconds: 2500, attachments: [attachment])
        let sql = "SELECT *\nFROM orders\nWHERE id = :id"
        let parameters = [RelationalParameter(name: "id", value: "42", type: integer)]
        func program(_ language: SQLiteQueryCode.Language) -> String {
            SQLiteQueryCode.generate(sql: sql, parameters: parameters, profile: profile, language: language)
        }
        let uri = "file:/tmp/my%20shop.sqlite?mode=ro&immutable=1"

        let python = program(.python)
        #expect(python.contains("DATABASE = \"" + uri + "\""))
        #expect(python.contains("QUERY = \"\"\"\nSELECT *\nFROM orders\nWHERE id = ?\n\"\"\""))
        #expect(python.contains("PARAMETERS = (42,)"))
        #expect(python.contains("sqlite3.connect(DATABASE, uri=True, timeout=2.5, isolation_level=None)"))
        #expect(python.contains("connection.execute(\"PRAGMA foreign_keys = ON\")"))
        // The main file is read-only, so the attachment is too, by the connection's flags.
        #expect(python.contains("connection.execute(\"ATTACH DATABASE 'file:/tmp/old%20data.sqlite?mode=ro' AS archive\")"))

        let javascript = program(.javascript)
        #expect(notes(javascript) == "better-sqlite3 can’t open a file immutable, so this program opens it read-only.")
        #expect(javascript.contains("{ fileMustExist: true, readonly: true, timeout: 2500 }"))
        #expect(javascript.contains("const parameters = [42];"))

        let java = program(.java)
        #expect(java.contains("config.setReadOnly(true);") && java.contains("config.enforceForeignKeys(true);") && java.contains("Object[] parameters = { 42L };"))

        let csharp = program(.csharp)
        #expect(csharp.contains("const string database = \"" + uri + "\";"))
        #expect(csharp.contains("command.Parameters.AddWithValue(\":id\", 42L);") && notes(csharp).isEmpty)
        #expect(csharp.contains("WHERE id = :id"))
        #expect(csharp.contains("Mode = SqliteOpenMode.ReadOnly,") && csharp.contains("DefaultTimeout = 3,"))

        let go = program(.go)
        #expect(go.contains("const dsn = \"" + uri + "&_foreign_keys=1&_busy_timeout=2500\""))
        #expect(go.contains("db.SetMaxOpenConns(1)") && go.contains("args := []any{int64(42)}") && go.contains("rows, err := db.Query(query, args...)"))

        #expect(program(.ruby).contains("flags: SQLite3::Constants::Open::READONLY | SQLite3::Constants::Open::URI)"))
        let php = program(.php)
        #expect(php.hasPrefix("<?php\n\n// ") && notes(php) == "PDO_SQLITE can’t open a file immutable, so this program opens it read-only.")
        #expect(php.contains("$statement->bindValue(1, 42, PDO::PARAM_INT);"))
        #expect(program(.rust).contains("let parameters: Vec<Value> = vec![Value::Integer(42)];"))
        let swift = program(.swift)
        #expect(swift.contains("let database = \"" + uri + "\""))
        #expect(swift.contains("check(sqlite3_open_v2(database, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil), db)"))
        #expect(swift.contains("let parameters: [Value] = [.integer(42)]"))
    }

    @Test("C# binds every parameter by its name, and a read-only attachment of a writable file is said to open read-write; the program names System, so it builds without implicit usings")
    func csharpNames() {
        let attachment = SQLiteAttachment(schemaName: "old", path: "/tmp/old.sqlite", isReadOnly: true)
        let profile = SQLiteProfile(path: "/tmp/shop.sqlite", enforcesForeignKeys: false, attachments: [attachment])
        // `?` is SQLite's first parameter here, and takes the first value without a name.
        let program = SQLiteQueryCode.generate(sql: "SELECT ?, :id, $note", parameters: [
            RelationalParameter(name: ":id", value: "1", type: integer), RelationalParameter(value: "x"), RelationalParameter(name: "note", value: nil),
        ], profile: profile, language: .csharp)
        #expect(notes(program) == "Microsoft.Data.Sqlite can’t attach a database read-only here, so this program attaches old read-write.")
        #expect(program.contains("const string database = \"/tmp/shop.sqlite\";"))
        #expect(program.contains("const string query = \"SELECT ?1, :id, $note\";"))
        #expect(program.contains("command.Parameters.AddWithValue(\":id\", 1L);"))
        #expect(program.contains("command.Parameters.AddWithValue(\"?1\", \"x\");"))
        #expect(program.contains("command.Parameters.AddWithValue(\"$note\", DBNull.Value);"))
        #expect(program.contains("setup.CommandText = \"PRAGMA busy_timeout = 5000; ATTACH DATABASE '/tmp/old.sqlite' AS old\";"))
        #expect(!program.contains("ForeignKeys"))
        let usings = program.split(separator: "\n").filter { $0.hasPrefix("using ") && $0.hasSuffix(";") && !$0.contains("=") && !$0.contains("(") }
        #expect(usings == ["using System;", "using Microsoft.Data.Sqlite;"], "Console, Convert and DBNull need System: \(usings)")
    }
}

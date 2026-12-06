import Foundation

/// The programs, one per language. Each opens the database file the connection's way, runs the statement with its
/// parameters and prints its rows, or how many rows it changed. What a library can't do the connection's way, a second
/// statement it won't run and a parameter without a value are said in a comment at the top.
enum SQLiteQueryCodePrograms {
    typealias Input = SQLiteQueryCodeInput
    typealias Value = SQLiteQueryCodeInput.Value

    /// The program in `language`, with its notes in a comment at the top.
    static func program(_ input: Input, language: SQLiteQueryCode.Language) -> String {
        var notes = QueryCodeNotes()
        let library = language.libraryName
        if input.statementCount > 1 {
            notes.add("The SQL holds \(input.statementCount) statements, and \(library) runs one at a time: this program runs the first. Make a "
                + "program from each of the others.")
        }
        if !input.missing.isEmpty {
            let names = TransferText.list(input.missing)
            notes.add(input.missing.count == 1 ? "The parameter \(names) has no value here, so the program sends NULL for it."
                : "The parameters \(names) have no values here, so the program sends NULL for them.")
        }
        let lines: [String] = switch language {
        case .python: python(input)
        case .javascript: javascript(input, notes: &notes)
        case .java: java(input, notes: &notes)
        case .csharp: csharp(input, notes: &notes)
        case .go: go(input)
        case .ruby: ruby(input)
        case .php: php(input, notes: &notes)
        case .rust: rust(input)
        case .swift: swift(input)
        }
        let prefix = language == .python || language == .ruby ? "# " : "// "
        var header = notes.commentLines().flatMap { $0.split(whereSeparator: \.isNewline) }.map { prefix + $0 }
        if !header.isEmpty { header.append("") }
        // PHP's comments go after its opening tag.
        if language == .php { return (["<?php", ""] + header + lines).joined(separator: "\n") + "\n" }
        return (header + lines).joined(separator: "\n") + "\n"
    }

    /// The notes for a library that opens files only by their paths: no immutable file, no read-only attachment.
    private static func pathOnly(_ library: String, _ input: Input, notes: inout QueryCodeNotes) {
        if input.isImmutable { notes.add("\(library) can’t open a file immutable, so this program opens it read-only.") }
        let attachments = input.readOnlyAttachments
        if !attachments.isEmpty {
            notes.add("\(library) can’t attach a database read-only here, so this program attaches \(TransferText.list(attachments)) read-write.")
        }
    }

    // MARK: Python

    /// A program with Python's own sqlite3 module.
    static func python(_ input: Input) -> [String] {
        let (sql, values) = input.anonymous
        var lines = ["import sqlite3", "", "DATABASE = " + PythonQueryCode.string(input.database(asURI: input.isReadOnly)), "QUERY = " + pythonQuery(sql)]
        if !values.isEmpty { lines.append("PARAMETERS = (" + values.map(pythonValue).joined(separator: ", ") + (values.count == 1 ? ",)" : ")")) }
        let seconds = Double(input.busyTimeoutMilliseconds) / 1000
        lines += ["", "connection = sqlite3.connect(DATABASE, uri=True, timeout=\(seconds), isolation_level=None)"]
        if input.enforcesForeignKeys { lines.append("connection.execute(\"PRAGMA foreign_keys = ON\")") }
        lines += input.attachments.map { "connection.execute(" + PythonQueryCode.string(input.attachStatement($0, uri: true)) + ")" }
        lines += [
            "cursor = connection.execute(QUERY" + (values.isEmpty ? "" : ", PARAMETERS") + ")",
            "if cursor.description is None:",
            "    if cursor.rowcount >= 0:",
            "        print(f\"({cursor.rowcount} rows affected)\")",
            "else:",
            "    columns = [column[0] for column in cursor.description]",
            "    for row in cursor:",
            "        print(dict(zip(columns, row)))",
            "connection.close()",
        ]
        return lines
    }

    private static func pythonValue(_ value: Value) -> String {
        switch value {
        case .null: "None"
        case .integer(let number): String(number)
        case .real(let number): number.isFinite ? QueryCodeText.doubleLiteral(number) : "float(\"" + (number.isNaN ? "nan" : number < 0 ? "-inf" : "inf") + "\")"
        case .text(let text): PythonQueryCode.string(text)
        case .blob(let bytes): "bytes.fromhex(\"" + hex(bytes) + "\")"
        }
    }

    /// A triple-quoted string for SQL of several lines, when nothing in it needs an escape; a plain literal otherwise.
    private static func pythonQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "\"\"\""), !holds(sql, "\\"), !sql.hasSuffix("\""), !needsEscape(sql) else {
            return PythonQueryCode.string(sql)
        }
        return "\"\"\"\n" + sql + "\n\"\"\""
    }

    // MARK: JavaScript

    /// A Node.js program with better-sqlite3.
    static func javascript(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        pathOnly("better-sqlite3", input, notes: &notes)
        let (sql, values) = input.anonymous
        var options = ["fileMustExist: true"]
        if input.isReadOnly { options.append("readonly: true") }
        options.append("timeout: \(input.busyTimeoutMilliseconds)")
        var lines = [
            "const Database = require(\"better-sqlite3\");",
            "",
            "const path = " + JavaScriptQueryCode.string(input.path) + ";",
            "const query = " + javascriptQuery(sql) + ";",
            "const parameters = [" + values.map(javascriptValue).joined(separator: ", ") + "];",
            "",
            "const db = new Database(path, { " + options.joined(separator: ", ") + " });",
            "try {",
        ]
        if input.enforcesForeignKeys { lines.append("  db.pragma(\"foreign_keys = ON\");") }
        lines += input.attachments.map { "  db.exec(" + JavaScriptQueryCode.string(input.attachStatement($0, uri: false)) + ");" }
        lines += [
            "  const statement = db.prepare(query);",
            "  if (statement.reader) {",
            "    for (const row of statement.iterate(...parameters)) {",
            "      console.log(row);",
            "    }",
            "  } else {",
            "    const info = statement.run(...parameters);",
            "    console.log(`${info.changes} rows affected`);",
            "  }",
            "} finally {",
            "  db.close();",
            "}",
        ]
        return lines
    }

    private static func javascriptValue(_ value: Value) -> String {
        switch value {
        case .null: "null"
        // Beyond 2^53 a number loses digits: a BigInt keeps them, and binds as an integer.
        case .integer(let number): number.magnitude > 9_007_199_254_740_991 ? "\(number)n" : String(number)
        case .real(let number): number.isFinite ? QueryCodeText.doubleLiteral(number) : number.isNaN ? "NaN" : number < 0 ? "-Infinity" : "Infinity"
        case .text(let text): JavaScriptQueryCode.string(text)
        case .blob(let bytes): "Buffer.from(\"" + hex(bytes) + "\", \"hex\")"
        }
    }

    /// A template literal for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func javascriptQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "`"), !holds(sql, "${"), !holds(sql, "\\"), !needsEscape(sql) else {
            return JavaScriptQueryCode.string(sql)
        }
        return "`\n" + sql + "\n`"
    }

    // MARK: Java

    /// A JDBC program with SQLite JDBC.
    static func java(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        pathOnly("SQLite JDBC", input, notes: &notes)
        let (sql, values) = input.anonymous
        var imports = ["java.sql.Connection", "java.sql.DriverManager", "java.sql.PreparedStatement", "java.sql.ResultSet", "java.sql.ResultSetMetaData",
                       "org.sqlite.SQLiteConfig"]
        if values.contains(where: { if case .blob = $0 { true } else { false } }) { imports.append("java.util.HexFormat") }
        if !input.attachments.isEmpty { imports.append("java.sql.Statement") }
        var lines = imports.sorted().map { "import " + $0 + ";" }
        lines += [
            "",
            "public class Query {",
            "    static final String PATH = " + JavaQueryCode.string(input.path) + ";",
            "    static final String QUERY = " + javaQuery(sql) + ";",
            "",
            "    public static void main(String[] args) throws Exception {",
            "        SQLiteConfig config = new SQLiteConfig();",
        ]
        if input.isReadOnly { lines.append("        config.setReadOnly(true);") }
        if input.enforcesForeignKeys { lines.append("        config.enforceForeignKeys(true);") }
        lines.append("        config.setBusyTimeout(\(input.busyTimeoutMilliseconds));")
        lines.append("        Object[] parameters = {" + (values.isEmpty ? "" : " " + values.map(javaValue).joined(separator: ", ") + " ") + "};")
        lines.append("        try (Connection connection = DriverManager.getConnection(\"jdbc:sqlite:\" + PATH, config.toProperties())) {")
        if !input.attachments.isEmpty {
            lines.append("            try (Statement attach = connection.createStatement()) {")
            lines += input.attachments.map { "                attach.execute(" + JavaQueryCode.string(input.attachStatement($0, uri: false)) + ");" }
            lines.append("            }")
        }
        lines += [
            "            try (PreparedStatement statement = connection.prepareStatement(QUERY)) {",
            "                for (int i = 0; i < parameters.length; i++) {",
            "                    statement.setObject(i + 1, parameters[i]);",
            "                }",
            "                if (statement.execute()) {",
            "                    try (ResultSet rows = statement.getResultSet()) {",
            "                        ResultSetMetaData columns = rows.getMetaData();",
            "                        while (rows.next()) {",
            "                            StringBuilder line = new StringBuilder();",
            "                            for (int i = 1; i <= columns.getColumnCount(); i++) {",
            "                                if (i > 1) {",
            "                                    line.append(\", \");",
            "                                }",
            "                                line.append(columns.getColumnLabel(i)).append(\" = \").append(rows.getObject(i));",
            "                            }",
            "                            System.out.println(line);",
            "                        }",
            "                    }",
            "                } else {",
            "                    System.out.println(statement.getUpdateCount() + \" rows affected\");",
            "                }",
            "            }",
            "        }",
            "    }",
            "}",
        ]
        return lines
    }

    private static func javaValue(_ value: Value) -> String {
        switch value {
        case .null: "null"
        case .integer(let number): "\(number)L"
        case .real(let number):
            number.isFinite ? QueryCodeText.doubleLiteral(number) : number.isNaN ? "Double.NaN" : number < 0 ? "Double.NEGATIVE_INFINITY" : "Double.POSITIVE_INFINITY"
        case .text(let text): JavaQueryCode.string(text)
        case .blob(let bytes): "HexFormat.of().parseHex(\"" + hex(bytes) + "\")"
        }
    }

    /// A text block for SQL of several lines, when nothing in it needs an escape or ends a line with a space; a plain
    /// string otherwise.
    private static func javaQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "\"\"\""), !holds(sql, "\\"), !holds(sql + "\n", " \n"), !holds(sql + "\n", "\t\n"), !needsEscape(sql) else {
            return JavaQueryCode.string(sql)
        }
        let body = sql.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "            " + $0 }
        return "\"\"\"\n" + body.joined(separator: "\n") + "\n            \"\"\""
    }

    // MARK: C#

    /// A .NET program with Microsoft.Data.Sqlite, which binds parameters by name.
    static func csharp(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let attachments = input.readOnlyAttachments
        if !attachments.isEmpty {
            notes.add("Microsoft.Data.Sqlite can’t attach a database read-only here, so this program attaches \(TransferText.list(attachments)) read-write.")
        }
        let (sql, values) = input.named
        // Console, Convert and DBNull: the program builds without a project's implicit usings too.
        var lines = [
            "using System;",
            "using Microsoft.Data.Sqlite;",
            "",
            // A file: URI opens a file immutable; the library takes one when the data source starts with file:.
            "const string database = " + CSharpQueryCode.string(input.database(asURI: input.isImmutable)) + ";",
            "const string query = " + csharpQuery(sql) + ";",
            "",
            "var settings = new SqliteConnectionStringBuilder",
            "{",
            "    DataSource = database,",
            "    Mode = SqliteOpenMode." + (input.isReadOnly ? "ReadOnly" : "ReadWrite") + ",",
        ]
        if input.enforcesForeignKeys { lines.append("    ForeignKeys = true,") }
        // The library waits for a lock as long as a command may run, in whole seconds.
        lines.append("    DefaultTimeout = \(max((input.busyTimeoutMilliseconds + 999) / 1000, 1)),")
        lines += [
            "};",
            "using var connection = new SqliteConnection(settings.ToString());",
            "connection.Open();",
            "using (var setup = connection.CreateCommand())",
            "{",
            "    setup.CommandText = " + CSharpQueryCode.string((["PRAGMA busy_timeout = \(input.busyTimeoutMilliseconds)"]
                + input.attachments.map { input.attachStatement($0, uri: false) }).joined(separator: "; ")) + ";",
            "    setup.ExecuteNonQuery();",
            "}",
            "using var command = connection.CreateCommand();",
            "command.CommandText = query;",
        ]
        lines += values.map { "command.Parameters.AddWithValue(" + CSharpQueryCode.string($0.name) + ", " + csharpValue($0.value) + ");" }
        lines += [
            "using var reader = command.ExecuteReader();",
            "if (reader.FieldCount == 0)",
            "{",
            "    Console.WriteLine($\"{reader.RecordsAffected} rows affected\");",
            "}",
            "while (reader.Read())",
            "{",
            "    var values = new string[reader.FieldCount];",
            "    for (var i = 0; i < reader.FieldCount; i++)",
            "    {",
            "        values[i] = reader.GetName(i) + \" = \" + (reader.IsDBNull(i) ? \"NULL\" : reader.GetValue(i));",
            "    }",
            "    Console.WriteLine(string.Join(\", \", values));",
            "}",
        ]
        return lines
    }

    private static func csharpValue(_ value: Value) -> String {
        switch value {
        case .null: "DBNull.Value"
        case .integer(let number): "\(number)L"
        case .real(let number):
            number.isFinite ? QueryCodeText.doubleLiteral(number) : number.isNaN ? "double.NaN" : number < 0 ? "double.NegativeInfinity" : "double.PositiveInfinity"
        case .text(let text): CSharpQueryCode.string(text)
        case .blob(let bytes): "Convert.FromHexString(\"" + hex(bytes) + "\")"
        }
    }

    /// A verbatim string for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func csharpQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !needsEscape(sql) else { return CSharpQueryCode.string(sql) }
        return "@\"\n" + ScalarText.doubling("\"", in: sql) + "\n\""
    }

    // MARK: Go

    /// A Go program with database/sql and go-sqlite3, whose data source name is the file's URI and the driver's settings.
    static func go(_ input: Input) -> [String] {
        let (sql, values) = input.anonymous
        var settings: [String] = []
        if input.enforcesForeignKeys { settings.append("_foreign_keys=1") }
        settings.append("_busy_timeout=\(input.busyTimeoutMilliseconds)")
        let uri = input.database(asURI: true)
        let dsn = uri + (uri.contains("?") ? "&" : "?") + settings.joined(separator: "&")
        let usesMath = values.contains { if case .real(let number) = $0 { !number.isFinite } else { false } }
        var imports = ["\"database/sql\"", "\"fmt\"", "\"os\""]
        if usesMath { imports.append("\"math\"") }
        if input.returnsRows { imports.append("\"strings\"") }
        var lines = ["package main", "", "import ("] + imports.sorted().map { "\t" + $0 }
        lines += ["", "\t_ \"github.com/mattn/go-sqlite3\"", ")", "", "const dsn = " + GoQueryCode.string(dsn), "", "const query = " + goQuery(sql), "", "func main() {"]
        lines += ["\tdb, err := sql.Open(\"sqlite3\", dsn)", "\tcheck(err)", "\tdefer db.Close()"]
        if !input.attachments.isEmpty {
            // An attached database belongs to the connection that attached it.
            lines.append("\tdb.SetMaxOpenConns(1)")
            for attachment in input.attachments {
                lines += ["\t_, err = db.Exec(" + GoQueryCode.string(input.attachStatement(attachment, uri: true)) + ")", "\tcheck(err)"]
            }
        }
        lines.append("\targs := []any{" + values.map(goValue).joined(separator: ", ") + "}")
        if input.returnsRows {
            lines += [
                "\trows, err := db.Query(query, args...)",
                "\tcheck(err)",
                "\tdefer rows.Close()",
                "\tcolumns, err := rows.Columns()",
                "\tcheck(err)",
                "\tvalues := make([]any, len(columns))",
                "\tpointers := make([]any, len(columns))",
                "\tfor i := range values {",
                "\t\tpointers[i] = &values[i]",
                "\t}",
                "\tfor rows.Next() {",
                "\t\tcheck(rows.Scan(pointers...))",
                "\t\tparts := make([]string, len(columns))",
                "\t\tfor i, column := range columns {",
                "\t\t\tparts[i] = fmt.Sprintf(\"%s = %v\", column, values[i])",
                "\t\t}",
                "\t\tfmt.Println(strings.Join(parts, \", \"))",
                "\t}",
                "\tcheck(rows.Err())",
            ]
        } else {
            lines += [
                "\tresult, err := db.Exec(query, args...)",
                "\tcheck(err)",
                "\tcount, err := result.RowsAffected()",
                "\tcheck(err)",
                "\tfmt.Printf(\"%d rows affected\\n\", count)",
            ]
        }
        lines += ["}", "", "func check(err error) {", "\tif err != nil {", "\t\tfmt.Fprintln(os.Stderr, err)", "\t\tos.Exit(1)", "\t}", "}"]
        return lines
    }

    private static func goValue(_ value: Value) -> String {
        switch value {
        case .null: "nil"
        case .integer(let number): "int64(\(number))"
        case .real(let number):
            number.isFinite ? "float64(" + QueryCodeText.doubleLiteral(number) + ")" : number.isNaN ? "math.NaN()" : number < 0 ? "math.Inf(-1)" : "math.Inf(1)"
        case .text(let text): GoQueryCode.string(text)
        case .blob(let bytes): "[]byte{" + bytes.map { "0x" + QueryCodeText.hexDigits($0, width: 2) }.joined(separator: ", ") + "}"
        }
    }

    /// A raw string for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func goQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "`"), !sql.contains("\r"), !needsEscape(sql) else { return GoQueryCode.string(sql) }
        return "`\n" + sql + "\n`"
    }

    // MARK: Ruby

    /// A Ruby program with the sqlite3 gem.
    static func ruby(_ input: Input) -> [String] {
        let (sql, values) = input.anonymous
        var lines = ["require \"sqlite3\"", "", "DATABASE = " + RubyQueryCode.string(input.database(asURI: input.isImmutable))] + rubyQuery(sql)
        lines.append("PARAMETERS = [" + values.map(rubyValue).joined(separator: ", ") + "].freeze")
        let mode = input.isReadOnly ? "READONLY" : "READWRITE"
        lines += [
            "",
            "db = SQLite3::Database.new(DATABASE, results_as_hash: true,",
            "                                     flags: SQLite3::Constants::Open::\(mode) | SQLite3::Constants::Open::URI)",
            "begin",
            "  db.busy_timeout = \(input.busyTimeoutMilliseconds)",
        ]
        if input.enforcesForeignKeys { lines.append("  db.execute(\"PRAGMA foreign_keys = ON\")") }
        lines += input.attachments.map { "  db.execute(" + RubyQueryCode.string(input.attachStatement($0, uri: true)) + ")" }
        lines += [
            "  db.prepare(QUERY) do |statement|",
            "    if statement.columns.empty?",
            "      statement.execute!(*PARAMETERS)",
            "      puts \"#{db.changes} rows affected\"",
            "    else",
            "      statement.execute(*PARAMETERS).each { |row| p row }",
            "    end",
            "  end",
            "ensure",
            "  db.close",
            "end",
        ]
        return lines
    }

    private static func rubyValue(_ value: Value) -> String {
        switch value {
        case .null: "nil"
        case .integer(let number): String(number)
        case .real(let number): number.isFinite ? QueryCodeText.doubleLiteral(number) : number.isNaN ? "Float::NAN" : number < 0 ? "-Float::INFINITY" : "Float::INFINITY"
        case .text(let text): RubyQueryCode.string(text)
        case .blob(let bytes): "SQLite3::Blob.new([\"" + hex(bytes) + "\"].pack(\"H*\"))"
        }
    }

    /// A squiggly heredoc for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func rubyQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "SQL" }), !sql.contains("\r"), !needsEscape(sql) else {
            return ["QUERY = " + RubyQueryCode.string(sql)]
        }
        return ["QUERY = <<~'SQL'"] + lines.map { $0.isEmpty ? "" : "  " + $0 } + ["SQL"]
    }

    // MARK: PHP

    /// A PHP program with PDO and PDO_SQLITE.
    static func php(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        pathOnly("PDO_SQLITE", input, notes: &notes)
        let (sql, values) = input.anonymous
        if values.contains(where: { if case .real = $0 { true } else { false } }) {
            notes.add("PDO binds a real number as text: SQLite makes it a number where the column's type asks for one.")
        }
        var lines = ["$path = " + PHPQueryCode.string(input.path) + ";"] + phpQuery(sql)
        lines += [
            "",
            "$pdo = new PDO('sqlite:' . $path, null, null, [",
            "    PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,",
            "    PDO::SQLITE_ATTR_OPEN_FLAGS => PDO::SQLITE_OPEN_" + (input.isReadOnly ? "READONLY" : "READWRITE") + ",",
            "]);",
            "$pdo->exec('PRAGMA busy_timeout = \(input.busyTimeoutMilliseconds)');",
        ]
        if input.enforcesForeignKeys { lines.append("$pdo->exec('PRAGMA foreign_keys = ON');") }
        lines += input.attachments.map { "$pdo->exec(" + PHPQueryCode.string(input.attachStatement($0, uri: false)) + ");" }
        lines.append("$statement = $pdo->prepare($query);")
        lines += values.enumerated().map { "$statement->bindValue(\($0.offset + 1), " + phpValue($0.element) + ");" }
        lines += [
            "$statement->execute();",
            "if ($statement->columnCount() > 0) {",
            "    while (($row = $statement->fetch(PDO::FETCH_ASSOC)) !== false) {",
            "        print_r($row);",
            "    }",
            "} else {",
            "    echo $statement->rowCount(), \" rows affected\\n\";",
            "}",
        ]
        return lines
    }

    private static func phpValue(_ value: Value) -> String {
        switch value {
        case .null: "null, PDO::PARAM_NULL"
        case .integer(let number): "\(number), PDO::PARAM_INT"
        case .real(let number): PHPQueryCode.string(QueryCodeText.doubleLiteral(number)) + ", PDO::PARAM_STR"
        case .text(let text): PHPQueryCode.string(text) + ", PDO::PARAM_STR"
        case .blob(let bytes): "hex2bin('" + hex(bytes) + "'), PDO::PARAM_LOB"
        }
    }

    /// A nowdoc for SQL of several lines; a plain string otherwise.
    private static func phpQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        // A carriage return is a line break to PHP, and joins the line feed after it to Swift.
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("SQL") }), !holds(sql, "\r") else {
            return ["$query = " + PHPQueryCode.string(sql) + ";"]
        }
        return ["$query = <<<'SQL'"] + lines.map(String.init) + ["SQL;"]
    }

    // MARK: Rust

    /// A Rust program with rusqlite.
    static func rust(_ input: Input) -> [String] {
        let (sql, values) = input.anonymous
        let mode = input.isReadOnly ? "SQLITE_OPEN_READ_ONLY" : "SQLITE_OPEN_READ_WRITE"
        var lines = [
            "use rusqlite::types::Value;",
            "use rusqlite::{params_from_iter, Connection, OpenFlags};",
            "use std::time::Duration;",
            "",
            "const DATABASE: &str = " + SQLServerQueryCodePrograms.rustString(input.database(asURI: input.isImmutable)) + ";",
            "const QUERY: &str = " + rustQuery(sql) + ";",
            "",
            "fn main() -> rusqlite::Result<()> {",
            "    let flags = OpenFlags::\(mode) | OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_NO_MUTEX;",
            "    let connection = Connection::open_with_flags(DATABASE, flags)?;",
            "    connection.busy_timeout(Duration::from_millis(\(input.busyTimeoutMilliseconds)))?;",
        ]
        if input.enforcesForeignKeys { lines.append("    connection.execute_batch(\"PRAGMA foreign_keys = ON\")?;") }
        lines += input.attachments.map { "    connection.execute_batch(" + SQLServerQueryCodePrograms.rustString(input.attachStatement($0, uri: true)) + ")?;" }
        lines += [
            "    let parameters: Vec<Value> = vec![" + values.map(rustValue).joined(separator: ", ") + "];",
            "    let mut statement = connection.prepare(QUERY)?;",
            "    if statement.column_count() == 0 {",
            "        let count = statement.execute(params_from_iter(parameters))?;",
            "        println!(\"{count} rows affected\");",
            "    } else {",
            "        let names: Vec<String> = statement.column_names().iter().map(|name| name.to_string()).collect();",
            "        let mut rows = statement.query(params_from_iter(parameters))?;",
            "        while let Some(row) = rows.next()? {",
            "            let mut parts = Vec::new();",
            "            for (index, name) in names.iter().enumerate() {",
            "                let value: Value = row.get(index)?;",
            "                parts.push(format!(\"{name} = {value:?}\"));",
            "            }",
            "            println!(\"{}\", parts.join(\", \"));",
            "        }",
            "    }",
            "    Ok(())",
            "}",
        ]
        return lines
    }

    private static func rustValue(_ value: Value) -> String {
        switch value {
        case .null: "Value::Null"
        case .integer(let number): "Value::Integer(\(number))"
        case .real(let number):
            "Value::Real(" + (number.isFinite ? QueryCodeText.doubleLiteral(number) : number.isNaN ? "f64::NAN" : number < 0 ? "f64::NEG_INFINITY" : "f64::INFINITY") + ")"
        case .text(let text): "Value::Text(" + SQLServerQueryCodePrograms.rustString(text) + ".into())"
        case .blob(let bytes): "Value::Blob(vec![" + bytes.map { "0x" + QueryCodeText.hexDigits($0, width: 2) }.joined(separator: ", ") + "])"
        }
    }

    /// A raw string, as many `#`s around it as it needs, when nothing in it needs an escape; a plain string otherwise.
    private static func rustQuery(_ sql: String) -> String {
        guard !needsEscape(sql) else { return SQLServerQueryCodePrograms.rustString(sql) }
        var hashes = "#"
        while holds(sql, "\"" + hashes) { hashes += "#" }
        return "r" + hashes + "\"" + sql + "\"" + hashes
    }

    // MARK: Swift

    /// A Swift program with the SQLite that comes with macOS, through its C interface.
    static func swift(_ input: Input) -> [String] {
        let (sql, values) = input.anonymous
        let mode = input.isReadOnly ? "SQLITE_OPEN_READONLY" : "SQLITE_OPEN_READWRITE"
        var lines = [
            "import Foundation",
            "import SQLite3",
            "",
            "let database = " + MySQLQueryCodePrograms.swiftString(input.database(asURI: input.isImmutable)),
            "let query = " + swiftQuery(sql),
            "",
            "/// A parameter's value as SQLite keeps it.",
            "enum Value {",
            "    case null, integer(Int64), real(Double), text(String), blob([UInt8])",
            "}",
            "",
            "let parameters: [Value] = [" + values.map(swiftValue).joined(separator: ", ") + "]",
            "/// SQLite copies text and bytes as it's given them.",
            "let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)",
            "",
            "/// Stops the program with SQLite's message when a call fails.",
            "func check(_ code: Int32, _ db: OpaquePointer?) {",
            "    guard code == SQLITE_OK || code == SQLITE_ROW || code == SQLITE_DONE else {",
            "        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? \"SQLite error \\(code)\"",
            "        FileHandle.standardError.write(Data((message + \"\\n\").utf8))",
            "        exit(1)",
            "    }",
            "}",
            "",
            "var db: OpaquePointer?",
            "check(sqlite3_open_v2(database, &db, \(mode) | SQLITE_OPEN_URI, nil), db)",
            "check(sqlite3_busy_timeout(db, \(input.busyTimeoutMilliseconds)), db)",
        ]
        if input.enforcesForeignKeys { lines.append("check(sqlite3_exec(db, \"PRAGMA foreign_keys = ON\", nil, nil, nil), db)") }
        lines += input.attachments.map { "check(sqlite3_exec(db, " + MySQLQueryCodePrograms.swiftString(input.attachStatement($0, uri: true)) + ", nil, nil, nil), db)" }
        lines += [
            "var statement: OpaquePointer?",
            "check(sqlite3_prepare_v2(db, query, -1, &statement, nil), db)",
            "for (index, value) in parameters.enumerated() {",
            "    let position = Int32(index + 1)",
            "    switch value {",
            "    case .null: check(sqlite3_bind_null(statement, position), db)",
            "    case .integer(let number): check(sqlite3_bind_int64(statement, position, number), db)",
            "    case .real(let number): check(sqlite3_bind_double(statement, position, number), db)",
            "    case .text(let text): check(sqlite3_bind_text(statement, position, text, -1, transient), db)",
            "    case .blob(let bytes): check(sqlite3_bind_blob(statement, position, bytes, Int32(bytes.count), transient), db)",
            "    }",
            "}",
            "let columns = sqlite3_column_count(statement)",
            "if columns == 0 {",
            "    check(sqlite3_step(statement), db)",
            "    print(\"\\(sqlite3_changes(db)) rows affected\")",
            "} else {",
            "    var code = sqlite3_step(statement)",
            "    while code == SQLITE_ROW {",
            "        var parts: [String] = []",
            "        for column in 0..<columns {",
            "            let name = String(cString: sqlite3_column_name(statement, column))",
            "            switch sqlite3_column_type(statement, column) {",
            "            case SQLITE_NULL: parts.append(name + \" = NULL\")",
            "            case SQLITE_INTEGER: parts.append(name + \" = \\(sqlite3_column_int64(statement, column))\")",
            "            case SQLITE_FLOAT: parts.append(name + \" = \\(sqlite3_column_double(statement, column))\")",
            "            case SQLITE_BLOB: parts.append(name + \" = \\(sqlite3_column_bytes(statement, column)) bytes\")",
            "            default: parts.append(name + \" = \" + String(cString: sqlite3_column_text(statement, column)))",
            "            }",
            "        }",
            "        print(parts.joined(separator: \", \"))",
            "        code = sqlite3_step(statement)",
            "    }",
            "    check(code, db)",
            "}",
            "sqlite3_finalize(statement)",
            "sqlite3_close(db)",
        ]
        return lines
    }

    private static func swiftValue(_ value: Value) -> String {
        switch value {
        case .null: ".null"
        case .integer(let number): ".integer(\(number))"
        case .real(let number): ".real(" + (number.isFinite ? QueryCodeText.doubleLiteral(number) : number.isNaN ? ".nan" : number < 0 ? "-.infinity" : ".infinity") + ")"
        case .text(let text): ".text(" + MySQLQueryCodePrograms.swiftString(text) + ")"
        case .blob(let bytes): ".blob([" + bytes.map { "0x" + QueryCodeText.hexDigits($0, width: 2, uppercase: true) }.joined(separator: ", ") + "])"
        }
    }

    /// A multi-line string for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func swiftQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "\"\"\""), !holds(sql, "\\"), !needsEscape(sql) else { return MySQLQueryCodePrograms.swiftString(sql) }
        return "\"\"\"\n" + sql.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "    " + $0 }.joined(separator: "\n")
            + "\n    \"\"\""
    }

    // MARK: Text

    /// Bytes as lower-case hex digits, two to a byte.
    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { QueryCodeText.hexDigits($0, width: 2) }.joined()
    }

    /// Whether `sql` holds `part`, scalar for scalar.
    private static func holds(_ sql: String, _ part: String) -> Bool {
        sql.utf8.contains(part.utf8)
    }

    /// Whether text holds a character a literal must escape, other than line breaks and tabs.
    private static func needsEscape(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }
    }
}

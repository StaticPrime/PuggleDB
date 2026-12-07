import Foundation

/// Query Code for Snowflake: a program in another language that signs in to the profile's account the profile's way, with
/// Snowflake's own driver for that language, runs a statement with its parameters and prints what it returns.
public enum SnowflakeQueryCode {
    /// The languages a program can be in, each with Snowflake's driver for it.
    public enum Language: String, Hashable, Sendable, CaseIterable, Identifiable {
        case python, javascript, java, csharp, go, php

        public var id: Self { self }

        public var displayName: String {
            switch self {
            case .python: "Python"
            case .javascript: "JavaScript (Node.js)"
            case .java: "Java"
            case .csharp: "C#"
            case .go: "Go"
            case .php: "PHP"
            }
        }

        public var fileExtension: String {
            switch self {
            case .python: "py"
            case .javascript: "js"
            case .java: "java"
            case .csharp: "cs"
            case .go: "go"
            case .php: "php"
            }
        }

        /// Snowflake's driver the program uses.
        public var libraryName: String {
            switch self {
            case .python: "snowflake-connector-python"
            case .javascript: "snowflake-sdk"
            case .java: "Snowflake JDBC"
            case .csharp: "Snowflake.Data"
            case .go: "gosnowflake"
            case .php: "PDO Snowflake"
            }
        }
    }

    /// The environment variables programs read secrets from: none is ever written into a program.
    public enum Variable {
        public static let password = "SNOWFLAKE_PASSWORD"
        public static let passcode = "SNOWFLAKE_PASSCODE"
        public static let privateKeyFile = "SNOWFLAKE_PRIVATE_KEY_FILE"
        public static let privateKeyPassphrase = "SNOWFLAKE_PRIVATE_KEY_PASSPHRASE"
        public static let token = "SNOWFLAKE_TOKEN"
    }

    /// A complete program that signs in to the profile's account its way (secrets from environment variables, named in a
    /// comment at the top), starts in the profile's role, warehouse, database and schema, runs the statement with each
    /// parameter as `?` and its value as text (Snowflake converts it where it's used), and prints the rows it returns.
    /// The drivers run one statement at a time, so of several the program runs the first. What a driver can't do the
    /// profile's way is said in the comment too, with what the program does instead, and so is an SSH tunnel or a proxy
    /// PuggleDB goes through (the program connects directly) and plain HTTP to a host on this Mac (the program uses it too).
    public static func generate(sql: String, parameters: [RelationalParameter], profile: SnowflakeProfile, language: Language) -> String {
        SnowflakeQueryCodePrograms.program(SnowflakeQueryCodeInput(sql: sql, parameters: parameters, profile: profile), language: language)
    }
}

/// What every program states: the account and how it signs in, where it starts, the statement and its values.
struct SnowflakeQueryCodeInput {
    /// How a program signs in.
    enum SignIn: Hashable {
        case password
        case mfa(passcode: Bool)
        case keyPair
        case token
        case browser
        case oauth(viaBrowser: Bool)
    }

    var account: String
    var user: String
    var role: String
    var warehouse: String
    var database: String
    var schema: String
    /// The host when the profile names one (PrivateLink, another domain), with its port when not 443 (always over plain HTTP).
    var host: String?
    var port: Int?
    /// The profile connects over plain HTTP, which PuggleDB allows only to a host on this Mac (a local stand-in); the
    /// programs do the same.
    var plainHTTP: Bool
    /// PuggleDB reaches the account through an SSH tunnel or a proxy; the programs connect directly, and say so.
    var usesSSH: Bool
    var proxy: ProxySettings?
    var signIn: SignIn
    /// The statement the program runs, each parameter written `?`.
    var sql: String
    var values: [String?]
    var statementCount: Int
    /// The parameters given no value, as written: the program sends NULL for them.
    var missing: [String]

    init(sql: String, parameters: [RelationalParameter], profile: SnowflakeProfile) {
        account = profile.account
        user = profile.user
        role = profile.role
        warehouse = profile.warehouse
        database = profile.database
        schema = profile.schema
        let host = profile.host.trimmingCharacters(in: .whitespaces)
        let plainHTTP = !host.isEmpty && !profile.usesTLS && profile.isLoopbackHost
        self.host = host.isEmpty ? nil : host
        self.plainHTTP = plainHTTP
        if host.isEmpty {
            port = nil
        } else if plainHTTP {
            port = profile.port > 0 ? profile.port : 80
        } else {
            port = profile.port == 443 || profile.port <= 0 ? nil : profile.port
        }
        usesSSH = profile.usesSSH
        proxy = profile.proxy.flatMap { $0.host.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        signIn = switch profile.authentication {
        case .password: .password
        case .passwordWithMFA(let method): .mfa(passcode: method == .passcode)
        case .keyPair: .keyPair
        case .programmaticAccessToken: .token
        case .browserSSO: .browser
        case .oauth: .oauth(viaBrowser: true)
        case .oauthAccessToken: .oauth(viaBrowser: false)
        }
        let statements = SnowflakeScript(sql).sqlStatements
        statementCount = statements.count
        let first = statements.count > 1 ? statements[0].text : sql.trimmingCharacters(in: .whitespacesAndNewlines)
        (self.sql, values, missing) = Self.positional(first, parameters: parameters)
    }

    /// The statement with every bind written `?`, and the value each takes in order: `?` the next given, `:N` the Nth
    /// (so one used twice is sent twice).
    static func positional(_ sql: String, parameters: [RelationalParameter]) -> (sql: String, values: [String?], missing: [String]) {
        var statement = sql
        while statement.hasSuffix(";") || statement.last?.isWhitespace == true { statement.removeLast() }
        let script = SnowflakeScript(statement)
        let binds = script.bindIndexes.map { script.source.tokens[$0] }
        guard !binds.isEmpty else { return (statement, [], []) }
        var text = ""
        var values: [String?] = []
        var missing: [String] = []
        var location = 0
        var next = 0
        for token in binds {
            text += script.source.text(NSRange(location: location, length: token.range.location - location)) + "?"
            location = token.range.location + token.range.length
            let written = script.source.text(of: token)
            let index: Int
            if written.hasPrefix(":"), let number = Int(written.dropFirst()), number > 0 {
                index = number - 1
            } else {
                index = next
                next += 1
            }
            if index < parameters.count {
                values.append(parameters[index].value)
            } else {
                values.append(nil)
                if !missing.contains(written) { missing.append(written == "?" ? "?\(index + 1)" : written) }
            }
        }
        text += script.source.text(NSRange(location: location, length: script.source.units.count - location))
        return (text, values, missing)
    }

    /// The account's host, as JDBC's URL names it.
    var urlHost: String {
        Self.address(host ?? account + ".snowflakecomputing.com", port: port)
    }

    /// `http` over plain HTTP, else `https`.
    var scheme: String { plainHTTP ? "http" : "https" }

    /// A host with its port for a URL or a sentence, an IPv6 address in brackets.
    static func address(_ host: String, port: Int?) -> String {
        (host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : host) + (port.map { ":\($0)" } ?? "")
    }

    /// The environment variables the program reads, by what's in them.
    var variables: [String] {
        switch signIn {
        case .password: [SnowflakeQueryCode.Variable.password]
        case .mfa(let passcode): [SnowflakeQueryCode.Variable.password] + (passcode ? [SnowflakeQueryCode.Variable.passcode] : [])
        case .keyPair: [SnowflakeQueryCode.Variable.privateKeyFile, SnowflakeQueryCode.Variable.privateKeyPassphrase]
        case .token, .oauth: [SnowflakeQueryCode.Variable.token]
        case .browser: []
        }
    }
}

/// The programs, one language each.
enum SnowflakeQueryCodePrograms {
    typealias Input = SnowflakeQueryCodeInput
    typealias Variable = SnowflakeQueryCode.Variable

    static func program(_ input: Input, language: SnowflakeQueryCode.Language) -> String {
        var notes = QueryCodeNotes()
        let library = language.libraryName
        if input.usesSSH {
            notes.add("PuggleDB reaches this account through an SSH tunnel" + (input.proxy == nil ? "" : " and a proxy")
                + "; this program connects to it directly, so run it where the account can be reached.")
        } else if let proxy = input.proxy {
            notes.add("PuggleDB reaches this account through the \(proxy.kind == .socks5 ? "SOCKS5" : "HTTP") proxy at "
                + "\(Input.address(proxy.host.trimmingCharacters(in: .whitespaces), port: proxy.port)); this program connects to it directly, so run it "
                + "where the account can be reached.")
        }
        if input.plainHTTP {
            notes.add("PuggleDB connects to \(input.urlHost) on this Mac over plain HTTP, and so does this program.")
        }
        if input.statementCount > 1 {
            notes.add("The SQL holds \(input.statementCount) statements, and \(library) runs one at a time: this program runs the first. Make a "
                + "program from each of the others.")
        }
        if !input.missing.isEmpty {
            let names = TransferText.list(input.missing)
            notes.add(input.missing.count == 1 ? "The parameter \(names) has no value here, so the program sends NULL for it."
                : "The parameters \(names) have no values here, so the program sends NULL for them.")
        }
        var input = input
        if language == .php { phpSignIn(&input, notes: &notes) }
        switch input.signIn {
        case .password: notes.add("Set \(Variable.password) to the password before running it.")
        case .mfa(let passcode):
            notes.add(passcode ? "Set \(Variable.password) to the password and \(Variable.passcode) to a passcode from your authenticator app before running it."
                : "Set \(Variable.password) to the password before running it, then approve the sign-in on your phone.")
        case .keyPair:
            notes.add("Set \(Variable.privateKeyFile) to the private key's file (PEM) before running it, and \(Variable.privateKeyPassphrase) to its "
                + "passphrase when it's encrypted.")
        case .token: notes.add("Set \(Variable.token) to the programmatic access token before running it.")
        case .browser: notes.add("It signs in through your company's identity provider in the browser.")
        case .oauth(let viaBrowser):
            if viaBrowser { notes.add("PuggleDB gets its OAuth token in the browser; this program takes an access token you got another way.") }
            notes.add("Set \(Variable.token) to the OAuth access token before running it.")
        }
        let lines: [String] = switch language {
        case .python: python(input)
        case .javascript: javascript(input)
        case .java: java(input)
        case .csharp: csharp(input)
        case .go: go(input)
        case .php: php(input)
        }
        let prefix = language == .python ? "# " : "// "
        var header = notes.commentLines().map { prefix + $0 }
        if !header.isEmpty { header.append("") }
        if language == .php { return (["<?php", ""] + header + lines).joined(separator: "\n") + "\n" }
        return (header + lines).joined(separator: "\n") + "\n"
    }

    /// The context settings the profile names: role, warehouse, database and schema, by each driver's key.
    static func context(_ input: Input, database: String = "database") -> [(key: String, value: String)] {
        [("role", input.role), ("warehouse", input.warehouse), (database, input.database), ("schema", input.schema)].filter { !$0.value.isEmpty }
    }

    // MARK: Python

    static func python(_ input: Input) -> [String] {
        func env(_ name: String) -> String { "os.environ[" + PythonQueryCode.string(name) + "]" }
        var settings = [("account", PythonQueryCode.string(input.account)), ("user", PythonQueryCode.string(input.user))]
        switch input.signIn {
        case .password: settings.append(("password", env(Variable.password)))
        case .mfa(let passcode):
            settings += [("password", env(Variable.password)), ("authenticator", "\"username_password_mfa\"")]
            if passcode { settings.append(("passcode", env(Variable.passcode))) }
        case .keyPair:
            settings += [("authenticator", "\"SNOWFLAKE_JWT\""), ("private_key_file", env(Variable.privateKeyFile)),
                         ("private_key_file_pwd", "os.environ.get(" + PythonQueryCode.string(Variable.privateKeyPassphrase) + ")")]
        case .token: settings.append(("password", env(Variable.token)))
        case .browser: settings.append(("authenticator", "\"externalbrowser\""))
        case .oauth: settings += [("authenticator", "\"oauth\""), ("token", env(Variable.token))]
        }
        if let host = input.host { settings.append(("host", PythonQueryCode.string(host))) }
        if let port = input.port { settings.append(("port", String(port))) }
        if input.plainHTTP { settings.append(("protocol", "\"http\"")) }
        settings += context(input).map { ($0.key, PythonQueryCode.string($0.value)) }
        // os only when a setting reads the environment: single sign-on reads nothing.
        var lines = settings.contains(where: { $0.1.hasPrefix("os.") }) ? ["import os", ""] : []
        lines += ["import snowflake.connector", "", "# Binds each ? on the server.", "snowflake.connector.paramstyle = \"qmark\"", "",
                  "QUERY = " + PythonQueryCode.string(input.sql)]
        if !input.values.isEmpty {
            lines.append("PARAMETERS = (" + input.values.map { $0.map(PythonQueryCode.string) ?? "None" }.joined(separator: ", ")
                         + (input.values.count == 1 ? ",)" : ")"))
        }
        lines += ["", "connection = snowflake.connector.connect("] + settings.map { "    \($0.0)=\($0.1)," } + [")"]
        lines += [
            "try:",
            "    cursor = connection.cursor()",
            "    cursor.execute(QUERY" + (input.values.isEmpty ? "" : ", PARAMETERS") + ")",
            "    if cursor.description is None:",
            "        print(f\"({cursor.rowcount} rows affected)\")",
            "    else:",
            "        columns = [column[0] for column in cursor.description]",
            "        for row in cursor:",
            "            print(dict(zip(columns, row)))",
            "finally:",
            "    connection.close()",
        ]
        return lines
    }

    // MARK: JavaScript

    static func javascript(_ input: Input) -> [String] {
        func env(_ name: String) -> String { "process.env." + name }
        var settings = [("account", JavaScriptQueryCode.string(input.account)), ("username", JavaScriptQueryCode.string(input.user))]
        switch input.signIn {
        case .password: settings.append(("password", env(Variable.password)))
        case .mfa(let passcode):
            settings += [("password", env(Variable.password)), ("authenticator", "\"USERNAME_PASSWORD_MFA\"")]
            if passcode { settings.append(("passcode", env(Variable.passcode))) }
        case .keyPair:
            settings += [("authenticator", "\"SNOWFLAKE_JWT\""), ("privateKeyPath", env(Variable.privateKeyFile)),
                         ("privateKeyPass", env(Variable.privateKeyPassphrase))]
        case .token: settings.append(("password", env(Variable.token)))
        case .browser: settings.append(("authenticator", "\"EXTERNALBROWSER\""))
        case .oauth: settings += [("authenticator", "\"OAUTH\""), ("token", env(Variable.token))]
        }
        if input.host != nil { settings.append(("accessUrl", JavaScriptQueryCode.string(input.scheme + "://" + input.urlHost))) }
        settings += context(input).map { ($0.key, JavaScriptQueryCode.string($0.value)) }
        var lines = ["const snowflake = require(\"snowflake-sdk\");", "", "const QUERY = " + JavaScriptQueryCode.string(input.sql) + ";"]
        if !input.values.isEmpty {
            lines.append("const PARAMETERS = [" + input.values.map { $0.map(JavaScriptQueryCode.string) ?? "null" }.joined(separator: ", ") + "];")
        }
        lines += ["", "async function main() {", "  const connection = snowflake.createConnection({"] + settings.map { "    \($0.0): \($0.1)," } + ["  });"]
        lines += [
            "  await new Promise((resolve, reject) => connection.connectAsync((error) => (error ? reject(error) : resolve())));",
            "  try {",
            "    const rows = await new Promise((resolve, reject) => {",
            "      connection.execute({",
            "        sqlText: QUERY,",
        ]
        if !input.values.isEmpty { lines.append("        binds: PARAMETERS,") }
        lines += [
            "        complete: (error, statement, rows) => (error ? reject(error) : resolve(rows)),",
            "      });",
            "    });",
            "    for (const row of rows) console.log(row);",
            "  } finally {",
            "    await new Promise((resolve) => connection.destroy(() => resolve()));",
            "  }",
            "}",
            "",
            "main().catch((error) => {",
            "  console.error(error);",
            "  process.exitCode = 1;",
            "});",
        ]
        return lines
    }

    // MARK: Java

    static func java(_ input: Input) -> [String] {
        func env(_ name: String) -> String { "variable(\"" + name + "\")" }
        var settings = [("account", JavaQueryCode.string(input.account)), ("user", JavaQueryCode.string(input.user))]
        switch input.signIn {
        case .password: settings.append(("password", env(Variable.password)))
        case .mfa(let passcode):
            settings += [("password", env(Variable.password)), ("authenticator", "\"username_password_mfa\"")]
            if passcode { settings.append(("passcode", env(Variable.passcode))) }
        case .keyPair:
            settings += [("authenticator", "\"snowflake_jwt\""), ("private_key_file", env(Variable.privateKeyFile))]
        case .token: settings.append(("password", env(Variable.token)))
        case .browser: settings.append(("authenticator", "\"externalbrowser\""))
        case .oauth: settings += [("authenticator", "\"oauth\""), ("token", env(Variable.token))]
        }
        // The driver's switch for plain HTTP (the URL names the host and port).
        if input.plainHTTP { settings.append(("ssl", "\"off\"")) }
        settings += context(input, database: "db").map { ($0.key, JavaQueryCode.string($0.value)) }
        var lines = [
            "import java.sql.Connection;", "import java.sql.DriverManager;", "import java.sql.PreparedStatement;", "import java.sql.ResultSet;",
            "import java.sql.ResultSetMetaData;",
        ]
        if input.values.contains(where: { $0 == nil }) { lines.append("import java.sql.Types;") }
        lines += ["import java.util.Properties;", "", "public class Query {", "    static final String QUERY = " + JavaQueryCode.string(input.sql) + ";", "",
                  "    public static void main(String[] args) throws Exception {", "        Properties properties = new Properties();"]
        lines += settings.map { "        properties.put(\"\($0.0)\", \($0.1));" }
        if input.signIn == .keyPair {
            lines += ["        String passphrase = System.getenv(\"\(Variable.privateKeyPassphrase)\");",
                      "        if (passphrase != null) properties.put(\"private_key_pwd\", passphrase);"]
        }
        lines += [
            "        String url = " + JavaQueryCode.string("jdbc:snowflake://" + input.urlHost + "/") + ";",
            "        try (Connection connection = DriverManager.getConnection(url, properties);",
            "             PreparedStatement statement = connection.prepareStatement(QUERY)) {",
        ]
        for (index, value) in input.values.enumerated() {
            lines.append(value.map { "            statement.setString(\(index + 1), \(JavaQueryCode.string($0)));" }
                         ?? "            statement.setNull(\(index + 1), Types.VARCHAR);")
        }
        lines += [
            "            if (statement.execute()) {",
            "                try (ResultSet rows = statement.getResultSet()) {",
            "                    ResultSetMetaData columns = rows.getMetaData();",
            "                    while (rows.next()) {",
            "                        StringBuilder line = new StringBuilder();",
            "                        for (int i = 1; i <= columns.getColumnCount(); i++) {",
            "                            if (i > 1) line.append(\", \");",
            "                            line.append(columns.getColumnLabel(i)).append(\": \").append(rows.getString(i));",
            "                        }",
            "                        System.out.println(line);",
            "                    }",
            "                }",
            "            } else {",
            "                System.out.println(\"(\" + statement.getUpdateCount() + \" rows affected)\");",
            "            }",
            "        }",
            "    }",
        ]
        if input.signIn != .browser {
            lines += [
                "",
                "    static String variable(String name) {",
                "        String value = System.getenv(name);",
                "        if (value == null) throw new IllegalStateException(\"Set \" + name + \" first.\");",
                "        return value;",
                "    }",
            ]
        }
        lines.append("}")
        return lines
    }

    // MARK: C#

    static func csharp(_ input: Input) -> [String] {
        func env(_ name: String) -> String { "Environment.GetEnvironmentVariable(\"" + name + "\")" }
        var settings = [("account", CSharpQueryCode.string(input.account)), ("user", CSharpQueryCode.string(input.user))]
        var password: String?
        switch input.signIn {
        case .password: password = Variable.password
        case .mfa(let passcode):
            password = Variable.password
            settings.append(("authenticator", "\"username_password_mfa\""))
            if passcode { settings.append(("passcode", env(Variable.passcode))) }
        case .keyPair:
            settings += [("authenticator", "\"snowflake_jwt\""), ("private_key_file", env(Variable.privateKeyFile))]
        case .token: password = Variable.token
        case .browser: settings.append(("authenticator", "\"externalbrowser\""))
        case .oauth: settings += [("authenticator", "\"oauth\""), ("token", env(Variable.token))]
        }
        if let host = input.host { settings.append(("host", CSharpQueryCode.string(host))) }
        if let port = input.port { settings.append(("port", "\"\(port)\"")) }
        if input.plainHTTP { settings.append(("scheme", "\"http\"")) }
        settings += context(input, database: "db").map { ($0.key, CSharpQueryCode.string($0.value)) }
        // System.Data for the parameters' DbType.
        var lines = input.values.isEmpty ? ["using System;", "using System.Data.Common;"] : ["using System;", "using System.Data;", "using System.Data.Common;"]
        if password != nil { lines.append("using System.Net;") }
        lines += ["using Snowflake.Data.Client;", "", "const string Query = " + CSharpQueryCode.string(input.sql) + ";"]
        if !input.values.isEmpty {
            lines.append("object?[] parameters = { " + input.values.map { $0.map(CSharpQueryCode.string) ?? "null" }.joined(separator: ", ") + " };")
        }
        lines += ["", "var settings = new DbConnectionStringBuilder", "{"] + settings.map { "    [\"\($0.0)\"] = \($0.1)," } + ["};"]
        if input.signIn == .keyPair {
            lines += ["var passphrase = " + env(Variable.privateKeyPassphrase) + ";", "if (passphrase != null) settings[\"private_key_pwd\"] = passphrase;"]
        }
        lines += ["", "using var connection = new SnowflakeDbConnection();", "connection.ConnectionString = settings.ConnectionString;"]
        if let password {
            lines.append("connection.Password = new NetworkCredential(\"\", \(env(password))).SecurePassword;")
        }
        lines += ["connection.Open();", "", "using var command = connection.CreateCommand();", "command.CommandText = Query;"]
        if !input.values.isEmpty {
            lines += [
                "for (var i = 0; i < parameters.Length; i++)",
                "{",
                "    var parameter = command.CreateParameter();",
                "    parameter.ParameterName = (i + 1).ToString();",
                "    parameter.DbType = DbType.String;",
                "    parameter.Value = parameters[i] ?? DBNull.Value;",
                "    command.Parameters.Add(parameter);",
                "}",
            ]
        }
        lines += [
            "using var reader = command.ExecuteReader();",
            "while (reader.Read())",
            "{",
            "    var fields = new string[reader.FieldCount];",
            "    for (var i = 0; i < reader.FieldCount; i++)",
            "    {",
            "        fields[i] = reader.GetName(i) + \": \" + (reader.IsDBNull(i) ? \"NULL\" : reader.GetValue(i));",
            "    }",
            "    Console.WriteLine(string.Join(\", \", fields));",
            "}",
        ]
        return lines
    }

    // MARK: Go

    static func go(_ input: Input) -> [String] {
        func env(_ name: String) -> String { "os.Getenv(\"" + name + "\")" }
        var settings = [("Account", GoQueryCode.string(input.account)), ("User", GoQueryCode.string(input.user))]
        switch input.signIn {
        case .password: settings.append(("Password", env(Variable.password)))
        case .mfa(let passcode):
            settings += [("Password", env(Variable.password)), ("Authenticator", "sf.AuthTypeUsernamePasswordMFA")]
            if passcode { settings.append(("Passcode", env(Variable.passcode))) }
        case .keyPair: settings += [("Authenticator", "sf.AuthTypeJwt"), ("PrivateKey", "privateKey()")]
        case .token: settings.append(("Password", env(Variable.token)))
        case .browser: settings.append(("Authenticator", "sf.AuthTypeExternalBrowser"))
        case .oauth: settings += [("Authenticator", "sf.AuthTypeOAuth"), ("Token", env(Variable.token))]
        }
        if let host = input.host {
            settings += [("Host", GoQueryCode.string(host)), ("Port", String(input.port ?? 443)), ("Protocol", "\"\(input.scheme)\"")]
        }
        let names = ["role": "Role", "warehouse": "Warehouse", "database": "Database", "schema": "Schema"]
        settings += context(input).map { (names[$0.key] ?? $0.key, GoQueryCode.string($0.value)) }
        let width = settings.map(\.0.count).max() ?? 0
        let keyPair = input.signIn == .keyPair
        var imports = keyPair ? ["\"crypto/rsa\"", "\"database/sql\"", "\"encoding/pem\"", "\"fmt\"", "\"log\"", "\"os\""] : ["\"database/sql\"", "\"fmt\"", "\"log\"", "\"os\""]
        if !settings.contains(where: { $0.1.hasPrefix("os.") }) && !keyPair { imports.removeAll { $0 == "\"os\"" } }
        var lines = ["package main", "", "import ("] + imports.map { "\t" + $0 } + ["", "\tsf \"github.com/snowflakedb/gosnowflake/v2\""]
        if keyPair { lines.append("\t\"github.com/youmark/pkcs8\"") }
        lines += [")", "", "const query = " + GoQueryCode.string(input.sql), "", "func main() {", "\tconfig := &sf.Config{"]
        lines += settings.map { "\t\t" + ($0.0 + ":").padding(toLength: width + 1, withPad: " ", startingAt: 0) + " " + $0.1 + "," }
        lines += [
            "\t}",
            "\tdsn, err := sf.DSN(config)",
            "\tif err != nil {",
            "\t\tlog.Fatal(err)",
            "\t}",
            "\tdb, err := sql.Open(\"snowflake\", dsn)",
            "\tif err != nil {",
            "\t\tlog.Fatal(err)",
            "\t}",
            "\tdefer db.Close()",
            "",
            "\trows, err := db.Query(query" + input.values.map { ", " + ($0.map(GoQueryCode.string) ?? "nil") }.joined() + ")",
            "\tif err != nil {",
            "\t\tlog.Fatal(err)",
            "\t}",
            "\tdefer rows.Close()",
            "\tcolumns, err := rows.Columns()",
            "\tif err != nil {",
            "\t\tlog.Fatal(err)",
            "\t}",
            "\tfor rows.Next() {",
            "\t\tvalues := make([]any, len(columns))",
            "\t\tpointers := make([]any, len(columns))",
            "\t\tfor i := range values {",
            "\t\t\tpointers[i] = &values[i]",
            "\t\t}",
            "\t\tif err := rows.Scan(pointers...); err != nil {",
            "\t\t\tlog.Fatal(err)",
            "\t\t}",
            "\t\trow := map[string]any{}",
            "\t\tfor i, column := range columns {",
            "\t\t\trow[column] = values[i]",
            "\t\t}",
            "\t\tfmt.Println(row)",
            "\t}",
            "\tif err := rows.Err(); err != nil {",
            "\t\tlog.Fatal(err)",
            "\t}",
            "}",
        ]
        if keyPair {
            lines += [
                "",
                "// privateKey reads the PEM file \(Variable.privateKeyFile) names, decrypted with \(Variable.privateKeyPassphrase) when it's set.",
                "func privateKey() *rsa.PrivateKey {",
                "\tdata, err := os.ReadFile(os.Getenv(\"\(Variable.privateKeyFile)\"))",
                "\tif err != nil {",
                "\t\tlog.Fatal(err)",
                "\t}",
                "\tblock, _ := pem.Decode(data)",
                "\tif block == nil {",
                "\t\tlog.Fatal(\"the private key's file holds no PEM block\")",
                "\t}",
                "\tvar passwords [][]byte",
                "\tif passphrase := os.Getenv(\"\(Variable.privateKeyPassphrase)\"); passphrase != \"\" {",
                "\t\tpasswords = append(passwords, []byte(passphrase))",
                "\t}",
                "\tkey, err := pkcs8.ParsePKCS8PrivateKeyRSA(block.Bytes, passwords...)",
                "\tif err != nil {",
                "\t\tlog.Fatal(err)",
                "\t}",
                "\treturn key",
                "}",
            ]
        }
        return lines
    }

    // MARK: PHP

    /// PDO Snowflake has no setting for an OAuth access token (its `token` is another sign-in's), so OAuth gives way to a
    /// programmatic access token as the password; it signs in every other way as the profile does.
    static func phpSignIn(_ input: inout Input, notes: inout QueryCodeNotes) {
        guard case .oauth = input.signIn else { return }
        notes.add("PDO Snowflake can’t sign in with an OAuth access token, so this program signs in with a programmatic access token as the password.")
        input.signIn = .token
    }

    /// A value in PDO's DSN, each `;` doubled: PDO reads `;;` as one `;`, where one alone would end the value.
    static func dsnValue(_ value: String) -> String { value.replacingOccurrences(of: ";", with: ";;") }

    static func php(_ input: Input) -> [String] {
        func env(_ name: String) -> String { "getenv(" + PHPQueryCode.string(name) + ")" }
        // A DSN value read when the program runs, doubled the same way.
        func dsnEnv(_ name: String) -> String { "str_replace(';', ';;', " + env(name) + ")" }
        var dsn = "snowflake:account=" + dsnValue(input.account)
        if let host = input.host { dsn += ";host=" + dsnValue(host) + ";port=\(input.port ?? 443)" }
        if input.plainHTTP { dsn += ";protocol=http" }
        switch input.signIn {
        case .mfa: dsn += ";authenticator=username_password_mfa"
        case .browser: dsn += ";authenticator=externalbrowser"
        default: break
        }
        dsn += context(input).map { ";\($0.key)=" + dsnValue($0.value) }.joined()
        var lines = ["$query = " + PHPQueryCode.string(input.sql) + ";"]
        lines.append("$parameters = [" + input.values.map { $0.map(PHPQueryCode.string) ?? "null" }.joined(separator: ", ") + "];")
        lines += ["", "$dsn = " + PHPQueryCode.string(dsn) + ";"]
        let password: String
        switch input.signIn {
        case .keyPair:
            lines += ["$dsn .= \";authenticator=SNOWFLAKE_JWT;priv_key_file=\" . \(dsnEnv(Variable.privateKeyFile));",
                      "if (\(env(Variable.privateKeyPassphrase)) !== false) {",
                      "    $dsn .= \";priv_key_file_pwd=\" . \(dsnEnv(Variable.privateKeyPassphrase));",
                      "}"]
            password = "\"\""
        case .mfa(passcode: true):
            lines.append("$dsn .= \";passcode=\" . \(dsnEnv(Variable.passcode));")
            password = env(Variable.password)
        case .browser: password = "\"\""
        case .token, .oauth: password = env(Variable.token)
        case .password, .mfa(passcode: false): password = env(Variable.password)
        }
        lines += [
            "$pdo = new PDO($dsn, " + PHPQueryCode.string(input.user) + ", " + password + ", [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);",
            "",
            "$statement = $pdo->prepare($query);",
            "$statement->execute($parameters);",
            "foreach ($statement->fetchAll(PDO::FETCH_ASSOC) as $row) {",
            "    print_r($row);",
            "}",
        ]
        return lines
    }
}

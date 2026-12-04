import Foundation

/// The programs, one per language. Each connects with the profile’s settings (secrets from environment variables),
/// runs the batch with its parameters sent as Unicode text, which SQL Server converts to whatever each use needs, and
/// prints every result set’s rows, or what the batch changed. Where a library can’t sign in the connection’s way, a
/// comment at the top says so and what the program does instead.
enum SQLServerQueryCodePrograms {
    /// What a program states.
    typealias Input = SQLServerQueryCodeInput

    /// The program in `language`, with its notes in a comment at the top.
    static func program(_ input: Input, language: SQLServerQueryCode.Language) -> String {
        var notes = QueryCodeNotes()
        if SQLServerQueryCodeSQL.hasBatchSeparators(input.sql) {
            notes.add("The SQL has GO lines, which only a client splits batches on: sent as one batch, the server refuses it, so run each batch on its own.")
        }
        let lines: [String] = switch language {
        case .python: python(input, notes: &notes)
        case .javascript: javascript(input, notes: &notes)
        case .java: java(input, notes: &notes)
        case .csharp: csharp(input, notes: &notes)
        case .go: go(input, notes: &notes)
        case .ruby: ruby(input, notes: &notes)
        case .php: php(input, notes: &notes)
        case .rust: rust(input, notes: &notes)
        }
        let prefix = language == .python || language == .ruby ? "# " : "// "
        // A note may hold an account’s name: every line of it is a comment.
        var header = notes.commentLines().flatMap { $0.split(whereSeparator: \.isNewline) }.map { prefix + $0 }
        if !header.isEmpty { header.append("") }
        // PHP’s comments go after its opening tag.
        if language == .php { return (["<?php", ""] + header + lines).joined(separator: "\n") + "\n" }
        return (header + lines).joined(separator: "\n") + "\n"
    }

    /// The note for a sign-in a library can’t make, which falls back to a SQL Server login read from the environment.
    private static func fallback(_ library: String, _ what: String, notes: inout QueryCodeNotes) {
        notes.add("\(library) can’t sign in \(what) here, so this program signs in with a SQL Server login instead: set "
            + "\(SQLServerQueryCode.userVariable) and \(SQLServerQueryCode.passwordVariable).")
    }

    /// What a sign-in is, for the fallback note: "with Kerberos", "to a Windows account with NTLM".
    private static func signInWords(_ authentication: SQLServerAuthentication) -> String {
        switch authentication {
        case .sqlLogin: "with a SQL Server login"
        case .windows: "to a Windows account with NTLM"
        case .kerberos: "with Kerberos"
        case .entraInteractive: "to Microsoft Entra ID in the browser"
        case .entraDeviceCode: "to Microsoft Entra ID with a device code"
        case .entraServicePrincipal: "as a Microsoft Entra ID service principal"
        case .entraAccessToken: "with a Microsoft Entra ID access token"
        }
    }

    // MARK: Python

    /// A pyodbc program, through the ODBC Driver 18 for SQL Server.
    static func python(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let (sql, order) = SQLServerQueryCodeSQL.rewritten(input.sql, parameters: input.parameterNames) { _ in "?" }
        var settings: [(String, String)] = [("Server", PythonQueryCode.string(input.serverText))]
        if !input.database.isEmpty { settings.append(("Database", PythonQueryCode.string(input.database))) }
        var usesEnvironment = false
        var credential: String?
        switch input.authentication {
        case .sqlLogin(let user):
            settings += [("UID", PythonQueryCode.string(user)), ("PWD", "os.environ[" + PythonQueryCode.string(SQLServerQueryCode.passwordVariable) + "]")]
            usesEnvironment = true
        case .windows(let user, let domain):
            let account = domain.isEmpty ? user : domain + "\\" + user
            notes.add("The ODBC driver signs in to Windows accounts on macOS and Linux with Kerberos rather than NTLM, so this program uses a Kerberos "
                + "ticket for \(account).")
            settings.append(("Trusted_Connection", "\"Yes\""))
        case .kerberos:
            settings.append(("Trusted_Connection", "\"Yes\""))
        case .entraInteractive(let hint):
            credential = "InteractiveBrowserCredential(" + (hint.map { "login_hint=" + PythonQueryCode.string($0) } ?? "") + ")"
        case .entraDeviceCode:
            credential = "DeviceCodeCredential()"
        case .entraServicePrincipal(let clientID, let tenantID):
            credential = "ClientSecretCredential(" + PythonQueryCode.string(tenantID) + ", " + PythonQueryCode.string(clientID) + ", os.environ["
                + PythonQueryCode.string(SQLServerQueryCode.clientSecretVariable) + "])"
            usesEnvironment = true
        case .entraAccessToken:
            usesEnvironment = true
        }
        settings.append(("Encrypt", "\"" + ["Optional", "Mandatory", "Strict"][[SQLServerEncryption.optional, .mandatory, .strict].firstIndex(of: input.encryption) ?? 1] + "\""))
        if input.encryption != .strict { settings.append(("TrustServerCertificate", input.trustServerCertificate ? "\"Yes\"" : "\"No\"")) }
        if let name = input.hostNameInCertificate { settings.append(("HostnameInCertificate", PythonQueryCode.string(name))) }
        if input.readOnlyIntent { settings.append(("ApplicationIntent", "\"ReadOnly\"")) }
        if input.multiSubnetFailover { settings.append(("MultiSubnetFailover", "\"Yes\"")) }
        let token = input.authentication.isEntra
        var lines: [String] = []
        if usesEnvironment { lines.append("import os") }
        if token { lines.append("import struct") }
        if !lines.isEmpty { lines.append("") }
        lines.append("import pyodbc")
        if let credential { lines.append("from azure.identity import " + credential.prefix { $0 != "(" }) }
        lines += ["", "QUERY = " + pythonQuery(sql), "", ""]
        lines += [
            "def odbc_value(text):",
            "    \"\"\"A connection string value, in braces when a character in it would end or break the setting.\"\"\"",
            "    if any(character in text for character in \";{}=\") or text != text.strip():",
            "        return \"{\" + text.replace(\"}\", \"}}\") + \"}\"",
            "    return text",
            "",
            "",
            "settings = {",
        ]
        lines += settings.map { "    " + PythonQueryCode.string($0.0) + ": " + $0.1 + "," }
        lines += [
            "}",
            "connection_string = \"Driver={ODBC Driver 18 for SQL Server};\" + \";\".join(",
            "    f\"{key}={odbc_value(value)}\" for key, value in settings.items()",
            ")",
        ]
        if token {
            if let credential {
                lines.append("token = " + credential + ".get_token(" + PythonQueryCode.string(Input.entraScope) + ").token.encode(\"utf-16-le\")")
            } else {
                lines.append("token = os.environ[" + PythonQueryCode.string(SQLServerQueryCode.accessTokenVariable) + "].encode(\"utf-16-le\")")
            }
            lines.append("# The driver takes an access token as its length, then its UTF-16 bytes (SQL_COPT_SS_ACCESS_TOKEN, 1256).")
            lines.append("connection = pyodbc.connect(connection_string, attrs_before={1256: struct.pack(f\"<I{len(token)}s\", len(token), token)})")
        } else {
            lines.append("connection = pyodbc.connect(connection_string)")
        }
        lines.append("cursor = connection.cursor()")
        let values = order.map { input.value(of: $0).map(PythonQueryCode.string) ?? "None" }
        lines.append("cursor.execute(" + (["QUERY"] + values).joined(separator: ", ") + ")")
        lines += [
            "while True:",
            "    if cursor.description is None:",
            "        if cursor.rowcount >= 0:",
            "            print(f\"({cursor.rowcount} rows affected)\")",
            "    else:",
            "        columns = [column[0] for column in cursor.description]",
            "        for row in cursor:",
            "            print(dict(zip(columns, row)))",
            "    if not cursor.nextset():",
            "        break",
            "connection.close()",
        ]
        return lines
    }

    /// A triple-quoted string for SQL of several lines, when nothing in it needs an escape; a plain literal otherwise.
    private static func pythonQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !sql.utf8.contains("\"\"\"".utf8), !ScalarText.contains("\\", in: sql), sql.unicodeScalars.last != "\"", !needsEscape(sql) else {
            return PythonQueryCode.string(sql)
        }
        return "\"\"\"\n" + sql + "\n\"\"\""
    }

    // MARK: JavaScript

    /// A Node.js program with the mssql package, over tedious.
    static func javascript(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        var config: [String] = ["  server: " + JavaScriptQueryCode.string(input.host) + ","]
        if let port = input.port { config.append("  port: \(port),") }
        if !input.database.isEmpty { config.append("  database: " + JavaScriptQueryCode.string(input.database) + ",") }
        var credential: String?
        var authentication = input.authentication
        if case .kerberos = authentication {
            fallback("tedious", signInWords(authentication), notes: &notes)
            authentication = .sqlLogin(user: "")
        }
        switch authentication {
        case .sqlLogin(let user):
            config.append("  user: " + (user.isEmpty ? "process.env." + SQLServerQueryCode.userVariable : JavaScriptQueryCode.string(user)) + ",")
            config.append("  password: process.env." + SQLServerQueryCode.passwordVariable + ",")
        case .windows(let user, let domain):
            config += [
                "  authentication: {",
                "    type: \"ntlm\",",
                "    options: {",
                "      domain: " + JavaScriptQueryCode.string(domain) + ",",
                "      userName: " + JavaScriptQueryCode.string(user) + ",",
                "      password: process.env." + SQLServerQueryCode.passwordVariable + ",",
                "    },",
                "  },",
            ]
        case .entraInteractive(let hint):
            credential = "new InteractiveBrowserCredential(" + (hint.map { "{ loginHint: " + JavaScriptQueryCode.string($0) + " }" } ?? "") + ")"
        case .entraDeviceCode:
            credential = "new DeviceCodeCredential()"
        case .entraServicePrincipal(let clientID, let tenantID):
            credential = "new ClientSecretCredential(" + JavaScriptQueryCode.string(tenantID) + ", " + JavaScriptQueryCode.string(clientID)
                + ", process.env." + SQLServerQueryCode.clientSecretVariable + ")"
        case .kerberos, .entraAccessToken:
            break
        }
        var options: [String] = []
        if input.port == nil, let instance = input.instance { options.append("    instanceName: " + JavaScriptQueryCode.string(instance) + ",") }
        switch input.encryption {
        case .optional: options.append("    encrypt: false,")
        case .mandatory: options.append("    encrypt: true,")
        case .strict: options.append("    encrypt: \"strict\",")
        }
        if input.encryption != .strict { options.append("    trustServerCertificate: \(input.trustServerCertificate),") }
        if input.readOnlyIntent { options.append("    readOnlyIntent: true,") }
        if input.multiSubnetFailover { options.append("    multiSubnetFailover: true,") }
        if input.hostNameInCertificate != nil {
            notes.add("tedious checks the server’s certificate against the server’s name, so the name the profile expects in the certificate isn’t set here.")
        }
        config += ["  options: {"] + options + ["  },"]
        var lines = ["const sql = require(\"mssql\");"]
        if let credential { lines.append("const { " + credential.dropFirst(4).prefix { $0 != "(" } + " } = require(\"@azure/identity\");") }
        lines += ["", "const query = " + javascriptQuery(input.sql) + ";", "", "const config = {"] + config + ["};", "", "async function main() {"]
        if let credential {
            lines.append("  const credential = " + credential + ";")
            lines.append("  const { token } = await credential.getToken(" + JavaScriptQueryCode.string(Input.entraScope) + ");")
        }
        if credential != nil || authentication == .entraAccessToken {
            let token = credential != nil ? "token" : "token: process.env." + SQLServerQueryCode.accessTokenVariable
            lines.append("  config.authentication = { type: \"azure-active-directory-access-token\", options: { \(token) } };")
        }
        lines += ["  const pool = await sql.connect(config);", "  try {"]
        if input.parameters.isEmpty {
            lines.append("    const result = await pool.request().query(query);")
        } else {
            lines.append("    const result = await pool")
            lines.append("      .request()")
            for parameter in input.parameters {
                let value = parameter.value.map(JavaScriptQueryCode.string) ?? "null"
                lines.append("      .input(" + JavaScriptQueryCode.string(String(parameter.name.dropFirst())) + ", sql.NVarChar(sql.MAX), " + value + ")")
            }
            lines.append("      .query(query);")
        }
        lines += [
            "    for (const rows of result.recordsets) {",
            "      for (const row of rows) {",
            "        console.log(row);",
            "      }",
            "    }",
            "    if (result.recordsets.length === 0) {",
            "      console.log(`rows affected: ${result.rowsAffected.join(\", \")}`);",
            "    }",
            "  } finally {",
            "    await pool.close();",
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

    /// A template literal for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func javascriptQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !ScalarText.contains("`", in: sql), !sql.utf8.contains("${".utf8), !ScalarText.contains("\\", in: sql), !needsEscape(sql) else {
            return JavaScriptQueryCode.string(sql)
        }
        return "`\n" + sql + "\n`"
    }

    // MARK: Java

    /// A JDBC program for the Microsoft JDBC Driver for SQL Server.
    static func java(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let (sql, order) = SQLServerQueryCodeSQL.rewritten(input.sql, parameters: input.parameterNames) { _ in "?" }
        var url = "jdbc:sqlserver://" + input.host
        if let port = input.port {
            url += ":\(port)"
        } else if let instance = input.instance {
            url += "\\" + instance
        }
        var properties: [String] = []
        func set(_ name: String, _ value: String) { properties.append("        properties.setProperty(\"\(name)\", " + value + ");") }
        func setEnvironment(_ name: String, _ variable: String) {
            properties += [
                "        String \(name)Value = System.getenv(\"\(variable)\");",
                "        if (\(name)Value != null) {",
                "            properties.setProperty(\"\(name)\", \(name)Value);",
                "        }",
            ]
        }
        if !input.database.isEmpty { set("databaseName", JavaQueryCode.string(input.database)) }
        var authentication = input.authentication
        if case .entraDeviceCode = authentication {
            notes.add("The JDBC driver signs in to Microsoft Entra ID in the browser rather than with a device code.")
            authentication = .entraInteractive(loginHint: nil)
        }
        switch authentication {
        case .sqlLogin(let user):
            set("user", JavaQueryCode.string(user))
            setEnvironment("password", SQLServerQueryCode.passwordVariable)
        case .windows(let user, let domain):
            set("integratedSecurity", "\"true\"")
            set("authenticationScheme", "\"NTLM\"")
            if !domain.isEmpty { set("domain", JavaQueryCode.string(domain)) }
            set("user", JavaQueryCode.string(user))
            setEnvironment("password", SQLServerQueryCode.passwordVariable)
        case .kerberos(let principal):
            set("integratedSecurity", "\"true\"")
            set("authenticationScheme", "\"JavaKerberos\"")
            if let principal { set("userName", JavaQueryCode.string(principal)) }
        case .entraInteractive(let hint):
            notes.add("Signing in to Microsoft Entra ID in the browser needs the msal4j library beside the driver.")
            set("authentication", "\"ActiveDirectoryInteractive\"")
            if let hint { set("user", JavaQueryCode.string(hint)) }
        case .entraServicePrincipal(let clientID, _):
            set("authentication", "\"ActiveDirectoryServicePrincipal\"")
            set("user", JavaQueryCode.string(clientID))
            setEnvironment("password", SQLServerQueryCode.clientSecretVariable)
        case .entraAccessToken:
            setEnvironment("accessToken", SQLServerQueryCode.accessTokenVariable)
        case .entraDeviceCode:
            break
        }
        set("encrypt", input.encryption == .strict ? "\"strict\"" : input.encryption == .mandatory ? "\"true\"" : "\"false\"")
        if input.encryption != .strict { set("trustServerCertificate", input.trustServerCertificate ? "\"true\"" : "\"false\"") }
        if let name = input.hostNameInCertificate { set("hostNameInCertificate", JavaQueryCode.string(name)) }
        if input.readOnlyIntent { set("applicationIntent", "\"ReadOnly\"") }
        if input.multiSubnetFailover { set("multiSubnetFailover", "\"true\"") }
        var lines = [
            "import java.sql.Connection;",
            "import java.sql.DriverManager;",
            "import java.sql.PreparedStatement;",
            "import java.sql.ResultSet;",
            "import java.sql.ResultSetMetaData;",
        ]
        if order.contains(where: { input.value(of: $0) == nil }) { lines.append("import java.sql.Types;") }
        lines += ["import java.util.LinkedHashMap;", "import java.util.Map;", "import java.util.Properties;", ""]
        lines += ["public class Query {", "    static final String QUERY = " + javaQuery(sql) + ";", ""]
        lines.append("    public static void main(String[] args) throws Exception {")
        lines.append("        String url = " + JavaQueryCode.string(url) + ";")
        lines.append("        Properties properties = new Properties();")
        lines += properties
        lines.append("        try (Connection connection = DriverManager.getConnection(url, properties);")
        lines.append("             PreparedStatement statement = connection.prepareStatement(QUERY)) {")
        for (position, name) in order.enumerated() {
            if let value = input.value(of: name) {
                lines.append("            statement.setString(\(position + 1), " + JavaQueryCode.string(value) + ");")
            } else {
                lines.append("            statement.setNull(\(position + 1), Types.NVARCHAR);")
            }
        }
        lines += [
            "            boolean isResultSet = statement.execute();",
            "            while (true) {",
            "                if (isResultSet) {",
            "                    try (ResultSet rows = statement.getResultSet()) {",
            "                        ResultSetMetaData columns = rows.getMetaData();",
            "                        while (rows.next()) {",
            "                            Map<String, Object> row = new LinkedHashMap<>();",
            "                            for (int i = 1; i <= columns.getColumnCount(); i++) {",
            "                                row.put(columns.getColumnLabel(i), rows.getObject(i));",
            "                            }",
            "                            System.out.println(row);",
            "                        }",
            "                    }",
            "                } else {",
            "                    int count = statement.getUpdateCount();",
            "                    if (count == -1) {",
            "                        break;",
            "                    }",
            "                    System.out.println(\"(\" + count + \" rows affected)\");",
            "                }",
            "                isResultSet = statement.getMoreResults();",
            "            }",
            "        }",
            "    }",
            "}",
        ]
        return lines
    }

    /// A text block for SQL of several lines, when nothing in it needs an escape and no line ends in a space (which a
    /// text block drops); a plain string otherwise.
    private static func javaQuery(_ sql: String) -> String {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard sql.contains("\n"), !sql.utf8.contains("\"\"\"".utf8), !ScalarText.contains("\\", in: sql),
              !lines.contains(where: { $0.unicodeScalars.last == " " || $0.unicodeScalars.last == "\t" }), !needsEscape(sql) else {
            return JavaQueryCode.string(sql)
        }
        let body = lines.map { $0.isEmpty ? "" : "            " + $0 }
        return "\"\"\"\n" + body.joined(separator: "\n") + "\n            \"\"\""
    }

    // MARK: C#

    /// A C# program (top-level statements) with Microsoft.Data.SqlClient.
    static func csharp(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        var builder = ["    DataSource = " + CSharpQueryCode.string(input.serverText) + ","]
        if !input.database.isEmpty { builder.append("    InitialCatalog = " + CSharpQueryCode.string(input.database) + ",") }
        let environment = "Environment.GetEnvironmentVariable(\""
        var accessToken = false
        switch input.authentication {
        case .sqlLogin(let user):
            builder.append("    UserID = " + CSharpQueryCode.string(user) + ",")
            builder.append("    Password = " + environment + SQLServerQueryCode.passwordVariable + "\") ?? \"\",")
        case .windows(let user, let domain):
            let account = domain.isEmpty ? user : domain + "\\" + user
            notes.add("Microsoft.Data.SqlClient signs in to Windows accounts on macOS and Linux with Kerberos rather than NTLM, so this program uses a "
                + "Kerberos ticket for \(account).")
            builder.append("    IntegratedSecurity = true,")
        case .kerberos:
            builder.append("    IntegratedSecurity = true,")
        case .entraInteractive(let hint):
            builder.append("    Authentication = SqlAuthenticationMethod.ActiveDirectoryInteractive,")
            if let hint { builder.append("    UserID = " + CSharpQueryCode.string(hint) + ",") }
        case .entraDeviceCode:
            builder.append("    Authentication = SqlAuthenticationMethod.ActiveDirectoryDeviceCodeFlow,")
        case .entraServicePrincipal(let clientID, _):
            builder.append("    Authentication = SqlAuthenticationMethod.ActiveDirectoryServicePrincipal,")
            builder.append("    UserID = " + CSharpQueryCode.string(clientID) + ",")
            builder.append("    Password = " + environment + SQLServerQueryCode.clientSecretVariable + "\") ?? \"\",")
        case .entraAccessToken:
            accessToken = true
        }
        let encrypt = switch input.encryption {
        case .optional: "Optional"
        case .mandatory: "Mandatory"
        case .strict: "Strict"
        }
        builder.append("    Encrypt = SqlConnectionEncryptOption." + encrypt + ",")
        if input.encryption != .strict { builder.append("    TrustServerCertificate = \(input.trustServerCertificate),") }
        if let name = input.hostNameInCertificate { builder.append("    HostNameInCertificate = " + CSharpQueryCode.string(name) + ",") }
        if input.readOnlyIntent { builder.append("    ApplicationIntent = ApplicationIntent.ReadOnly,") }
        if input.multiSubnetFailover { builder.append("    MultiSubnetFailover = true,") }
        var lines = ["using System;", "using System.Collections.Generic;"]
        if !input.parameters.isEmpty { lines.append("using System.Data;") }
        lines += ["using Microsoft.Data.SqlClient;", "", "const string query = " + csharpQuery(input.sql) + ";", ""]
        lines += ["var builder = new SqlConnectionStringBuilder", "{"] + builder + ["};", ""]
        lines.append("await using var connection = new SqlConnection(builder.ConnectionString);")
        if accessToken { lines.append("connection.AccessToken = " + environment + SQLServerQueryCode.accessTokenVariable + "\");") }
        lines += ["await connection.OpenAsync();", "", "await using var command = new SqlCommand(query, connection);"]
        if !input.parameters.isEmpty {
            lines.append("// Parameters are sent as Unicode text, which SQL Server converts to the type each use needs.")
            for parameter in input.parameters {
                let value = parameter.value.map(CSharpQueryCode.string) ?? "DBNull.Value"
                lines.append("command.Parameters.Add(new SqlParameter(" + CSharpQueryCode.string(parameter.name) + ", SqlDbType.NVarChar, -1) { Value = " + value + " });")
            }
        }
        lines += [
            "",
            "await using var reader = await command.ExecuteReaderAsync();",
            "do",
            "{",
            "    while (await reader.ReadAsync())",
            "    {",
            "        var fields = new List<string>();",
            "        for (var i = 0; i < reader.FieldCount; i++)",
            "        {",
            "            fields.Add($\"{reader.GetName(i)}: {(reader.IsDBNull(i) ? \"NULL\" : reader.GetValue(i))}\");",
            "        }",
            "        Console.WriteLine(string.Join(\", \", fields));",
            "    }",
            "} while (await reader.NextResultAsync());",
            "if (reader.RecordsAffected >= 0)",
            "{",
            "    Console.WriteLine($\"{reader.RecordsAffected} rows affected\");",
            "}",
        ]
        return lines
    }

    /// A verbatim string for SQL of several lines (its quotes doubled), when it holds no character that needs an escape;
    /// a plain string otherwise.
    private static func csharpQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !needsEscape(sql) else { return CSharpQueryCode.string(sql) }
        return "@\"\n" + ScalarText.doubling("\"", in: sql) + "\n\""
    }

    // MARK: Go

    /// A Go program with go-mssqldb through database/sql.
    static func go(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        var authentication = input.authentication
        if case .kerberos = authentication {
            fallback("go-mssqldb", signInWords(authentication) + " without extra setup", notes: &notes)
            authentication = .sqlLogin(user: "")
        }
        var settings: [String] = []
        func set(_ name: String, _ value: String) { settings.append("\tsettings.Set(" + GoQueryCode.string(name) + ", " + value + ")") }
        if !input.database.isEmpty { set("database", GoQueryCode.string(input.database)) }
        var user: String?
        var driver = "\"sqlserver\""
        var tokenConnector = false
        let password = "os.Getenv(\"" + SQLServerQueryCode.passwordVariable + "\")"
        switch authentication {
        case .sqlLogin(let name):
            user = "url.UserPassword(" + (name.isEmpty ? "os.Getenv(\"" + SQLServerQueryCode.userVariable + "\")" : GoQueryCode.string(name)) + ", " + password + ")"
        case .windows(let name, let domain):
            // A user written DOMAIN\name signs in with NTLM.
            user = "url.UserPassword(" + GoQueryCode.string(domain.isEmpty ? name : domain + "\\" + name) + ", " + password + ")"
        case .entraInteractive(let hint):
            driver = "azuread.DriverName"
            set("fedauth", "\"ActiveDirectoryInteractive\"")
            if let hint { user = "url.User(" + GoQueryCode.string(hint) + ")" }
        case .entraDeviceCode:
            driver = "azuread.DriverName"
            set("fedauth", "\"ActiveDirectoryDeviceCode\"")
        case .entraServicePrincipal(let clientID, let tenantID):
            driver = "azuread.DriverName"
            set("fedauth", "\"ActiveDirectoryServicePrincipal\"")
            user = "url.UserPassword(" + GoQueryCode.string(clientID + "@" + tenantID) + ", os.Getenv(\"" + SQLServerQueryCode.clientSecretVariable + "\"))"
        case .entraAccessToken:
            tokenConnector = true
        case .kerberos:
            break
        }
        set("encrypt", input.encryption == .strict ? "\"strict\"" : input.encryption == .mandatory ? "\"true\"" : "\"false\"")
        if input.encryption != .strict { set("TrustServerCertificate", input.trustServerCertificate ? "\"true\"" : "\"false\"") }
        if let name = input.hostNameInCertificate { set("hostNameInCertificate", GoQueryCode.string(name)) }
        if input.readOnlyIntent { set("ApplicationIntent", "\"ReadOnly\"") }
        if input.multiSubnetFailover { set("MultiSubnetFailover", "\"true\"") }
        let address = input.host.contains(":") ? "[" + input.host + "]" : input.host
        var lines = ["package main", "", "import (", "\t\"database/sql\"", "\t\"fmt\"", "\t\"net/url\"", "\t\"os\"", ""]
        // In the order gofmt sorts them, by path.
        lines.append(tokenConnector ? "\tmssql \"github.com/microsoft/go-mssqldb\"" : "\t_ \"github.com/microsoft/go-mssqldb\"")
        if driver == "azuread.DriverName" { lines.append("\t\"github.com/microsoft/go-mssqldb/azuread\"") }
        lines += [")", "", "const query = " + goQuery(input.sql), "", "func main() {", "\tsettings := url.Values{}"]
        lines += settings
        lines.append("\taddress := &url.URL{")
        lines.append("\t\tScheme:   \"sqlserver\",")
        if let user { lines.append("\t\tUser:     " + user + ",") }
        lines.append("\t\tHost:     " + GoQueryCode.string(address + (input.port.map { ":\($0)" } ?? "")) + ",")
        if input.port == nil, let instance = input.instance { lines.append("\t\tPath:     " + GoQueryCode.string(instance) + ",") }
        lines.append("\t\tRawQuery: settings.Encode(),")
        lines.append("\t}")
        if tokenConnector {
            lines += [
                "\tconnector, err := mssql.NewAccessTokenConnector(address.String(), func() (string, error) {",
                "\t\treturn os.Getenv(\"" + SQLServerQueryCode.accessTokenVariable + "\"), nil",
                "\t})",
                "\tcheck(err)",
                "\tdb := sql.OpenDB(connector)",
            ]
        } else {
            lines += ["\tdb, err := sql.Open(" + driver + ", address.String())", "\tcheck(err)"]
        }
        lines.append("\tdefer db.Close()")
        lines.append("")
        let arguments = input.parameters.map { "sql.Named(" + GoQueryCode.string(String($0.name.dropFirst())) + ", " + ($0.value.map(GoQueryCode.string) ?? "nil") + ")" }
        if !arguments.isEmpty { lines.append("\t// Parameters are sent as Unicode text, which SQL Server converts to the type each use needs.") }
        guard SQLServerQueryCodeSQL.returnsRows(input.sql) else {
            lines += [
                "\tresult, err := db.Exec(" + (["query"] + arguments).joined(separator: ", ") + ")",
                "\tcheck(err)",
                "\tcount, err := result.RowsAffected()",
                "\tcheck(err)",
                "\tfmt.Printf(\"(%d rows affected)\\n\", count)",
                "}",
            ] + goCheck
            return lines
        }
        lines.append("\trows, err := db.Query(" + (["query"] + arguments).joined(separator: ", ") + ")")
        lines += [
            "\tcheck(err)",
            "\tdefer rows.Close()",
            "\tfor {",
            "\t\tcolumns, err := rows.Columns()",
            "\t\tcheck(err)",
            "\t\tvalues := make([]any, len(columns))",
            "\t\tpointers := make([]any, len(columns))",
            "\t\tfor i := range values {",
            "\t\t\tpointers[i] = &values[i]",
            "\t\t}",
            "\t\tfor rows.Next() {",
            "\t\t\tcheck(rows.Scan(pointers...))",
            "\t\t\tfor i, value := range values {",
            "\t\t\t\t// Decimals and money come back as their text’s bytes.",
            "\t\t\t\tif text, ok := value.([]byte); ok {",
            "\t\t\t\t\tvalue = string(text)",
            "\t\t\t\t}",
            "\t\t\t\tif i > 0 {",
            "\t\t\t\t\tfmt.Print(\", \")",
            "\t\t\t\t}",
            "\t\t\t\tfmt.Printf(\"%s: %v\", columns[i], value)",
            "\t\t\t}",
            "\t\t\tfmt.Println()",
            "\t\t}",
            "\t\tif !rows.NextResultSet() {",
            "\t\t\tbreak",
            "\t\t}",
            "\t}",
            "\tcheck(rows.Err())",
            "}",
        ] + goCheck
        return lines
    }

    /// The Go program’s error check, after its main function.
    private static let goCheck = ["", "func check(err error) {", "\tif err != nil {", "\t\tfmt.Fprintln(os.Stderr, err)", "\t\tos.Exit(1)", "\t}", "}"]

    /// A raw string for SQL of several lines, when it has no backquote or carriage return (a raw string drops those); an
    /// interpreted string otherwise.
    private static func goQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !ScalarText.contains("`", in: sql), !sql.contains("\r"), !needsEscape(sql) else { return GoQueryCode.string(sql) }
        return "`\n" + sql + "\n`"
    }

    // MARK: Ruby

    /// A Ruby program with TinyTDS.
    static func ruby(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        var authentication = input.authentication
        switch authentication {
        case .sqlLogin, .windows: break
        default:
            fallback("TinyTDS", signInWords(authentication), notes: &notes)
            authentication = .sqlLogin(user: "")
        }
        if input.encryption == .strict {
            notes.add("TinyTDS speaks TDS 7.4, which can’t use strict encryption: the server must also take connections encrypted the usual way.")
        }
        notes.add("TinyTDS encrypts the connection as FreeTDS’s settings say (encryption = require in freetds.conf).")
        var settings: [String] = []
        if input.port == nil, let instance = input.instance {
            settings.append("  dataserver: " + RubyQueryCode.string(input.host + "\\" + instance))
        } else {
            settings.append("  host: " + RubyQueryCode.string(input.host))
            settings.append("  port: \(input.connectPort ?? SQLServerProfile.defaultPort)")
        }
        if !input.database.isEmpty { settings.append("  database: " + RubyQueryCode.string(input.database)) }
        switch authentication {
        case .sqlLogin(let user):
            settings.append("  username: " + (user.isEmpty ? "ENV[\"" + SQLServerQueryCode.userVariable + "\"]" : RubyQueryCode.string(user)))
        case .windows(let user, let domain):
            // FreeTDS signs in with NTLM when the user is written DOMAIN\name.
            settings.append("  username: " + RubyQueryCode.string(domain.isEmpty ? user : domain + "\\" + user))
        default:
            break
        }
        settings.append("  password: ENV[\"" + SQLServerQueryCode.passwordVariable + "\"]")
        if input.isAzureSQLDatabase { settings.append("  azure: true") }
        var lines = ["require \"tiny_tds\"", ""] + rubyQuery(input.sql)
        if !input.parameters.isEmpty {
            let pairs = input.parameters.map { RubyQueryCode.string($0.name) + " => " + ($0.value.map(RubyQueryCode.string) ?? "nil") }
            lines += ["", "PARAMETERS = { " + pairs.joined(separator: ", ") + " }.freeze"]
        }
        lines += ["", "client = TinyTds::Client.new(", settings.map { $0 }.joined(separator: ",\n") + ",", ")", "begin"]
        if input.parameters.isEmpty {
            lines.append("  result = client.execute(QUERY)")
        } else {
            lines += [
                "  # TinyTDS sends SQL as it is, so the parameters go through sp_executesql, each as Unicode text.",
                "  declarations = PARAMETERS.keys.map { |name| \"#{name} nvarchar(max)\" }.join(\", \")",
                "  values = PARAMETERS.map { |name, value| value.nil? ? \"#{name} = NULL\" : \"#{name} = N'#{client.escape(value)}'\" }.join(\", \")",
                "  result = client.execute(\"EXEC sp_executesql N'#{client.escape(QUERY)}', N'#{declarations}', #{values}\")",
            ]
        }
        lines += [
            "  result.each do |row|",
            "    p row",
            "  end",
            "  puts \"(#{result.affected_rows} rows affected)\" if result.fields.empty?",
            "ensure",
            "  client.close",
            "end",
        ]
        return lines
    }

    /// `QUERY = …`: a heredoc that reads its text as written for SQL of several lines, when no line of it would end the
    /// heredoc; a string otherwise.
    private static func rubyQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "SQL" }), !sql.contains("\r"), !needsEscape(sql) else {
            return ["QUERY = " + RubyQueryCode.string(sql)]
        }
        return ["QUERY = <<~'SQL'"] + lines.map { $0.isEmpty ? "" : "  " + $0 } + ["SQL"]
    }

    // MARK: PHP

    /// A PHP program with PDO and the sqlsrv driver.
    static func php(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let (sql, order) = SQLServerQueryCodeSQL.rewritten(input.sql, parameters: input.parameterNames) { _ in "?" }
        var authentication = input.authentication
        switch authentication {
        case .sqlLogin, .kerberos, .entraServicePrincipal: break
        default:
            fallback("PDO_SQLSRV", signInWords(authentication), notes: &notes)
            authentication = .sqlLogin(user: "")
        }
        var dsn = ["Server=" + dsnValue(input.serverText)]
        if !input.database.isEmpty { dsn.append("Database=" + dsnValue(input.database)) }
        dsn.append("Encrypt=" + (input.encryption == .strict ? "strict" : input.encryption == .mandatory ? "yes" : "no"))
        if input.encryption != .strict { dsn.append("TrustServerCertificate=" + (input.trustServerCertificate ? "yes" : "no")) }
        if let name = input.hostNameInCertificate { dsn.append("HostNameInCertificate=" + dsnValue(name)) }
        if input.readOnlyIntent { dsn.append("ApplicationIntent=ReadOnly") }
        if input.multiSubnetFailover { dsn.append("MultiSubnetFailover=yes") }
        let user: String
        let password: String
        switch authentication {
        case .sqlLogin(let name):
            user = name.isEmpty ? "getenv('" + SQLServerQueryCode.userVariable + "') ?: null" : PHPQueryCode.string(name)
            password = "getenv('" + SQLServerQueryCode.passwordVariable + "') ?: null"
        case .entraServicePrincipal(let clientID, _):
            dsn.append("Authentication=ActiveDirectoryServicePrincipal")
            user = PHPQueryCode.string(clientID)
            password = "getenv('" + SQLServerQueryCode.clientSecretVariable + "') ?: null"
        default:
            // Without a user and password, the driver signs in with the Kerberos ticket.
            user = "null"
            password = "null"
        }
        var lines = phpQuery(sql)
        lines.append("")
        lines.append("$dsn = " + PHPQueryCode.string("sqlsrv:" + dsn.joined(separator: ";")) + ";")
        lines.append("$pdo = new PDO($dsn, " + user + ", " + password + ", [")
        lines.append("    PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,")
        lines.append("]);")
        lines.append("")
        lines.append("$statement = $pdo->prepare($query);")
        if !order.isEmpty { lines.append("// Parameters are sent as Unicode text, which SQL Server converts to the type each use needs.") }
        lines.append("$statement->execute([" + order.map { input.value(of: $0).map(PHPQueryCode.string) ?? "null" }.joined(separator: ", ") + "]);")
        lines += [
            "do {",
            "    if ($statement->columnCount() > 0) {",
            "        while ($row = $statement->fetch(PDO::FETCH_ASSOC)) {",
            "            print_r($row);",
            "        }",
            "    } else {",
            "        echo $statement->rowCount(), \" rows affected\\n\";",
            "    }",
            "} while ($statement->nextRowset());",
        ]
        return lines
    }

    /// A DSN value, in braces when a character in it would end or break the setting.
    private static func dsnValue(_ value: String) -> String {
        guard value.unicodeScalars.contains(where: { ";{}=".unicodeScalars.contains($0) }) || value != value.trimmingCharacters(in: .whitespaces) else { return value }
        return "{" + ScalarText.doubling("}", in: value) + "}"
    }

    /// `$query = …`: a nowdoc, which reads its text as written, for SQL of several lines when no line of it would end
    /// the nowdoc; a string otherwise.
    private static func phpQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("SQL") }), !ScalarText.contains("\r", in: sql) else {
            return ["$query = " + PHPQueryCode.string(sql) + ";"]
        }
        return ["$query = <<<'SQL'"] + lines.map(String.init) + ["SQL;"]
    }

    // MARK: Rust

    /// A Rust program with Tiberius on tokio.
    static func rust(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        // Tiberius numbers its parameters @P1, @P2…; a NULL is written in their place, as there’s no value to bind.
        var numbers: [String: Int] = [:]
        var bound: [String] = []
        for parameter in input.parameters where parameter.value != nil {
            bound.append(parameter.value ?? "")
            numbers[parameter.name] = bound.count
        }
        let (sql, _) = SQLServerQueryCodeSQL.rewritten(input.sql, parameters: input.parameterNames) { name in numbers[name].map { "@P\($0)" } ?? "NULL" }
        var authentication = input.authentication
        if case .windows = authentication {
            fallback("Tiberius", signInWords(authentication), notes: &notes)
            authentication = .sqlLogin(user: "")
        }
        var features: [String] = []
        var secrets: [String] = []
        func secret(_ name: String, _ variable: String) { secrets.append("    let \(name) = std::env::var(\"\(variable)\").unwrap_or_default();") }
        let auth: String
        switch authentication {
        case .sqlLogin(let user):
            if user.isEmpty { secret("user", SQLServerQueryCode.userVariable) }
            secret("password", SQLServerQueryCode.passwordVariable)
            auth = "AuthMethod::sql_server(" + (user.isEmpty ? "user" : rustString(user)) + ", password)"
        case .kerberos:
            features.append("integrated-auth-gssapi")
            auth = "AuthMethod::Integrated"
        case .entraAccessToken:
            secret("token", SQLServerQueryCode.accessTokenVariable)
            auth = "AuthMethod::aad_token(token)"
        default:
            notes.add("Tiberius signs in to Microsoft Entra ID with an access token: set \(SQLServerQueryCode.accessTokenVariable) to one for "
                + "https://database.windows.net/.")
            secret("token", SQLServerQueryCode.accessTokenVariable)
            auth = "AuthMethod::aad_token(token)"
        }
        if input.encryption == .strict {
            notes.add("Tiberius can’t use strict encryption (TDS 8.0), so this program asks for encryption the usual way, which the server must also take.")
        }
        let named = input.port == nil && input.instance != nil
        if named { features.append("sql-browser-tokio") }
        let rows = SQLServerQueryCodeSQL.returnsRows(input.sql)
        var lines = ["// Cargo.toml: tokio (with the \"macros\", \"net\" and \"rt-multi-thread\" features), tokio-util (with \"compat\"), tiberius"
            + (features.isEmpty ? "" : " (with " + features.map { "\"\($0)\"" }.joined(separator: " and ") + ")") + "."]
        lines.append(named ? "use tiberius::{AuthMethod, Client, Config, EncryptionLevel, SqlBrowser};" : "use tiberius::{AuthMethod, Client, Config, EncryptionLevel};")
        lines += ["use tokio::net::TcpStream;", "use tokio_util::compat::TokioAsyncWriteCompatExt;", ""]
        lines.append("const QUERY: &str = " + rustRaw(sql) + ";")
        lines += ["", "#[tokio::main]", "async fn main() -> Result<(), Box<dyn std::error::Error>> {", "    let mut config = Config::new();"]
        lines.append("    config.host(" + rustString(input.host) + ");")
        if let port = input.port {
            lines.append("    config.port(\(port));")
        } else if let instance = input.instance {
            lines.append("    config.instance_name(" + rustString(instance) + ");")
        }
        if !input.database.isEmpty { lines.append("    config.database(" + rustString(input.database) + ");") }
        lines += secrets
        lines.append("    config.authentication(" + auth + ");")
        lines.append("    config.encryption(EncryptionLevel::" + (input.encryption == .optional ? "On" : "Required") + ");")
        if input.trustServerCertificate { lines.append("    config.trust_cert();") }
        if input.readOnlyIntent { lines.append("    config.readonly(true);") }
        lines.append(named ? "    let tcp = TcpStream::connect_named(&config).await?;" : "    let tcp = TcpStream::connect(config.get_addr()).await?;")
        lines += ["    tcp.set_nodelay(true)?;", "    let mut client = Client::connect(config, tcp.compat_write()).await?;", ""]
        let parameters = bound.isEmpty ? "&[]" : "&[" + bound.map { "&" + rustString($0) }.joined(separator: ", ") + "]"
        if !bound.isEmpty { lines.append("    // Parameters are sent as Unicode text, which SQL Server converts to the type each use needs.") }
        if rows {
            lines += [
                "    let results = client.query(QUERY, " + parameters + ").await?.into_results().await?;",
                "    for rows in results {",
                "        for row in rows {",
                "            let names: Vec<String> = row",
                "                .columns()",
                "                .iter()",
                "                .map(|column| column.name().to_string())",
                "                .collect();",
                "            let values: Vec<String> = names",
                "                .iter()",
                "                .zip(row.into_iter())",
                "                .map(|(name, value)| format!(\"{name}: {value:?}\"))",
                "                .collect();",
                "            println!(\"{}\", values.join(\", \"));",
                "        }",
                "    }",
            ]
        } else {
            lines += [
                "    let result = client.execute(QUERY, " + parameters + ").await?;",
                "    println!(\"rows affected: {:?}\", result.rows_affected());",
            ]
        }
        lines += ["    Ok(())", "}"]
        return lines
    }

    /// A raw string, with enough `#`s that nothing in it ends it early.
    private static func rustRaw(_ text: String) -> String {
        guard !needsEscape(text) else { return rustString(text) }
        var hashes = "#"
        while text.utf8.contains(("\"" + hashes).utf8) { hashes += "#" }
        return "r" + hashes + "\"" + text + "\"" + hashes
    }

    /// A string literal: quotes and backslashes escaped, invisible characters as `\u{…}`.
    static func rustString(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if QueryCodeText.needsEscape(scalar) {
                    result += "\\u{" + String(scalar.value, radix: 16) + "}"
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    // MARK: Text

    /// Whether text holds a character a literal must escape, other than line breaks and tabs.
    private static func needsEscape(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }
    }
}

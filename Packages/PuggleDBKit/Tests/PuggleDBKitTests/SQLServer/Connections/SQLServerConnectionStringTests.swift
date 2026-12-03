import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server connection strings: `key=value` settings, the brace-quoted kind with a driver, JDBC strings, and the
/// `sqlserver://` and `mssql://` URLs, read into profiles; and the canonical string written back.
@Suite("SQL Server connection strings", .timeLimit(.minutes(1)))
struct SQLServerConnectionStringTests {
    private func parse(_ text: String) throws -> (profile: SQLServerProfile, password: String?) {
        try SQLServerConnectionString.parse(text)
    }

    @Test("key=value settings read with their synonyms in any case, quotes and spaces, and a later setting wins: catches a quoted semicolon that cuts the password")
    func keyValue() throws {
        let (profile, password) = try parse(#" Data Source = tcp:db.example.com,1500 ; Initial Catalog=shop;User ID=report;Password="a;b'c""d";Encrypt=Strict;app=Reports;"#
            + "HostNameInCertificate=*.example.com;Connect Timeout=30;Command Timeout=60;Packet Size=8000;MultiSubnetFailover=yes;ApplicationIntent=ReadOnly;"
            + "Failover Partner=mirror;Workstation ID=MAC;Database=sales")
        #expect(profile.host == "db.example.com" && profile.port == 1500 && profile.instanceName == nil && profile.database == "sales")
        #expect(profile.authentication == .sqlLogin(user: "report") && password == "a;b'c\"d")
        #expect(profile.encryption == .strict && profile.applicationName == "Reports" && profile.hostNameInCertificate == "*.example.com")
        #expect(profile.connectTimeoutSeconds == 30 && profile.commandTimeoutSeconds == 60 && profile.packetSize == 8_000)
        #expect(profile.multiSubnetFailover && profile.applicationIntent == .readOnly && profile.failoverPartner == "mirror")
        #expect(profile.extraParameters == ["Workstation ID": "MAC"] && profile.kind == .sqlServer)
        let single = try parse("Server=db;UID=sa;PWD='say \"hi\"';Encrypt=false;TrustServerCertificate=True")
        #expect(single.password == "say \"hi\"" && single.profile.encryption == .optional && single.profile.trustServerCertificate)
    }

    @Test("Servers read as SQL Server writes them: an instance, a port, (local), an IPv6 address, and an Azure host marks the connection Azure SQL Database: catches a named instance read as a host")
    func servers() throws {
        let instance = try parse("Server=DBHOST\\SQLEXPRESS;Database=x").profile
        #expect(instance.host == "DBHOST" && instance.instanceName == "SQLEXPRESS" && instance.port == nil)
        let both = try parse("Server=DBHOST\\SQLEXPRESS,1450").profile
        #expect(both.host == "DBHOST" && both.instanceName == "SQLEXPRESS" && both.port == 1450)
        #expect(try parse("Server=(local)").profile.host == "localhost")
        #expect(try parse("Server=.").profile.host == "localhost")
        let ipv6 = try parse("Server=2001:db8::1,1433").profile
        #expect(ipv6.host == "2001:db8::1" && ipv6.port == 1433)
        let azure = try parse("Server=tcp:shop.database.windows.net,1433;Authentication=Active Directory Interactive;User ID=pug@example.com").profile
        #expect(azure.kind == .azureSQL && azure.authentication == .entraInteractive(loginHint: "pug@example.com"))
    }

    @Test("Sign-ins read from Authentication, integrated security and a DOMAIN\\user name; ones a Mac can’t do are refused with why: catches a managed identity silently signing in as a SQL login")
    func signIns() throws {
        #expect(try parse("Server=db;Integrated Security=SSPI").profile.authentication == .kerberos(principal: nil))
        #expect(try parse("Server=db;Trusted_Connection=yes;User ID=pug@CORP.EXAMPLE").profile.authentication == .kerberos(principal: "pug@CORP.EXAMPLE"))
        #expect(try parse("Server=db;Integrated Security=true;User ID=CORP\\pug").profile.authentication == .windows(user: "pug", domain: "CORP"))
        #expect(try parse("Server=db;Authentication=ActiveDirectoryDeviceCodeFlow").profile.authentication == .entraDeviceCode)
        let principal = try parse("Server=db;Authentication=ActiveDirectoryServicePrincipal;User ID=app-id;Password=secret;Tenant ID=tenant-id")
        #expect(principal.profile.authentication == .entraServicePrincipal(clientID: "app-id", tenantID: "tenant-id") && principal.password == "secret")
        #expect(principal.profile.extraParameters.isEmpty)
        #expect(throws: ConnectionStringError.self) { try parse("Server=db;Authentication=Active Directory Managed Identity") }
        #expect(throws: ConnectionStringError.self) { try parse("Server=db;Authentication=ActiveDirectoryPassword") }
        #expect(throws: ConnectionStringError.self) { try parse("Server=db;Authentication=Magic") }
    }

    @Test("ODBC strings take braced values with doubled closing braces, the first setting of a keyword winning, and ignore the driver: catches a braced semicolon read as the end")
    func odbc() throws {
        let (profile, password) = try parse("Driver={ODBC Driver 18 for SQL Server};Server=tcp:db,1433;Database=shop;UID=sa;PWD={p;w}}d};Encrypt=yes;Database=other")
        #expect(profile.host == "db" && profile.port == 1433 && profile.database == "shop" && password == "p;w}d")
        #expect(profile.encryption == .mandatory && profile.extraParameters.isEmpty)
        #expect(throws: ConnectionStringError.self) { try parse("Driver={ODBC Driver 18;Server=db") }
    }

    @Test("JDBC strings read their server part, braced properties and Kerberos or NTLM schemes: catches an instance and port in the server part read as a host")
    func jdbc() throws {
        let (profile, password) = try parse("jdbc:sqlserver://db.example.com\\PROD:1500;databaseName=shop;user=report;password={pa;ss}}};encrypt=true;trustServerCertificate=true;loginTimeout=20")
        #expect(profile.host == "db.example.com" && profile.instanceName == "PROD" && profile.port == 1500 && profile.database == "shop")
        #expect(profile.authentication == .sqlLogin(user: "report") && password == "pa;ss}" && profile.trustServerCertificate && profile.connectTimeoutSeconds == 20)
        let ntlm = try parse("jdbc:sqlserver://db;integratedSecurity=true;authenticationScheme=NTLM;domain=CORP;user=pug").profile
        #expect(ntlm.authentication == .windows(user: "pug", domain: "CORP"))
        let kerberos = try parse("jdbc:sqlserver://db;integratedSecurity=true;authenticationScheme=JavaKerberos").profile
        #expect(kerberos.authentication == .kerberos(principal: nil))
        let prisma = try parse("sqlserver://db.example.com:1433;database=shop;user=sa;password={Pass:Word;};encrypt=true")
        #expect(prisma.profile.host == "db.example.com" && prisma.profile.port == 1433 && prisma.profile.database == "shop" && prisma.password == "Pass:Word;")
    }

    @Test("URLs read their user and password percent-decoded, the instance from a sqlserver:// path and [instance/]database from an mssql:// one, and options from the query: catches a database read as an instance")
    func urls() throws {
        let go = try parse("sqlserver://report:p%40ss%3Bword@db.example.com:1500/PROD?database=shop&encrypt=disable&app+name=Reports")
        #expect(go.profile.host == "db.example.com" && go.profile.port == 1500 && go.profile.instanceName == "PROD" && go.profile.database == "shop")
        #expect(go.password == "p@ss;word" && go.profile.authentication == .sqlLogin(user: "report") && go.profile.applicationName == "Reports")
        let node = try parse("mssql://sa:pw@db:1433/INST/shop?encrypt=true")
        #expect(node.profile.instanceName == "INST" && node.profile.database == "shop" && node.profile.encryption == .mandatory)
        #expect(try parse("mssql://sa@db/shop").profile.database == "shop")
        #expect(try parse("sqlserver://[::1]:1433").profile.host == "::1")
        #expect(throws: ConnectionStringError.self) { try parse("sqlserver://sa:p%ZZ@db") }
    }

    @Test("Things a Mac can’t do and values a setting doesn’t take are refused with a sentence that never quotes the password: catches a password shown in an error")
    func refusals() throws {
        let cases = [
            "Server=np:\\\\db\\pipe\\sql\\query", "Server=(localdb)\\MSSQLLocalDB", "Server=db;AttachDbFilename=|DataDirectory|\\x.mdf", "Server=db;User Instance=true",
            "Server=db;Encrypt=sometimes", "Server=db,99999", "Server=db;Password=\"secret", "", "just text",
        ]
        for text in cases {
            do {
                _ = try parse(text)
                Issue.record("“\(text)” parsed.")
            } catch let error as ConnectionStringError {
                #expect(error.errorDescription?.contains("secret") == false, "\(text)")
            }
        }
    }

    @Test("Strings are recognized by their form, settings that name a server or a driver: catches any text with an equals sign taken for a connection string")
    func recognizing() {
        #expect(SQLServerConnectionString.looksLikeConnectionString("Server=db;Database=shop"))
        #expect(SQLServerConnectionString.looksLikeConnectionString("Data Source=db"))
        #expect(SQLServerConnectionString.looksLikeConnectionString("Driver={ODBC Driver 18 for SQL Server};Server=db"))
        #expect(SQLServerConnectionString.looksLikeConnectionString("jdbc:sqlserver://db;databaseName=x"))
        #expect(SQLServerConnectionString.looksLikeConnectionString("mssql://db/shop"))
        #expect(!SQLServerConnectionString.looksLikeConnectionString("SELECT a = 1"))
        #expect(!SQLServerConnectionString.looksLikeConnectionString("host=db dbname=shop"))
    }

    @Test("A profile writes the canonical key=value string, quoting only where needed and leaving out the password unless given, and reads back as itself: catches a written string another tool can’t read")
    func formatting() throws {
        var profile = SQLServerProfile(host: "db.example.com", port: 1433, database: "Sales", authentication: .sqlLogin(user: "report"))
        profile.applicationName = "My App"
        profile.trustServerCertificate = true
        profile.extraParameters = ["Workstation ID": "MAC"]
        let text = SQLServerConnectionString.format(profile)
        #expect(text == "Server=tcp:db.example.com,1433;Database=Sales;User ID=report;Encrypt=Mandatory;TrustServerCertificate=True;Application Name=My App;Workstation ID=MAC")
        let withPassword = SQLServerConnectionString.format(profile, password: "a;b'c\"d")
        #expect(withPassword.contains(#"Password="a;b'c""d""#))
        let read = try parse(withPassword)
        #expect(read.password == "a;b'c\"d" && read.profile.host == profile.host && read.profile.port == 1433 && read.profile.database == "Sales")
        #expect(read.profile.applicationName == "My App" && read.profile.trustServerCertificate && read.profile.extraParameters == ["Workstation ID": "MAC"])
        let instance = SQLServerProfile(host: "db", instanceName: "SQLEXPRESS", encryption: .strict)
        #expect(SQLServerConnectionString.format(instance) == "Server=db\\SQLEXPRESS;Encrypt=Strict")
        let entra = SQLServerProfile(host: "x.database.windows.net", authentication: .entraServicePrincipal(clientID: "app", tenantID: "tenant"))
        let entraRead = try parse(SQLServerConnectionString.format(entra)).profile
        #expect(entraRead.authentication == .entraServicePrincipal(clientID: "app", tenantID: "tenant") && entraRead.kind == .azureSQL)
    }

    @Test("Windows and Kerberos sign-ins write strings that read back as the same sign-in, NTLM without a domain included: catches NTLM read back as Kerberos")
    func integratedRoundTrips() throws {
        let sign: [SQLServerAuthentication] = [
            .windows(user: "pug", domain: ""), .windows(user: "pug@corp.example", domain: ""), .windows(user: "", domain: ""),
            .windows(user: "pug", domain: "CORP"), .kerberos(principal: nil), .kerberos(principal: "pug@CORP.EXAMPLE"),
        ]
        for authentication in sign {
            let text = SQLServerConnectionString.format(SQLServerProfile(host: "db", authentication: authentication))
            #expect(try parse(text).profile.authentication == authentication, "\(text)")
        }
        let ntlm = SQLServerConnectionString.format(SQLServerProfile(host: "db", authentication: .windows(user: "pug", domain: "")))
        #expect(ntlm == "Server=db;Integrated Security=True;AuthenticationScheme=NTLM;User ID=pug;Encrypt=Mandatory")
        let domain = SQLServerConnectionString.format(SQLServerProfile(host: "db", authentication: .windows(user: "pug", domain: "CORP")))
        #expect(domain == "Server=db;Integrated Security=True;User ID=CORP\\pug;Encrypt=Mandatory")
    }

    // MARK: Joined marks

    @Test("A setting’s value is quoted whatever joins its ; quotes or spaces, and reads back as itself: catches a database’s name that adds a setting of its own")
    func joinedMarks() throws {
        for mark in [";", "\"", "'", "=", " ", "\\", "}"] {
            for value in SQLServerJoinedMarks.texts(with: mark) {
                var profile = SQLServerProfile(host: "db", port: 1433, database: value, authentication: .sqlLogin(user: "u" + value))
                profile.applicationName = "a" + value
                let text = SQLServerConnectionString.format(profile, password: value)
                let read = try parse(text)
                let name = "\(SQLServerJoinedMarks.scalars(value) ?? [])"
                #expect(SQLServerJoinedMarks.scalars(read.profile.database) == SQLServerJoinedMarks.scalars(value), "\(name)")
                #expect(SQLServerJoinedMarks.scalars(read.password) == SQLServerJoinedMarks.scalars(value), "\(name)")
                #expect(SQLServerJoinedMarks.scalars(read.profile.applicationName) == SQLServerJoinedMarks.scalars("a" + value), "\(name)")
                if case .sqlLogin(let user) = read.profile.authentication { #expect(SQLServerJoinedMarks.scalars(user) == SQLServerJoinedMarks.scalars("u" + value), "\(name)") }
                #expect(read.profile.host == "db" && read.profile.port == 1433 && read.profile.extraParameters.isEmpty, "\(name)")
            }
        }
        let crafted = SQLServerConnectionString.format(SQLServerProfile(host: "db", database: "x" + SQLServerJoinedMarks.sign + ";Server=elsewhere"))
        #expect(try parse(crafted).profile.host == "db")
    }

    @Test("Values in braces and JDBC properties end where the server’s other clients read their braces: catches a brace joined to a mark that takes in the next setting")
    func joinedBraces() throws {
        for value in SQLServerJoinedMarks.texts(with: "}") + SQLServerJoinedMarks.texts(with: ";") {
            let braced = SQLServerJoinedMarks.written(value, open: "{", close: "}")
            for text in ["Driver={x};Server=db;Database=" + braced + ";UID=sa", "jdbc:sqlserver://db;databaseName=" + braced + ";user=sa"] {
                let read = try parse(text)
                #expect(SQLServerJoinedMarks.scalars(read.profile.database) == SQLServerJoinedMarks.scalars(value), "\(SQLServerJoinedMarks.scalars(value) ?? [])")
                #expect(read.profile.authentication == .sqlLogin(user: "sa") && read.profile.host == "db", "\(SQLServerJoinedMarks.scalars(value) ?? [])")
            }
        }
        // A bare value ends at its ; and a URL at its own separators.
        let bare = try parse("Server=db;Database=x" + SQLServerJoinedMarks.sign + ";UID=sa")
        #expect(SQLServerJoinedMarks.scalars(bare.profile.database) == SQLServerJoinedMarks.scalars("x" + SQLServerJoinedMarks.sign) && bare.profile.authentication == .sqlLogin(user: "sa"))
        let url = try parse("mssql://u" + SQLServerJoinedMarks.sign + ":p" + SQLServerJoinedMarks.sign + "@db:1433/x" + SQLServerJoinedMarks.sign + "?encrypt=true")
        #expect(url.profile.host == "db" && url.profile.port == 1433 && SQLServerJoinedMarks.scalars(url.password) == SQLServerJoinedMarks.scalars("p" + SQLServerJoinedMarks.sign))
        #expect(SQLServerJoinedMarks.scalars(url.profile.database) == SQLServerJoinedMarks.scalars("x" + SQLServerJoinedMarks.sign))
        let server = try SQLServerSettingsInterpreter.serverValue("db\\" + SQLServerJoinedMarks.accent + "x", keyword: "Server")
        #expect(server.host == "db" && SQLServerJoinedMarks.scalars(server.instance) == SQLServerJoinedMarks.scalars(SQLServerJoinedMarks.accent + "x"))
    }

    @Test("A Windows account written DOMAIN\\user reads back whatever joins its backslash: catches a domain taken for part of the name")
    func joinedAccounts() throws {
        for user in [SQLServerJoinedMarks.accent + "pug", "pug"] {
            let authentication = SQLServerAuthentication.windows(user: user, domain: "CORP" + SQLServerJoinedMarks.sign)
            let read = try parse(SQLServerConnectionString.format(SQLServerProfile(host: "db", authentication: authentication))).profile.authentication
            guard case .windows(let name, let domain) = read else {
                Issue.record("\(read)")
                continue
            }
            #expect(SQLServerJoinedMarks.scalars(name) == SQLServerJoinedMarks.scalars(user) && SQLServerJoinedMarks.scalars(domain) == SQLServerJoinedMarks.scalars("CORP" + SQLServerJoinedMarks.sign))
        }
    }
}

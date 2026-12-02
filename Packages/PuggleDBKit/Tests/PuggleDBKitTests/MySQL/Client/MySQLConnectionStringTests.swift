import Foundation
import Testing
@testable import PuggleDBKit

@Suite("MySQL connection strings", .timeLimit(.minutes(1)))
struct MySQLConnectionStringTests {
    @Test("A mysql:// URI fills the host, port, account, password, database and settings, percent-decoded: catches a misread part")
    func parsesURI() throws {
        let (profile, password) = try MySQLConnectionString.parse(
            "mysql://jane%40corp:p%40ss:w0rd@db.example.com:3307/shop%20floor?ssl-mode=verify_identity&connect-timeout=12&local-infile=false&charset=utf8mb4"
        )
        #expect(profile.kind == .mySQL)
        #expect(profile.host == "db.example.com")
        #expect(profile.port == 3307)
        #expect(profile.authentication == .password(user: "jane@corp"))
        #expect(password == "p@ss:w0rd")
        #expect(profile.database == "shop floor")
        #expect(profile.tlsMode == .verifyIdentity)
        #expect(profile.connectTimeoutSeconds == 12)
        #expect(!profile.allowsLocalFiles)
        #expect(profile.extraParameters == ["charset": "utf8mb4"])
    }

    @Test("Port 3306 is left out, IPv6 hosts come out of their brackets, and a URI without an account has none: catches a stored default or a kept bracket")
    func parsesHosts() throws {
        let plain = try MySQLConnectionString.parse("mysql://db.example.com:3306").profile
        #expect(plain.port == nil)
        #expect(plain.authentication == .password(user: ""))
        let ipv6 = try MySQLConnectionString.parse("mysql://admin@[::1]:13380/shop").profile
        #expect(ipv6.host == "::1")
        #expect(ipv6.port == 13_380)
        #expect(ipv6.authentication.userName == "admin")
    }

    @Test("A jdbc:mysql:// URI reads as its mysql:// URI, with the user and password in its query: catches a Java program’s link that opens a blank editor")
    func parsesJDBC() throws {
        let (profile, password) = try MySQLConnectionString.parse(" jdbc:mysql://db.example.com:3307/shop?user=jane&password=s3cret&sslMode=VERIFY_IDENTITY ")
        #expect(profile.host == "db.example.com")
        #expect(profile.port == 3307)
        #expect(profile.database == "shop")
        #expect(profile.authentication == .password(user: "jane"))
        #expect(password == "s3cret")
        #expect(profile.tlsMode == .verifyIdentity)
        #expect(try MySQLConnectionString.parse("JDBC:MySQL://db/shop").profile.host == "db")
        #expect(MySQLConnectionString.looksLikeConnectionString("jdbc:mysql://db/shop"))
        #expect(!MySQLConnectionString.looksLikeConnectionString("jdbc:postgresql://db/shop"))
        #expect(throws: ConnectionStringError.notMySQL) { try MySQLConnectionString.parse("jdbc:postgresql://db/shop") }
    }

    @Test("The key=value form reads MySQL’s keywords in any spelling, with quoted values: catches a keyword missed")
    func parsesKeywords() throws {
        let (profile, password) = try MySQLConnectionString.parse(
            "Server=db.example.com; Port=3310; Database=shop; Uid=admin; Pwd='it''s;secret'; SslMode=Required; Connection Timeout=20; AllowLoadLocalInfile=false; Application Name=Puggle Console; Pooling=true"
        )
        #expect(profile.host == "db.example.com")
        #expect(profile.port == 3310)
        #expect(profile.database == "shop")
        #expect(profile.authentication.userName == "admin")
        #expect(password == "it's;secret")
        #expect(profile.tlsMode == .required)
        #expect(profile.connectTimeoutSeconds == 20)
        #expect(!profile.allowsLocalFiles)
        #expect(profile.applicationName == "Puggle Console")
        #expect(profile.extraParameters == ["Pooling": "true"])
        let hostPort = try MySQLConnectionString.parse("Host=db:3311;User=admin").profile
        #expect(hostPort.host == "db")
        #expect(hostPort.port == 3311)
    }

    @Test("Strings that aren’t MySQL’s, and settings PuggleDB can’t use, are refused with sentences that never show the password: catches a silent guess")
    func refusals() {
        #expect(throws: ConnectionStringError.emptyMySQL) { try MySQLConnectionString.parse("  ") }
        #expect(throws: ConnectionStringError.notMySQL) { try MySQLConnectionString.parse("postgres://db/shop") }
        #expect(throws: ConnectionStringError.notMySQL) { try MySQLConnectionString.parse("just words") }
        #expect(throws: ConnectionStringError.missingHost) { try MySQLConnectionString.parse("mysql:///shop") }
        #expect(throws: ConnectionStringError.invalidPort("db")) { try MySQLConnectionString.parse("mysql://db:99999") }
        #expect(throws: ConnectionStringError.unescapedUserInfo) { try MySQLConnectionString.parse("mysql://admin:pa/ss@db") }
        #expect(throws: ConnectionStringError.self) { try MySQLConnectionString.parse("mysql://db1,db2/shop") }
        #expect(throws: ConnectionStringError.self) { try MySQLConnectionString.parse("mysqlx://db:33060") }
        #expect(throws: ConnectionStringError.self) { try MySQLConnectionString.parse("mysql://db?ssl-ca=/etc/ca.pem") }
        #expect(throws: ConnectionStringError.self) { try MySQLConnectionString.parse("Server=/tmp/mysql.sock") }
        do {
            _ = try MySQLConnectionString.parse("Server=db;Pwd='unterminated secret;Port=1")
            Issue.record("An unterminated quote should be refused")
        } catch let error as ConnectionStringError {
            #expect(error.errorDescription?.contains("unterminated secret") == false)
        } catch {
            Issue.record("Unexpected error \(error)")
        }
        do {
            _ = try MySQLConnectionString.parse("mysql://db?ssl-mode=sometimes")
            Issue.record("A bad TLS mode should be refused")
        } catch let error as ConnectionStringError {
            #expect(error.errorDescription == "“sometimes” isn’t a value ssl-mode takes. Use DISABLED, PREFERRED, REQUIRED, VERIFY_CA or VERIFY_IDENTITY.")
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }

    @Test("Formatting writes only what differs from MySQL’s defaults, never a password unless given, and reads back the same: catches a lossy round trip")
    func formatsAndRoundTrips() throws {
        var profile = MySQLProfile(host: "db.example.com", port: 3307, database: "shop floor", authentication: .password(user: "jane@corp"),
                                   tlsMode: .verifyCA, connectTimeoutSeconds: 12, allowsLocalFiles: false, extraParameters: ["charset": "utf8mb4"])
        profile.applicationName = "Puggle Console"
        let text = MySQLConnectionString.format(profile)
        #expect(text == "mysql://jane%40corp@db.example.com:3307/shop%20floor?ssl-mode=VERIFY_CA&connect-timeout=12&local-infile=false&application-name=Puggle%20Console&charset=utf8mb4")
        #expect(!text.contains("secret"))
        let withPassword = MySQLConnectionString.format(profile, password: "p@ss:/word")
        let (read, password) = try MySQLConnectionString.parse(withPassword)
        #expect(password == "p@ss:/word")
        #expect(read.host == profile.host)
        #expect(read.port == profile.port)
        #expect(read.database == profile.database)
        #expect(read.authentication == profile.authentication)
        #expect(read.tlsMode == profile.tlsMode)
        #expect(read.connectTimeoutSeconds == profile.connectTimeoutSeconds)
        #expect(read.allowsLocalFiles == profile.allowsLocalFiles)
        #expect(read.applicationName == profile.applicationName)
        #expect(read.extraParameters == profile.extraParameters)
        #expect(MySQLConnectionString.format(MySQLProfile(host: "db")) == "mysql://db")
        #expect(MySQLConnectionString.format(MySQLProfile(host: "::1", authentication: .secretsManager(secretID: "x"))) == "mysql://[::1]")
    }

    @Test("Only mysql:// URIs and Server= settings with MySQL’s own keywords look like MySQL’s, so SQL Server’s strings stay SQL Server’s: catches a paste routed to the wrong editor")
    func looksLikeConnectionString() {
        #expect(MySQLConnectionString.looksLikeConnectionString("mysql://db/shop"))
        #expect(MySQLConnectionString.looksLikeConnectionString("MySQL://db"))
        #expect(MySQLConnectionString.looksLikeConnectionString("Server=db;Port=3306;Database=shop;Uid=admin"))
        #expect(MySQLConnectionString.looksLikeConnectionString("Host=db; SslMode=Required"))
        #expect(!MySQLConnectionString.looksLikeConnectionString("Server=db,1433;Database=shop;User Id=sa;TrustServerCertificate=True"))
        #expect(!MySQLConnectionString.looksLikeConnectionString("postgresql://db/shop"))
        #expect(!MySQLConnectionString.looksLikeConnectionString("Port=3306"))
        #expect(!MySQLConnectionString.looksLikeConnectionString("hello"))
    }
}

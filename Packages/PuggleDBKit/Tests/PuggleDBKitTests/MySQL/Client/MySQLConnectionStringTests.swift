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

    @Test("A plain MySQL connection’s string round-trips in every TLS mode, MySQL’s defaults (Preferred TLS, the Mac’s certificates) are never written, and a parsed string never gets AWS settings, whatever its host: catches a MySQL connection made into an Aurora one, or defaults written into every link")
    func plainMySQLRoundTrips() throws {
        let fresh = try MySQLConnectionString.parse("mysql://app@db.example.com/shop").profile
        #expect(fresh.kind == .mySQL && fresh.aws == nil && fresh.tlsMode == .preferred && fresh.certificateAuthorities == .system)
        #expect(MySQLConnectionString.format(fresh) == "mysql://app@db.example.com/shop")
        // An Amazon RDS host stays a MySQL profile here: the app decides whether a link is Aurora’s.
        let rds = try MySQLConnectionString.parse("mysql://admin@shop.c0ffee123abc.us-east-1.rds.amazonaws.com:3306/shop?ssl-mode=VERIFY_IDENTITY").profile
        #expect(rds.kind == .mySQL && rds.aws == nil && rds.port == nil && rds.tlsMode == .verifyIdentity && rds.certificateAuthorities == .system)
        for mode in MySQLTLSMode.allCases {
            let profile = MySQLProfile(host: "fe80::1", port: 3310, database: "pug shop", authentication: .password(user: "a:b@c"), tlsMode: mode,
                                       commandTimeoutSeconds: 45)
            let text = MySQLConnectionString.format(profile)
            #expect(text.contains("ssl-mode=") == (mode != .preferred), "\(text)")
            #expect(!text.contains("ssl-ca") && !text.lowercased().contains("aws"), "\(text)")
            let read = try MySQLConnectionString.parse(text).profile
            #expect(read.host == "fe80::1" && read.port == 3310 && read.database == "pug shop" && read.authentication == profile.authentication, "\(text)")
            #expect(read.tlsMode == mode && read.commandTimeoutSeconds == 45 && read.kind == .mySQL && read.aws == nil && read.certificateAuthorities == .system)
            #expect(try MySQLConnectionString.parse("jdbc:" + text).profile.tlsMode == mode)
            #expect(MySQLConnectionString.format(read) == text)
        }
    }

    @Test("A string read for an Amazon Aurora MySQL connection keeps Aurora’s defaults where it says nothing: Verify Identity unless it has an ssl-mode, Amazon RDS’s authorities, AWS settings in its host’s region: catches an Aurora link given MySQL’s TLS, which can’t verify Aurora")
    func auroraDefaults() throws {
        let host = "shop.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com"
        let bare = try MySQLConnectionString.parse("mysql://admin@\(host)/pugshop", kind: .auroraMySQL).profile
        #expect(bare.kind == .auroraMySQL && bare.tlsMode == .verifyIdentity && bare.certificateAuthorities == .amazonRDS)
        #expect(bare.aws?.region == "eu-west-1" && bare.aws?.endpoint == .manual && bare.aws?.clusterIdentifier == nil)
        #expect(bare.host == host && bare.port == nil && bare.database == "pugshop" && bare.authentication == .password(user: "admin"))
        // The old README’s example: the mode it names, and the authorities that verify Aurora.
        let named = try MySQLConnectionString.parse("mysql://admin@\(host)/pugshop?ssl-mode=VERIFY_IDENTITY", kind: .auroraMySQL).profile
        #expect(named.tlsMode == .verifyIdentity && named.certificateAuthorities == .amazonRDS)
        for (text, mode) in [("mysql://admin@\(host)/pugshop?ssl-mode=REQUIRED", MySQLTLSMode.required),
                             ("jdbc:mysql://\(host):3306/pugshop?user=admin", .verifyIdentity),
                             ("Server=\(host);Port=3306;Database=pugshop;Uid=admin;SslMode=Preferred", .preferred),
                             ("mysql://admin@\(host)/pugshop?ssl=false", .disabled)] {
            let read = try MySQLConnectionString.parse(text, kind: .auroraMySQL).profile
            #expect(read.kind == .auroraMySQL && read.tlsMode == mode && read.certificateAuthorities == .amazonRDS && read.aws?.region == "eu-west-1", "\(text)")
        }
        // An Aurora cluster behind a name of its own: the default region.
        let own = try MySQLConnectionString.parse("mysql://admin@db.pugshop.example/pugshop", kind: .auroraMySQL).profile
        #expect(own.kind == .auroraMySQL && own.aws?.region == MySQLAWSSettings.defaultRegion && own.tlsMode == .verifyIdentity)
        // A MySQL connection’s, as parse(_:) reads it: MySQL’s defaults whatever the host.
        var mySQL = try MySQLConnectionString.parse("mysql://admin@\(host)/pugshop", kind: .mySQL).profile
        #expect(mySQL.kind == .mySQL && mySQL.tlsMode == .preferred && mySQL.certificateAuthorities == .system && mySQL.aws == nil)
        let plain = try MySQLConnectionString.parse("mysql://admin@\(host)/pugshop").profile
        mySQL.id = plain.id
        #expect(mySQL == plain)
    }

    @Test("A string read onto settings keeps what it doesn’t name and reads what it does: the address is the string’s, a named user replaces the sign-in, the rest stays: catches a paste that empties the time zone and SQL mode, or drops local-infile, application-name and default-command-timeout")
    func readsOntoSettings() throws {
        let base = MySQLProfile(name: "Shop", kind: .auroraMySQL, host: "old.example.com", port: 3310, database: "old", authentication: .awsIAM(user: "jane_iam"),
                                tlsMode: .required, certificateAuthorities: .system, applicationName: "Shop App", connectTimeoutSeconds: 12, commandTimeoutSeconds: 30,
                                sessionTimeZone: "+00:00", sqlMode: "ANSI", allowsLocalFiles: false, initStatements: "SET @a = 1", environment: .production,
                                extraParameters: ["charset": "utf8mb4"])
        // Nothing but the address: everything else stays, the old other settings excepted.
        let bare = try MySQLConnectionString.parse("mysql://db.example.com/shop", onto: base).profile
        #expect(bare.host == "db.example.com" && bare.port == nil && bare.database == "shop" && bare.extraParameters.isEmpty)
        #expect(bare.authentication == .awsIAM(user: "jane_iam") && bare.tlsMode == .required && bare.certificateAuthorities == .system)
        #expect(bare.connectTimeoutSeconds == 12 && bare.commandTimeoutSeconds == 30 && !bare.allowsLocalFiles && bare.applicationName == "Shop App")
        #expect(bare.sessionTimeZone == "+00:00" && bare.sqlMode == "ANSI" && bare.initStatements == "SET @a = 1")
        #expect(bare.kind == .auroraMySQL && bare.aws == base.aws && bare.name == "Shop" && bare.environment == .production && bare.id == base.id)
        // What it names replaces what was there.
        let (named, password) = try MySQLConnectionString.parse(
            "mysql://root:pw@db:3307/shop?local-infile=true&application-name=Shop&default-command-timeout=45&ssl-mode=VERIFY_CA&connect-timeout=5&pooling=true",
            onto: base)
        #expect(named.authentication == .password(user: "root") && password == "pw" && named.host == "db" && named.port == 3307)
        #expect(named.allowsLocalFiles && named.applicationName == "Shop" && named.commandTimeoutSeconds == 45 && named.tlsMode == .verifyCA)
        #expect(named.connectTimeoutSeconds == 5 && named.sessionTimeZone == "+00:00" && named.sqlMode == "ANSI" && named.extraParameters == ["pooling": "true"])
        // The key=value form too; a string with no port connects to 3306.
        let keywords = try MySQLConnectionString.parse("Server=db;Database=shop;AllowLoadLocalInfile=false", onto: named).profile
        #expect(!keywords.allowsLocalFiles && keywords.applicationName == "Shop" && keywords.authentication == .password(user: "root") && keywords.port == nil)
        #expect(throws: ConnectionStringError.missingHost) { try MySQLConnectionString.parse("mysql:///shop", onto: base) }
    }

    @Test("The session’s time zone, SQL mode and statements run on connecting are read into their own settings, in any spelling, and written back, so a copied string keeps them: catches time-zone, sql-mode or init-command left among the other settings, where they can’t be saved")
    func sessionSettingsRoundTrip() throws {
        let read = try MySQLConnectionString.parse(
            "mysql://app@db/shop?time-zone=%2B00%3A00&sql-mode=ANSI_QUOTES,STRICT_TRANS_TABLES&init-command=SET%20%40a%20%3D%201%3B%0ASET%20%40b%20%3D%202").profile
        #expect(read.sessionTimeZone == "+00:00" && read.sqlMode == "ANSI_QUOTES,STRICT_TRANS_TABLES" && read.initStatements == "SET @a = 1;\nSET @b = 2")
        #expect(read.extraParameters.isEmpty)
        let keywords = try MySQLConnectionString.parse("Server=db;Port=3306;TimeZone=+02:00;SQL_MODE=ANSI;Init Command='SET NAMES utf8mb4'").profile
        #expect(keywords.sessionTimeZone == "+02:00" && keywords.sqlMode == "ANSI" && keywords.initStatements == "SET NAMES utf8mb4" && keywords.extraParameters.isEmpty)
        let text = MySQLConnectionString.format(read)
        #expect(text.contains("time-zone=%2B00%3A00") && text.contains("sql-mode=ANSI_QUOTES%2CSTRICT_TRANS_TABLES") && text.contains("init-command=SET"), "\(text)")
        let again = try MySQLConnectionString.parse(text).profile
        #expect(again.sessionTimeZone == read.sessionTimeZone && again.sqlMode == read.sqlMode && again.initStatements == read.initStatements)
        #expect(MySQLConnectionString.format(again) == text)
        // Empty ones are the server’s own, and aren’t written.
        let empty = try MySQLConnectionString.parse("mysql://db?time-zone=&sql-mode=&init-command=").profile
        #expect(empty.sessionTimeZone == nil && empty.sqlMode == nil && empty.initStatements.isEmpty && MySQLConnectionString.format(empty) == "mysql://db")
    }

    @Test("Several hosts are turned down saying PuggleDB connects to one server, with Aurora’s advice only when one of them is an Amazon RDS name: catches Aurora’s cluster endpoint suggested for a plain MySQL server")
    func severalHosts() {
        func refusal(_ text: String) -> String {
            do {
                _ = try MySQLConnectionString.parse(text)
                return "read"
            } catch {
                return (error as? ConnectionStringError)?.errorDescription ?? "\(error)"
            }
        }
        let plain = refusal("mysql://root@a,b/shop")
        #expect(plain == "host isn’t supported: PuggleDB connects to one server. Keep one host, and make a connection of its own for each of the others.")
        #expect(refusal("Server=db1, db2;Port=3306") == plain)
        let rds = "one.c0ffee123abc.us-east-1.rds.amazonaws.com"
        #expect(refusal("mysql://admin@\(rds):3306,two.c0ffee123abc.us-east-1.rds.amazonaws.com/shop")
            == "host isn’t supported: PuggleDB connects to one server. For Amazon Aurora, use the cluster’s endpoint.")
        #expect(refusal("Server=db.pugshop.example,\(rds);Port=3306").hasSuffix("For Amazon Aurora, use the cluster’s endpoint."))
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

    /// Why a string is turned down, in its sentence; "read" for one that isn’t.
    private func refusal(_ text: String) -> String {
        do {
            _ = try MySQLConnectionString.parse(text)
            return "read"
        } catch {
            return (error as? ConnectionStringError)?.errorDescription ?? "\(error)"
        }
    }

    @Test("The strongest of a string’s TLS settings wins wherever it stands, and one that demands a checked certificate always counts: catches a later ssl=true that turns Verify Identity into an unchecked Required, or verifyServerCertificate=true read as Preferred")
    func strongestTLSWins() throws {
        let cases: [(String, MySQLTLSMode)] = [
            ("ssl-mode=VERIFY_IDENTITY&ssl=true", .verifyIdentity), ("ssl=true&ssl-mode=VERIFY_IDENTITY", .verifyIdentity),
            ("sslMode=VERIFY_CA&useSSL=false", .verifyCA), ("useSSL=false&sslMode=VERIFY_CA", .verifyCA),
            ("sslmode=verify_ca&ssl_mode=DISABLED", .verifyCA), ("ssl-mode=DISABLED&ssl=true", .required), ("sslmode=preferred&useSSL=true", .required),
            ("ssl=true", .required), ("useSSL=1", .required), ("requireSSL=true", .required), ("requireSSL=false", .preferred),
            ("ssl=false", .disabled), ("useSSL=0", .disabled), ("ssl-mode=DISABLED", .disabled),
            ("useSSL=true&verifyServerCertificate=true", .verifyCA), ("requireSSL=true&verifyServerCertificate=true", .verifyCA),
            ("verifyServerCertificate=true&useSSL=false", .verifyCA), ("verifyServerCertificate=false", .preferred),
            ("ssl_verify_cert=true", .verifyCA), ("ssl-verify-server-cert=true", .verifyIdentity), ("ssl_verify_identity=true", .verifyIdentity),
            ("ssl_verify_identity=false&ssl_verify_cert=1", .verifyCA), ("ssl_verify_cert=true&ssl-mode=REQUIRED", .verifyCA),
        ]
        for (options, mode) in cases {
            let read = try MySQLConnectionString.parse("mysql://db/shop?\(options)").profile
            #expect(read.tlsMode == mode && read.extraParameters.isEmpty, "\(options): \(read.tlsMode) \(read.extraParameters)")
        }
        let keywords = try MySQLConnectionString.parse("Server=db;Port=3306;SslMode=VerifyFull;Use SSL=true").profile
        #expect(keywords.tlsMode == .verifyIdentity)
        for bad in ["verifyServerCertificate=maybe", "requireSSL=2", "ssl=sometimes"] {
            #expect(refusal("mysql://db?\(bad)").hasSuffix("Use true or false."), "\(refusal("mysql://db?\(bad)"))")
        }
    }

    @Test("ssl=true, useSSL=true and the settings that verify only raise the TLS mode a form or an Aurora connection has, while a named ssl-mode or ssl=false sets it: catches a pasted useSSL=true that stops a connection from checking the server")
    func tlsOnlyRaises() throws {
        let strict = MySQLProfile(host: "db", tlsMode: .verifyIdentity)
        for options in ["ssl=true", "useSSL=true", "requireSSL=true", "verifyServerCertificate=true", "ssl_verify_identity=false"] {
            #expect(try MySQLConnectionString.parse("mysql://db?\(options)", onto: strict).profile.tlsMode == .verifyIdentity, "\(options)")
            #expect(try MySQLConnectionString.parse("mysql://db?\(options)", kind: .auroraMySQL).profile.tlsMode == .verifyIdentity, "\(options)")
        }
        let plain = MySQLProfile(host: "db", tlsMode: .disabled)
        #expect(try MySQLConnectionString.parse("mysql://db?ssl=true", onto: plain).profile.tlsMode == .required)
        #expect(try MySQLConnectionString.parse("mysql://db?verifyServerCertificate=true", onto: plain).profile.tlsMode == .verifyCA)
        #expect(try MySQLConnectionString.parse("mysql://db?ssl-mode=REQUIRED", onto: strict).profile.tlsMode == .required)
        #expect(try MySQLConnectionString.parse("mysql://db?ssl=false", onto: strict).profile.tlsMode == .disabled)
        #expect(try MySQLConnectionString.parse("mysql://db", onto: strict).profile.tlsMode == .verifyIdentity)
    }

    @Test("A TLS setting PuggleDB doesn’t know is turned down, since it may demand a check that would be dropped, while TLS versions and ciphers are kept: catches tls=true or sslaccept=strict that opens a connection checking nothing")
    func unknownTLSSettings() throws {
        for options in ["tls=true", "sslaccept=strict", "ssl-crl=/etc/crl.pem", "ssl_disabled=True", "disableSslHostnameVerification=true", "serverSslCert=abc",
                        "trustCertificateKeyStoreType=JKS", "ssl=true&tls=skip-verify"] {
            let refused = refusal("mysql://db/shop?\(options)")
            #expect(refused.hasSuffix(" isn’t supported: choose how the connection uses TLS, and which certificates it trusts, in its TLS settings instead."),
                    "\(options): \(refused)")
        }
        #expect(refusal("Server=db;Port=3306;Certificate Thumbprint=AB12").contains("in its TLS settings instead"))
        #expect(refusal("jdbc:mysql://db/shop?trustCertificateKeyStoreUrl=file:/etc/store").contains("choose the CA certificate in the connection’s TLS settings"))
        #expect(refusal("jdbc:mysql://db/shop?clientCertificateKeyStoreUrl=file:/etc/store").contains("choose the client certificate in the connection’s TLS settings"))
        let kept = try MySQLConnectionString.parse("mysql://db?tlsVersion=TLSv1.2&ssl-cipher=AES&enabledTLSProtocols=TLSv1.3&processListSize=3&useCompression=true").profile
        #expect(kept.extraParameters == ["tlsVersion": "TLSv1.2", "ssl-cipher": "AES", "enabledTLSProtocols": "TLSv1.3", "processListSize": "3", "useCompression": "true"])
        #expect(try MySQLConnectionString.parse("Server=db;Port=3306;TLS Version=TLS 1.2").profile.extraParameters == ["TLS Version": "TLS 1.2"])
    }

    @Test("A setting that may hold a secret is turned down by its name, never kept with the settings or quoted, and passwd is the password: catches a key store’s password saved in the connections file")
    func secretSettings() throws {
        for name in ["clientCertificateKeyStorePassword", "trustCertificateKeyStorePassword", "password1", "password2", "passwd2", "ProxyPwd", "passphrase",
                     "client-secret", "idToken", "access token"] {
            let written = name.replacingOccurrences(of: " ", with: "%20")
            #expect(throws: ConnectionStringError.unsupportedSecretOption(name)) { try MySQLConnectionString.parse("mysql://u@db/shop?\(written)=s3cret") }
            #expect(throws: ConnectionStringError.unsupportedSecretOption(name)) { try MySQLConnectionString.parse("Server=db;Port=3306;\(name)=s3cret") }
            #expect(!refusal("mysql://u@db/shop?\(written)=s3cret").contains("s3cret"))
        }
        let (read, password) = try MySQLConnectionString.parse("mysql://db/shop?user=jane&passwd=s3cret&charset=utf8mb4")
        #expect(password == "s3cret" && read.extraParameters == ["charset": "utf8mb4"])
    }

    @Test("A copied string never has a secret, or a setting with a field of its own, that other settings hold: catches a copy that gives a password away, connects elsewhere or turns TLS off")
    func formatLeavesOut() throws {
        var profile = MySQLProfile(host: "db.example.com", authentication: .password(user: "jane"), tlsMode: .verifyCA)
        profile.extraParameters = ["password1": "s3cret", "trustCertificateKeyStorePassword": "s3cret", "hostname": "elsewhere", "ssl": "false", "socket": "/tmp/s",
                                   "time_zone": "UTC", "tls": "false", "charset": "utf8mb4", "Allow User Variables": "true"]
        let text = MySQLConnectionString.format(profile)
        #expect(text == "mysql://jane@db.example.com?ssl-mode=VERIFY_CA&Allow%20User%20Variables=true&charset=utf8mb4")
        let read = try MySQLConnectionString.parse(text).profile
        #expect(read.host == "db.example.com" && read.tlsMode == .verifyCA && read.extraParameters == ["charset": "utf8mb4", "Allow User Variables": "true"])
    }

    @Test("A jdbc: string’s connectTimeout is in milliseconds, rounded up to whole seconds, and any other string’s in seconds: catches a Java program’s 3 seconds read as 50 minutes")
    func javaTimeouts() throws {
        for (milliseconds, seconds) in [("3000", 3), ("10000", 10), ("1500", 2), ("1", 1), ("0", 0)] {
            #expect(try MySQLConnectionString.parse("jdbc:mysql://db/shop?connectTimeout=\(milliseconds)").profile.connectTimeoutSeconds == seconds, "\(milliseconds)")
        }
        #expect(try MySQLConnectionString.parse("mysql://db/shop?connect-timeout=12").profile.connectTimeoutSeconds == 12)
        #expect(try MySQLConnectionString.parse("Server=db;Port=3306;Connection Timeout=20").profile.connectTimeoutSeconds == 20)
        #expect(refusal("jdbc:mysql://db/shop?connectTimeout=3s") == "“3s” isn’t a value connectTimeout takes. Use a number of milliseconds.")
    }

    @Test("Control characters are turned down, and only the statements run on connecting have lines: catches a user cut short by %00 or a host with a line break")
    func controlCharacters() throws {
        for (text, code) in [("mysql://ro%00ot@db/shop", "U+0000"), ("mysql://root@db%0A/shop", "U+000A"), ("mysql://root@db/sh%00op", "U+0000"),
                             ("mysql://root:pa%00ss@db", "U+0000"), ("mysql://db?application-name=a%0Ab", "U+000A"), ("mysql://db?a%1Bb=c", "U+001B"),
                             ("mysql://db?init-command=SELECT%201%00", "U+0000"), ("mysql://db?charset=utf8%7F", "U+007F")] {
            #expect(refusal(text).contains("it holds a control character (\(code))"), "\(text): \(refusal(text))")
        }
        let statements = try MySQLConnectionString.parse("mysql://db?init-command=SET%20%40a%20%3D%201%3B%0A%09SET%20%40b%20%3D%202").profile.initStatements
        #expect(statements == "SET @a = 1;\n\tSET @b = 2")
        #expect(try MySQLConnectionString.parse("mysql://root:tab%09in@db").password == "tab\tin")
    }

    @Test("What can’t be a host is turned down, quoting nothing that could hold a password, and names, addresses and zones are taken: catches a Java address list or a server\\instance taken for a host’s name")
    func hosts() throws {
        for text in ["mysql://address=(host=db)(port=3306)(password=s3cret)/shop", "Server=address=(host=db);Port=3306", "Server=db\\SQLEXPRESS;Port=3306",
                     "Server=(local);Port=3306", "mysql://db%20one/shop", "Server=.;Port=3306", "mysql://db..example.com", "mysql://[db:1]/shop"] {
            let refused = refusal(text)
            #expect(refused != "read" && !refused.contains("s3cret"), "\(text): \(refused)")
        }
        for (text, host) in [("mysql://db_1.example.com./shop", "db_1.example.com."), ("mysql://b%C3%BCcher.example", "bücher.example"), ("mysql://10.0.0.5", "10.0.0.5"),
                             ("mysql://[2001:db8::1]:3307", "2001:db8::1"), ("mysql://[fe80::1%25en0]", "fe80::1%en0"), ("Server=::1;Port=3306", "::1")] {
            #expect(try MySQLConnectionString.parse(text).profile.host == host, "\(text)")
        }
        // An address with a zone is copied so that it reads back.
        let zone = MySQLProfile(host: "fe80::1%en0", port: 3307)
        #expect(MySQLConnectionString.format(zone) == "mysql://[fe80::1%25en0]:3307")
        #expect(try MySQLConnectionString.parse(MySQLConnectionString.format(zone)).profile.host == "fe80::1%en0")
    }

    @Test("A password that needed quotes is never quoted back, and what’s wrong is named: catches the rest of a password shown as an option that needs a value")
    func wrongSentences() {
        let cut = refusal("Server=db;Pwd=ab;cdSECRET;Database=x")
        #expect(cut == "“…” isn’t a value the password takes. Use quotes around it when it holds a ;.")
        #expect(refusal("mysql://db/shop?user=jane&password=ab&cdSECRET").contains("SECRET") == false)
        #expect(refusal("Server=db;Pooling;Port=3306") == "The option “Pooling” needs a value, like Pooling=value.")
        #expect(refusal("mysql://db/shop?=x") == "An option without a name isn’t supported: write each option as name=value.")
        #expect(refusal("mysql://::1/shop") == "host isn’t supported: an IPv6 address goes in brackets, like mysql://[::1]:3306.")
        #expect(refusal("mysql://db:abc/shop") == "The port after “db” must be a number from 1 to 65535.")
    }

    @Test("The connection editor’s questions: which setting a name is however it’s spelled, whether it may hold a secret, and whether text can be a host: catches an other setting that a copied string would read as a field")
    func editorQuestions() {
        for (name, setting) in [("Data Source", "host"), ("dbname", "database"), ("UID", "user"), ("passwd", "password"), ("SSL Mode", "ssl-mode"), ("use_ssl", "ssl"),
                                ("ssl-verify-server-cert", "ssl-verify-identity"), ("ssl-crl", "tls"), ("sslCapath", "ssl-ca"), ("initCommand", "init-command"),
                                ("Pipe Name", "socket")] {
            #expect(MySQLConnectionString.settingName(name) == setting, "\(name)")
        }
        for name in ["charset", "Pooling", "tlsVersion", "Allow User Variables", "processListSize"] {
            #expect(MySQLConnectionString.settingName(name) == nil && !MySQLConnectionString.mayHoldSecret(name), "\(name)")
        }
        #expect(["password3", "Proxy_Pwd", "keyPassphrase", "idToken", "clientSecret", "pass"].allSatisfy(MySQLConnectionString.mayHoldSecret))
        for host in ["localhost", "db-1.example.com", "db_1", "10.0.0.5", "::1", "fe80::1%en0", "db.example.com.", "bücher.example"] {
            #expect(MySQLConnectionString.isHost(host), "\(host)")
        }
        for host in ["", ".", "db..example", "localhost:3306", "[::1]", "a,b", "a b", "db\\inst", "(local)", "fe80::1%", "db/shop", "db%00"] {
            #expect(!MySQLConnectionString.isHost(host), "\(host)")
        }
    }

    @Test("allowPublicKeyRetrieval and get-server-public-key set the connection’s own setting, both ways, are written back, and a profile keeps it: catches a string’s refusal to fetch the server’s key kept as a setting nothing reads")
    func publicKeyRetrieval() throws {
        for (option, expected) in [("allowPublicKeyRetrieval=false", false), ("get-server-public-key=1", true), ("allow-public-key-retrieval=TRUE", true)] {
            let read = try MySQLConnectionString.parse("mysql://pug@db.example.test/?" + option).profile
            #expect(read.allowsPublicKeyRetrieval == expected && read.extraParameters.isEmpty, "\(option)")
            #expect(try MySQLConnectionString.parse(MySQLConnectionString.format(read)).profile.allowsPublicKeyRetrieval == expected)
            #expect(try JSONDecoder().decode(MySQLProfile.self, from: JSONEncoder().encode(read)).allowsPublicKeyRetrieval == expected)
        }
        #expect(try MySQLConnectionString.parse("mysql://pug@db.example.test").profile.allowsPublicKeyRetrieval == nil)
        #expect(!MySQLConnectionString.format(MySQLProfile(host: "db.example.test")).contains("public-key"))
        #expect(MySQLConnectionString.settingName("allowPublicKeyRetrieval") == "allow-public-key-retrieval")
        #expect(throws: ConnectionStringError.self) { try MySQLConnectionString.parse("mysql://pug@db.example.test/?allowPublicKeyRetrieval=maybe") }
    }
}

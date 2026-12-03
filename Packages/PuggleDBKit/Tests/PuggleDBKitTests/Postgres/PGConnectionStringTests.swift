import Foundation
import Testing
@testable import PuggleDBKit

@Suite("PostgreSQL connection strings")
struct PGConnectionStringTests {
    private func parse(_ text: String) throws -> (profile: PostgresProfile, password: String?) {
        try PostgresConnectionString.parse(text)
    }

    private func error(_ text: String) -> ConnectionStringError? {
        do {
            _ = try PostgresConnectionString.parse(text)
            return nil
        } catch {
            return error as? ConnectionStringError
        }
    }

    // MARK: URIs

    @Test("A URI's user, password, host, port and database are read")
    func basicURI() throws {
        let (profile, password) = try parse("postgresql://alice:secret@db.example.com:5433/shop")
        #expect(profile.username == "alice")
        #expect(password == "secret")
        #expect(profile.hosts == [PostgresHost(host: "db.example.com", port: 5433)])
        #expect(profile.database == "shop")
        #expect(profile.sslMode == .prefer)
        #expect(profile.extraParameters.isEmpty)
    }

    @Test("Both schemes are taken, in any case, with whitespace around the string")
    func schemes() throws {
        for text in ["postgres://h/db", "POSTGRESQL://h/db", "  postgresql://h/db\n"] {
            let (profile, _) = try parse(text)
            #expect(profile.hosts == [PostgresHost(host: "h")])
            #expect(profile.database == "db")
        }
    }

    @Test("Without a host the string means localhost, and without a database it leaves the database empty (postgres)")
    func defaults() throws {
        let (bare, password) = try parse("postgresql://")
        #expect(bare.hosts == [PostgresHost(host: "localhost")])
        #expect(bare.database == "")
        #expect(bare.initialDatabase == "postgres")
        #expect(password == nil)
        let (socketLike, _) = try parse("postgresql:///shop")
        #expect(socketLike.hosts == [PostgresHost(host: "localhost")])
        #expect(socketLike.database == "shop")
    }

    @Test("Several hosts each keep their own port; hosts without one get 5432")
    func severalHosts() throws {
        let (profile, _) = try parse("postgresql://h1:5432,h2:5433,h3/db?target_session_attrs=read-write")
        #expect(profile.hosts == [PostgresHost(host: "h1"), PostgresHost(host: "h2", port: 5433), PostgresHost(host: "h3")])
        #expect(profile.targetSession == .readWrite)
        #expect(profile.serverDescription == "h1:5432 +2")
    }

    @Test("IPv6 addresses go in brackets, with or without a port")
    func ipv6() throws {
        let (profile, _) = try parse("postgresql://[::1]:5433,[fe80::1]/db")
        #expect(profile.hosts == [PostgresHost(host: "::1", port: 5433), PostgresHost(host: "fe80::1")])
        #expect(profile.hosts[0].displayString == "[::1]:5433")
    }

    @Test("User, password, host and database are percent-decoded")
    func percentDecoding() throws {
        let (profile, password) = try parse("postgresql://al%40ice:p%40ss%2Fw%3Ard%20x@db.example.com/my%20db%2Fone")
        #expect(profile.username == "al@ice")
        #expect(password == "p@ss/w:rd x")
        #expect(profile.database == "my db/one")
    }

    @Test("An unencoded @ or : in a password reads one way only, so it's taken")
    func forgivingPassword() throws {
        let (profile, password) = try parse("postgresql://alice:p@ss:w@rd@db.example.com/shop")
        #expect(profile.username == "alice")
        #expect(password == "p@ss:w@rd")
        #expect(profile.hosts == [PostgresHost(host: "db.example.com")])
        let (unencoded, percent) = try parse("postgresql://alice:100%sure@host")
        #expect(unencoded.username == "alice")
        #expect(percent == "100%sure")
    }

    @Test("A password without a user is kept; an empty password is a password")
    func passwordWithoutUser() throws {
        let (profile, password) = try parse("postgresql://:secret@host")
        #expect(profile.username == "")
        #expect(password == "secret")
        let (empty, emptyPassword) = try parse("postgresql://alice:@host")
        #expect(empty.username == "alice")
        #expect(emptyPassword == "")
    }

    @Test("Query parameters fill their fields")
    func parameters() throws {
        let (profile, _) = try parse(
            "postgresql://h/db?sslmode=verify-full&application_name=Reports%20App&connect_timeout=7&target_session_attrs=prefer-standby&krbsrvname=pgsql"
        )
        #expect(profile.sslMode == .verifyFull)
        #expect(profile.applicationName == "Reports App")
        #expect(profile.connectTimeoutSeconds == 7)
        #expect(profile.targetSession == .preferStandby)
        #expect(profile.kerberosServiceName == "pgsql")
        #expect(profile.extraParameters.isEmpty)
    }

    @Test("Every SSL mode and target session reads by its PostgreSQL name")
    func enumerations() throws {
        for mode in PostgresSSLMode.allCases {
            #expect(try parse("postgresql://h?sslmode=\(mode.rawValue)").profile.sslMode == mode)
        }
        for target in PostgresTargetSession.allCases {
            #expect(try parse("postgresql://h?target_session_attrs=\(target.rawValue)").profile.targetSession == target)
        }
        #expect(try parse("postgresql://h?ssl=true").profile.sslMode == .require)
    }

    @Test("The query can name the host, port, user, password and database again, and the later one wins")
    func queryOverrides() throws {
        let (profile, password) = try parse("postgresql://bob:old@h1/first?host=h2,h3&port=6432,6433&user=carol&password=new&dbname=second")
        #expect(profile.hosts == [PostgresHost(host: "h2", port: 6432), PostgresHost(host: "h3", port: 6433)])
        #expect(profile.username == "carol")
        #expect(password == "new")
        #expect(profile.database == "second")
    }

    @Test("options gives up search_path and a whole-second statement_timeout, and keeps the rest")
    func options() throws {
        let (profile, _) = try parse("postgresql://h/db?options=-c%20search_path%3Dsales,public%20-c%20statement_timeout%3D5s%20-c%20work_mem%3D64MB")
        #expect(profile.searchPath == "sales,public")
        #expect(profile.statementTimeoutSeconds == 5)
        #expect(profile.extraParameters == ["options": "-c work_mem=64MB"])

        let (milliseconds, _) = try parse("postgresql://h/db?options=-cstatement_timeout%3D30000")
        #expect(milliseconds.statementTimeoutSeconds == 30)
        #expect(milliseconds.extraParameters["options"] == nil)

        let (fraction, _) = try parse("postgresql://h/db?options=-c%20statement_timeout%3D1500")
        #expect(fraction.statementTimeoutSeconds == nil)
        #expect(fraction.extraParameters["options"] == "-c statement_timeout=1500")

        let (long, _) = try parse("postgresql://h/db?options=--search-path%3Dx%20--geqo%3Doff")
        #expect(long.searchPath == "x")
        #expect(long.extraParameters["options"] == "-c geqo=off")
    }

    @Test("A search path with an escaped space survives a round trip")
    func escapedOptions() throws {
        let (profile, _) = try parse(#"host=h options='-c search_path=my\\ schema,public'"#)
        #expect(profile.searchPath == "my schema,public")
        let written = PostgresConnectionString.format(profile)
        #expect(try parse(written).profile.searchPath == "my schema,public")
    }

    @Test("Parameters without a field, files included, are kept and written back by name")
    func extraParameters() throws {
        let (profile, _) = try parse("postgresql://h/db?keepalives_idle=30&sslrootcert=/Users/a/root.crt&gssencmode=disable&channel_binding=require")
        #expect(profile.extraParameters == [
            "keepalives_idle": "30", "sslrootcert": "/Users/a/root.crt", "gssencmode": "disable", "channel_binding": "require",
        ])
        #expect(PostgresConnectionString.fileParameters.contains("sslrootcert"))
        let written = PostgresConnectionString.format(profile)
        #expect(written == "postgresql://h/db?channel_binding=require&gssencmode=disable&keepalives_idle=30&sslrootcert=/Users/a/root.crt")
        #expect(try parse(written).profile.extraParameters == profile.extraParameters)
    }

    // MARK: key=value

    @Test("The key=value form, with quotes, escapes and spaces around =")
    func keywordForm() throws {
        let (profile, password) = try parse(#"host=db.example.com port = 5433 dbname='my shop' user=alice password='p a\'s\\s' sslmode=verify-ca"#)
        #expect(profile.hosts == [PostgresHost(host: "db.example.com", port: 5433)])
        #expect(profile.database == "my shop")
        #expect(profile.username == "alice")
        #expect(password == #"p a's\s"#)
        #expect(profile.sslMode == .verifyCA)
        let (unquoted, unquotedPassword) = try parse(#"host=h password=a\ b\'c"#)
        #expect(unquoted.hosts == [PostgresHost(host: "h")])
        #expect(unquotedPassword == "a b'c")
        let (empty, emptyPassword) = try parse("host=h password=''")
        #expect(empty.hosts.count == 1)
        #expect(emptyPassword == "")
    }

    @Test("Host and port lists pair up, or one port serves every host")
    func keywordLists() throws {
        #expect(try parse("host=h1,h2 port=5432,5433").profile.hosts == [PostgresHost(host: "h1"), PostgresHost(host: "h2", port: 5433)])
        #expect(try parse("host=h1,h2 port=6000").profile.hosts == [PostgresHost(host: "h1", port: 6000), PostgresHost(host: "h2", port: 6000)])
        #expect(try parse("host=h1,h2 port=,6001").profile.hosts == [PostgresHost(host: "h1"), PostgresHost(host: "h2", port: 6001)])
        #expect(error("host=h1,h2,h3 port=1,2") == .portCountMismatch(ports: 2, hosts: 3))
        #expect(error("host=h1,h2,h3 port=1,2")?.errorDescription == "The connection string has 2 ports for 3 hosts. Give one port for every host, or one port for all of them.")
    }

    @Test("hostaddr alone names the hosts; with host it's kept as written")
    func hostAddresses() throws {
        #expect(try parse("hostaddr=10.0.0.5 dbname=x").profile.hosts == [PostgresHost(host: "10.0.0.5")])
        let (both, _) = try parse("host=db.internal hostaddr=10.0.0.5 dbname=x")
        #expect(both.hosts == [PostgresHost(host: "db.internal")])
        #expect(both.extraParameters == ["hostaddr": "10.0.0.5"])
    }

    // MARK: Errors

    @Test("Strings that can't be read fail with a sentence")
    func errors() {
        #expect(error("") == .emptyPostgres)
        #expect(error("   ") == .emptyPostgres)
        #expect(error("mysql://h/db") == .notPostgres)
        #expect(error("db.example.com:5432/shop") == .notPostgres)
        #expect(error("postgresql://h:99999/db") == .invalidPort("h"))
        #expect(error("postgresql://h:abc/db") == .invalidPort("h"))
        #expect(error("host=h port=0") == .invalidPort("h"))
        #expect(error("postgresql://h/db?sslmode=sometimes") == .invalidOptionValue(
            key: "sslmode", value: "sometimes", expected: "disable, allow, prefer, require, verify-ca or verify-full"
        ))
        #expect(error("postgresql://h/db?target_session_attrs=fast")?.errorDescription?.hasPrefix("“fast” isn’t a valid value for target_session_attrs.") == true)
        #expect(error("postgresql://h/db?connect_timeout=-1") != nil)
        #expect(error("postgresql://h/db?ssl=maybe") != nil)
        #expect(error("postgresql://%2Fvar%2Frun%2Fpostgresql/db") == .unixSocketNotSupported)
        #expect(error("host=/tmp dbname=x") == .unixSocketNotSupported)
        #expect(error("postgresql://h/db@x") == .unescapedUserInfo)
        #expect(error("postgresql://al ice:pw@h") == .unescapedUserInfo)
        #expect(error("postgresql://h/%zz") == .invalidPercentEncoding(part: "database name"))
        #expect(error("postgresql://h1,,h2/db") == .emptyHost)
        #expect(error("postgresql://[::1/db") != nil)
        #expect(error("postgresql://h/db?sslmode") == .incompleteOption("sslmode"))
        #expect(error("host=h dbname") == .incompleteOption("dbname"))
        #expect(error("host=h password='open") == .unterminatedQuote("password"))
        #expect(error("host=h password='open")?.errorDescription == "The value of password opens a quote (') that never closes.")
        #expect(error("postgresql://h/db?sslpassword=hunter2") == .unsupportedSecretOption("sslpassword"))
        #expect(error("")?.errorDescription == "Enter a connection string that starts with postgresql:// or postgres://, or settings like host=db.example.com dbname=shop.")
    }

    @Test("No error quotes a password, even when the string is garbled around it")
    func errorsHidePasswords() {
        for text in ["postgresql://alice:hunter2@h:notaport/db", "postgresql://alice:hunter2/db", "host=h password='hunter2",
                     "postgresql://alice:hunter2@h,,/db", "postgresql://alice:hunter2@[::1/db", "host=h,,x password=hunter2"] {
            let message = error(text)?.errorDescription ?? ""
            #expect(!message.isEmpty, "\(text)")
            #expect(!message.contains("hunter2"), "\(text) → \(message)")
        }
    }

    // MARK: Writing

    @Test("Writing never includes a password unless one is given, and leaves out what's PostgreSQL's default")
    func format() {
        var profile = PostgresProfile(hosts: [PostgresHost(host: "db.example.com"), PostgresHost(host: "::1", port: 5433)], database: "shop", username: "al@ice")
        #expect(PostgresConnectionString.format(profile) == "postgresql://al%40ice@db.example.com,[::1]:5433/shop")
        #expect(PostgresConnectionString.format(profile, password: "p@ss word") == "postgresql://al%40ice:p%40ss%20word@db.example.com,[::1]:5433/shop")
        profile.sslMode = .verifyFull
        profile.searchPath = "sales, public"
        profile.statementTimeoutSeconds = 30
        profile.connectTimeoutSeconds = 10
        profile.applicationName = "Ops"
        profile.targetSession = .primary
        profile.kerberosServiceName = "pgsql"
        profile.extraParameters = ["options": "-c work_mem=64MB", "keepalives": "1"]
        let expected = "postgresql://al%40ice@db.example.com,[::1]:5433/shop?sslmode=verify-full&application_name=Ops&connect_timeout=10"
            + "&target_session_attrs=primary&krbsrvname=pgsql"
            + "&options=-c%20search_path%3Dsales,%5C%20public%20-c%20statement_timeout%3D30s%20-c%20work_mem%3D64MB&keepalives=1"
        #expect(PostgresConnectionString.format(profile) == expected)
        #expect(PostgresConnectionString.format(PostgresProfile(hosts: [PostgresHost(host: "h")], database: "")) == "postgresql://h")
    }

    @Test("Parsing what was written gives back the same settings", arguments: [
        PostgresProfile(hosts: [PostgresHost(host: "h")], database: "", username: ""),
        PostgresProfile(hosts: [PostgresHost(host: "a.example.com", port: 6543), PostgresHost(host: "fe80::1")], targetSession: .readOnly,
                        database: "my db", username: "o'brien", sslMode: .disable, applicationName: "A & B", connectTimeoutSeconds: 0,
                        statementTimeoutSeconds: 120, searchPath: "\"Mixed Case\",public", kerberosServiceName: "postgres2",
                        extraParameters: ["options": "-c geqo=off", "sslcert": "/tmp/a b.crt", "keepalives_idle": "60"]),
        PostgresProfile(hosts: [PostgresHost(host: "h")], database: "d", username: "u", sslMode: .allow, applicationName: "ünïcode ✓"),
    ])
    func roundTrip(_ original: PostgresProfile) throws {
        let written = PostgresConnectionString.format(original, password: "pa:ss@w/rd?&=")
        let (profile, password) = try parse(written)
        #expect(password == "pa:ss@w/rd?&=")
        #expect(profile.hosts == original.hosts)
        #expect(profile.database == original.database)
        #expect(profile.username == original.username)
        #expect(profile.sslMode == original.sslMode)
        #expect(profile.applicationName == original.applicationName)
        #expect(profile.connectTimeoutSeconds == original.connectTimeoutSeconds)
        #expect(profile.statementTimeoutSeconds == original.statementTimeoutSeconds)
        #expect(profile.searchPath == original.searchPath)
        #expect(profile.kerberosServiceName == original.kerberosServiceName)
        #expect(profile.targetSession == original.targetSession)
        #expect(profile.extraParameters == original.extraParameters)
        #expect(PostgresConnectionString.format(profile) == PostgresConnectionString.format(original))
    }

    @Test("Pasted text looks like a connection string when it's a URI or names a host or database")
    func looksLike() {
        for text in ["postgresql://h", "postgres://u@h/db", " POSTGRES://h ", "host=h", "dbname=shop user=alice", "hostaddr=10.0.0.1"] {
            #expect(PostgresConnectionString.looksLikeConnectionString(text), "\(text)")
        }
        for text in ["", "user=alice", "SELECT 1", "hello world", "mongodb://h", "a=b=c", "host='open"] {
            #expect(!PostgresConnectionString.looksLikeConnectionString(text), "\(text)")
        }
    }

    // MARK: Startup options

    @Test("Startup options escape spaces and backslashes, and add read-only transactions last")
    func startupOptions() {
        #expect(PGStartupOptions.startupValue(searchPath: #"a b,c\d"#, statementTimeoutSeconds: 15, extra: "-c geqo=off", readOnly: true)
            == #"-c search_path=a\ b,c\\d -c statement_timeout=15s -c geqo=off -c default_transaction_read_only=on"#)
        #expect(PGStartupOptions.startupValue(searchPath: nil, statementTimeoutSeconds: 0, extra: nil, readOnly: false) == "")
        #expect(PGStartupOptions.split(#"-c a=b\ c  -c\ d"#) == ["-c", "a=b c", "-c d"])
        #expect(PGStartupOptions.wholeSeconds("2min") == 120)
        #expect(PGStartupOptions.wholeSeconds("1h") == 3_600)
        #expect(PGStartupOptions.wholeSeconds("250ms") == nil)
        #expect(PGStartupOptions.wholeSeconds("five") == nil)
    }

    @Test("Startup options and key=value settings are escaped and read a scalar at a time: catches a space or a backslash a mark joins, where the server splits its options", arguments: PGJoiner.all)
    func joinedMarks(joiner: PGJoiner) throws {
        let scalars = PGServerReading.scalars
        /// As the server splits its options: at ASCII white space, a backslash keeping the character after it.
        func split(_ text: String) -> [[UInt32]] {
            var tokens: [[UInt32]] = [[]]
            var rest = text.unicodeScalars[...]
            while let scalar = rest.popFirst() {
                if scalar == "\\", let kept = rest.popFirst() {
                    tokens[tokens.count - 1].append(kept.value)
                } else if scalar == " " || (9...13).contains(scalar.value) {
                    tokens.append([])
                } else {
                    tokens[tokens.count - 1].append(scalar.value)
                }
            }
            return tokens.filter { !$0.isEmpty }
        }
        for token in ["search_path=a" + joiner("\\") + "b", "x" + joiner(" ") + "y", joiner("") + "z", "a\r\nb", joiner("\\"), "x" + joiner("")] {
            let escaped = PGStartupOptions.escape(token)
            #expect(split("-c " + escaped) == [scalars("-c"), scalars(token)], "\(escaped)")
            #expect(PGStartupOptions.split("-c " + escaped).map(scalars) == [scalars("-c"), scalars(token)], "\(escaped)")
        }
        let value = joiner("") + "it's" + joiner("\\") + joiner("'") + " x" + joiner("")
        let escaped = ScalarText.replacing("'", with: "\\'", in: ScalarText.replacing("\\", with: "\\\\", in: value))
        let settings = try PGConnectionStringParser.keywordSettings("host=db password='" + escaped + "' dbname=" + joiner.after + "shop")
        #expect(settings.map { scalars($0.key) } == ["host", "password", "dbname"].map(scalars) && settings.map { scalars($0.value) }
            == ["db", value, joiner.after + "shop"].map(scalars), "\(settings)")
    }
}

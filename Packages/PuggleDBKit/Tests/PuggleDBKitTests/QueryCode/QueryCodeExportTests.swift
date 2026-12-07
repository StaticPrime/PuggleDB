import Foundation
import Testing
@testable import PuggleDBKit

/// Every kind’s Query Code programs in Go, PHP and C#, written out so those languages’ own tools can compile them: a few
/// queries or statements for each kind, with parameters, quotes, line breaks and every option the code offers. It runs
/// only when `PUGGLEDB_QUERY_CODE_EXPORT` names a folder, and writes each program to
/// `<folder>/<kind>/<language>/<case>.<extension>`: the kinds `mongodb`, `postgresql`, `redis`, `sqlserver`, `mysql`,
/// `aurora`, `mariadb`, `sqlite` and `snowflake`, the languages `go`, `php` and `csharp`, and Snowflake’s also in `python`,
/// `javascript` and `java`, for the checkers on the Mac.
@Suite("Query Code programs written out to compile", .enabled(if: QueryCodeExport.folder != nil), .timeLimit(.minutes(1)))
struct QueryCodeExportTests {
    @Test("Each kind’s cases are written out in Go, PHP and C# (Snowflake’s also in Python, JavaScript and Java), each program ending in a line break")
    func export() throws {
        let folder = try #require(QueryCodeExport.folder)
        var count = 0
        for (kind, cases) in QueryCodeExport.kinds {
            for language in QueryCodeExport.languages(of: kind) {
                let directory = folder.appending(path: kind).appending(path: language.name)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for (name, program) in cases {
                    let text = program(language.name)
                    #expect(text.hasSuffix("\n"), "\(kind)/\(language.name)/\(name)")
                    try Data(text.utf8).write(to: directory.appending(path: name + "." + language.fileExtension))
                    count += 1
                }
            }
        }
        #expect(count == QueryCodeExport.kinds.map { $0.cases.count * QueryCodeExport.languages(of: $0.kind).count }.reduce(0, +))
    }
}

/// The cases each kind’s programs are written for, and where they go.
enum QueryCodeExport {
    /// The folder to write into, from `PUGGLEDB_QUERY_CODE_EXPORT`; nil leaves the suite off.
    static var folder: URL? {
        ProcessInfo.processInfo.environment["PUGGLEDB_QUERY_CODE_EXPORT"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
    }

    /// The languages written out: each kind’s `Language` raw value, and the file’s extension.
    static let languages: [(name: String, fileExtension: String)] = [("go", "go"), ("php", "php"), ("csharp", "cs")]

    /// The languages a kind’s programs are written out in besides those, for the checkers on the Mac.
    static let moreLanguages: [String: [(name: String, fileExtension: String)]] = [
        "snowflake": [("python", "py"), ("javascript", "js"), ("java", "java")],
    ]

    /// Every language a kind’s programs are written out in.
    static func languages(of kind: String) -> [(name: String, fileExtension: String)] {
        languages + (moreLanguages[kind] ?? [])
    }

    /// A case: its file name, and its program in a language named by raw value.
    typealias Case = (name: String, program: @Sendable (String) -> String)

    static let kinds: [(kind: String, cases: [Case])] = [
        ("mongodb", mongoDB), ("postgresql", postgreSQL), ("redis", redis), ("sqlserver", sqlServer), ("mysql", mySQL), ("aurora", aurora),
        ("mariadb", mariaDB), ("sqlite", sqlite), ("snowflake", snowflake),
    ]

    // MARK: MongoDB

    static let mongoDB: [Case] = {
        let orders = QueryCodeFixtures.orders
        let id = QueryCodeFixtures.id
        func find(_ filter: BSONDocument) -> QueryCodeInput { .find(orders, QuerySpec(filter: filter)) }
        func document(_ elements: [(String, BSONValue)]) -> BSONDocument {
            BSONDocument(elements: elements.map { BSONElement(key: $0.0, value: $0.1) })
        }
        let everyType = document(QueryCodeFixtures.typeValues)
        // Every string as a value, and as a name where BSON allows it (not with a NUL).
        var stringElements: [(String, BSONValue)] = QueryCodeFixtures.stringValues.filter { !$0.unicodeScalars.contains("\u{0}") }.map { ($0, .string($0)) }
        stringElements.append(("values", .array(QueryCodeFixtures.stringValues.map(BSONValue.string))))
        let strings = document(stringElements)
        let sixteen = Data((0..<16).map { UInt8($0) })
        let edges = document([
            ("decimalNaN", .decimal128(.nan)),
            ("decimalInfinity", .decimal128(.infinity)),
            ("decimalNegativeInfinity", .decimal128(.negativeInfinity)),
            ("decimalNegativeZero", .decimal128(Decimal128(high: 0xB040_0000_0000_0000, low: 0))),
            ("decimalExponent", .decimal128(Decimal128(high: 0x3042_0000_0000_0000, low: 15))),
            ("beforeEpoch", .date(BSONDate(millisecondsSinceEpoch: -1))),
            ("yearOne", .date(BSONDate(millisecondsSinceEpoch: -62_135_596_800_000))),
            ("yearZero", .date(BSONDate(millisecondsSinceEpoch: -62_167_219_200_000))),
            ("beforeYearZero", .date(BSONDate(millisecondsSinceEpoch: -62_167_219_200_001))),
            ("timestampLarge", .timestamp(BSONTimestamp(seconds: 4_294_967_295, increment: 4_294_967_295))),
            ("binaryFunction", .binary(BSONBinary(subtype: 1, data: Data([1])))),
            ("binaryOld", .binary(BSONBinary(subtype: 2, data: Data([1, 2])))),
            ("uuidOld", .binary(BSONBinary(subtype: 3, data: sixteen))),
            ("uuidShort", .binary(BSONBinary(subtype: 4, data: Data([1, 2, 3])))),
            ("md5", .binary(BSONBinary(subtype: 5, data: sixteen))),
            ("encrypted", .binary(BSONBinary(subtype: 6, data: Data([6])))),
            ("column", .binary(BSONBinary(subtype: 7, data: Data([7])))),
            ("sensitive", .binary(BSONBinary(subtype: 8, data: Data([8])))),
            ("vector", .binary(BSONBinary(subtype: 9, data: Data([0x03, 0x00, 1, 2])))),
            ("userDefined", .binary(BSONBinary(subtype: 0x80, data: Data([0x80])))),
            ("emptyBinary", .binary(BSONBinary(subtype: 0, data: Data()))),
            ("int64Maximum", .int64(.max)),
            ("int32Maximum", .int32(.max)),
            ("doubleMaximum", .double(.greatestFiniteMagnitude)),
            ("doubleSmallestNormal", .double(.leastNormalMagnitude)),
            ("doubleLarge", .double(1e16)),
            ("doubleSmall", .double(2.5e-5)),
            ("doubleNegative", .double(-1.5)),
            ("regexBackquote", .regex(BSONRegex(pattern: "a`b\\d", options: ""))),
            ("regexQuotes", .regex(BSONRegex(pattern: "\"x\" 'y'", options: "m"))),
            ("codeLines", .javascript("function () {\n  return \"x\";\n}")),
            ("scopeNested", .javascriptWithScope(code: "x", scope: ["a": .document(["b": .array([.int32(1), .document([:])])])])),
            ("emptyScope", .javascriptWithScope(code: "y", scope: [:])),
            ("symbolQuotes", .symbol("it's \"s\"")),
            ("pointerOdd", .dbPointer(namespace: "sh\"op.or`ders", id: id)),
        ])
        let nested = document([("$or", .array([
            .document(["status": .document(["$in": .array(["shipped", "delivered", "returned", "cancelled", "pending", "processing"].map(BSONValue.string))])]),
            .document(["$and": .array([
                .document(["total": .document(["$gte": .int32(100)])]),
                .document(["total": .document(["$lt": .double(1000.5)])]),
                .document(["items": .document(["$elemMatch": .document([
                    "sku": .regex(BSONRegex(pattern: "^PUG-\\d{4}$", options: "i")), "qty": .document(["$gt": .int64(5)]),
                ])])]),
            ])]),
            .document(["tags": .array([.array([.string("a"), .string("b")]), .array([])])]),
        ]))])
        let repeated = BSONDocument(elements: [
            BSONElement(key: "a", value: .int32(1)), BSONElement(key: "a", value: .int32(2)),
            BSONElement(key: "b", value: .document(BSONDocument(elements: [BSONElement(key: "c", value: .null), BSONElement(key: "c", value: .bool(false))]))),
        ])
        let numericKeys = document([
            ("0", .string("zero")), ("1", .string("one")),
            ("nested", .document(["0": .int32(1), "1": .int32(2)])),
            ("empty", .document([:])),
            ("list", .array([.document([:]), .document(["0": .null])])),
        ])
        let everyCollationField: BSONDocument = [
            "locale": .string("fr"), "caseLevel": .bool(true), "caseFirst": .string("upper"), "strength": .int64(3), "numericOrdering": .bool(true),
            "alternate": .string("shifted"), "maxVariable": .string("space"), "normalization": .bool(false), "backwards": .bool(true),
            "colour": .string("blue"),
        ]
        let oddNamespace = CollectionNamespace(database: "shop \"main\"", collection: "orders' \\ \u{1F4E6}")
        let comment = "line\nbreak \"quoted\" 'single' \\ $x #{y} \u{2028}"
        let cases: [(String, QueryCodeInput, String?)] = [
            ("simple-find", QueryCodeFixtures.simpleFind, nil),
            ("find-every-option", QueryCodeFixtures.findWithEveryOption, nil),
            ("aggregate-every-option", QueryCodeFixtures.aggregateWithOptions, nil),
            ("every-type", find(everyType), nil),
            ("every-type-in-array", find(["values": .array(QueryCodeFixtures.typeValues.map(\.1))]), nil),
            ("every-type-in-pipeline", .aggregate(orders, pipeline: [["$match": .document(everyType)], ["$limit": .int64(5)]], options: AggregateOptions()), nil),
            ("strings", .find(oddNamespace, QuerySpec(filter: strings, comment: comment)), "mongodb://pug:p%40ss@db.example.com:27017/?appName=a\"b'c\\d&tls=true"),
            ("edge-values", find(edges), nil),
            ("edge-values-in-array", find(["values": .array(edges.map(\.value))]), nil),
            ("empty-filter-time-limit", .find(orders, QuerySpec(maxTimeMS: 250)), nil),
            ("empty-pipeline", .aggregate(orders, pipeline: [], options: AggregateOptions()), nil),
            ("find-without-shared-options", .find(orders, QuerySpec(filter: ["a": .int32(1)], projection: ["_id": .int32(0)], sort: ["a": .int32(1)], skip: 5, limit: 1)), nil),
            ("find-collation-every-field", .find(orders, QuerySpec(filter: [:], hint: .indexName("status_1"), collation: everyCollationField, allowDiskUse: false)), nil),
            ("aggregate-key-pattern-hint", .aggregate(orders, pipeline: [["$match": .document(["a": .int32(1)])]], options: AggregateOptions(
                allowDiskUse: false, collation: everyCollationField, hint: .keyPattern(["a": .int32(1), "b": .int32(-1)]), maxTimeMS: 1, comment: comment)), nil),
            ("repeated-names", find(repeated), nil),
            ("numeric-keys", find(numericKeys), nil),
            ("nested", find(nested), nil),
            ("empty-name", find(["": .int32(1), "a": .document(["": .int32(2)])]), nil),
            // UUID binaries of other lengths than 16 bytes, against a server on this machine.
            ("uuid-lengths", find(document([
                ("uuidShort", .binary(BSONBinary(subtype: 4, data: Data([1, 2, 3])))),
                ("uuidOldShort", .binary(BSONBinary(subtype: 3, data: Data([1, 2, 3])))),
                ("uuidLong", .binary(BSONBinary(subtype: 4, data: Data((0..<17).map { UInt8($0) })))),
                ("uuidEmpty", .binary(BSONBinary(subtype: 4, data: Data()))),
                ("uuid", .binary(BSONBinary(subtype: 4, data: sixteen))),
            ])), "mongodb://127.0.0.1:27017"),
        ]
        return cases.map { name, input, uri in
            (name, { @Sendable language in QueryCode.generate(input, language: QueryCodeLanguage(rawValue: language)!, connectionString: uri) })
        }
    }()

    // MARK: PostgreSQL

    static let postgreSQL: [Case] = {
        let select = """
            SELECT o.id, o."Total" AS total, 'it''s 100%' AS note
            FROM orders o -- the "orders" table
            WHERE o.total > $1 AND o.status = $2
              AND o.tags ? 'gift'
            """
        let tricky = "SELECT E'C:\\\\temp' AS path, '`tick` ${x} \"\"\" %s' AS marks, $$body ? $1$$ AS body\r\nSQL;\nFROM t WHERE a = $1 AND b = $1 OR c = $3 \u{2028}"
        func profile(_ auth: PostgresAuthMethod, _ sslMode: PostgresSSLMode, host: String = "db.example.com", port: Int = 5433, database: String = "shop",
                     user: String = "app") -> PostgresProfile {
            PostgresProfile(name: "Shop", hosts: [PostgresHost(host: host, port: port)], database: database, username: user, auth: auth, sslMode: sslMode)
        }
        let cases: [(String, String, [String?], PostgresProfile)] = [
            ("select-verify-full", select, ["10", nil], profile(.password, .verifyFull)),
            ("tricky-require", tricky, ["it's \"quoted\"\nline", "C:\\temp", "\u{200B}"], profile(.password, .require, host: "::1", database: "my db's; x", user: "o'brien")),
            ("update-disable", "UPDATE orders SET seen = true", [], profile(.none, .disable, user: "")),
            ("insert-allow", "INSERT INTO t (a) VALUES ($1) RETURNING id;", ["5"], profile(.kerberos, .allow)),
            // IAM over prefer: as PuggleDB sends a token only over TLS, the programs use require in its place, and say so.
            ("select-prefer-iam", "SELECT now()", [], profile(.awsIAM, .prefer)),
            // An RDS endpoint typed in mixed case: the Go, PHP and C# programs' tokens, made with example keys and no network,
            // were checked against PuggleDB's for the same inputs and second (the same signature); `QueryCodeIAMTokenTests`
            // checks the other languages' tokens the same way.
            ("iam-rds", "SELECT current_user", [], profile(.awsIAM, .require, host: "MyDB.abc123xyz.US-West-2.rds.amazonaws.com", port: 5432,
                                                           database: "postgres", user: "o'neil")),
            ("select-verify-ca", "SELECT $1::int, $3", [nil], profile(.clientCertificate, .verifyCA)),
            // Against a server on this machine, signed in as postgres with the password in PGPASSWORD: a `?`, a `$1` and a
            // quote inside dollar-quoted strings, and array slices, one of which reads like a `:name` placeholder.
            ("dollar-quoted-mark", "SELECT $$body ? $1$$ AS body, $q$it's: ?$q$ AS tagged, $1::text AS value, $2::int AS second, "
                + "(ARRAY[1, 2, 3])[2:3] AS slice, (ARRAY[1, 2, 3])[:2] AS head",
             ["x", nil], profile(.password, .disable, host: "127.0.0.1", port: 5432, database: "postgres", user: "postgres")),
            // The same server: a backslash right before a quote, which PDO before PHP 8.4 reads as an escape: in a string, in
            // ESCAPE '\', in a string continued on the next line, in a national string, in a quoted name, in a U&'…' string and a
            // U&"…" name with UESCAPE '!' (and in U&'…' strings with UESCAPE E'!' and $$!$$, as PostgreSQL 13 and later take),
            // and in UESCAPE '\' itself, with parameters and strings after them.
            ("backslash-strings", "SELECT 'C:\\' AS path, $1::text AS value, 'x_y' LIKE 'x\\_y' ESCAPE '\\' AS liked, 'it\\''s' AS quoted,\n"
                + "  'one\\'\n  -- continued\n  'two\\' AS joined, N'n\\' AS national, U&'C:\\' UESCAPE '!' AS unicode_path, U&'d\\0061t' UESCAPE '\\' AS unicode_data,\n"
                + "  U&'D:\\' UESCAPE E'!' AS unicode_e_path, U&'E:\\' UESCAPE $$!$$ AS unicode_dollar_path,\n"
                + "  t.\"w\\\" AS name, t.U&\"w\\\" UESCAPE '!' AS unicode_name, $2::int AS second, 'end' AS last\n"
                + "FROM (VALUES ('n')) AS t (\"w\\\")",
             ["x", "7"], profile(.password, .disable, host: "127.0.0.1", port: 5432, database: "postgres", user: "postgres")),
        ]
        return cases.map { name, sql, values, profile in
            (name, { @Sendable language in
                PGQueryCode.generate(sql: sql, parameters: values, profile: profile, database: "", language: PGQueryCode.Language(rawValue: language)!)
            })
        }
    }()

    // MARK: Redis

    static let redis: [Case] = {
        let plain = RedisProfile(hosts: [RedisHost(host: "localhost")])
        let full = RedisProfile(name: "Cache", hosts: [RedisHost(host: "cache.example.com", port: 6380)], username: "app", database: 2,
                                tls: TLSSettings(isEnabled: true, allowsInvalidCertificates: true), tlsServerName: "redis.example.com")
        let verified = RedisProfile(hosts: [RedisHost(host: "cache.example.com", port: 6380)], tls: TLSSettings(isEnabled: true))
        let cluster = RedisProfile(deployment: .cluster, hosts: [RedisHost(host: "::1", port: 7000)], username: "o'brien \"x\"")
        let sentinel = RedisProfile(deployment: .sentinel, hosts: [RedisHost(host: "sentinel.example.com", port: 26379)], database: 3)
        let script = "SET greeting \"hello \\\"pug\\\"\"\n3 INCR visits\nSET bin \"\\xff\\x00#{$x}\"\nSELECT 4\nMULTI\nBLPOP jobs 5\nEXEC"
        let strings = "SET \"a b\" \"line\\nbreak\\ttab\"\nSET k \"?> <?php echo $x; ${y} {$z}\"\nSET k2 'back\\\\slash `tick` \"q\"'\n"
            + "HSET h f1 \"caf\u{E9} \u{1F4E6}\" f2 \"\\x00\\x01\"\nGET \"\"\nECHO \"*/ /* -- # %s %v\""
        let special = "SELECT abc\nWATCH k\nUNWATCH\nDISCARD\nBRPOP q 0\nXREAD BLOCK 0 STREAMS s $\n100 INCR n\nSELECT 0"
        let cases: [(String, String, RedisProfile, Int?, RedisNode?)] = [
            ("plain", "SET greeting hello\nGET greeting", plain, nil, nil),
            ("tls-every-setting", script, full, nil, nil),
            ("tls-verified", script, verified, 5, nil),
            ("cluster", strings, cluster, nil, nil),
            ("sentinel-hosts", special, sentinel, nil, nil),
            ("sentinel-primary", special, sentinel, nil, RedisNode(host: "10.0.0.5", port: 6379)),
            ("empty", "", plain, nil, nil),
            ("nothing-sent-in-csharp", "MULTI\nSELECT 1\nBLPOP q 0\nEXEC", plain, nil, nil),
        ]
        return cases.map { name, text, profile, database, node in
            (name, { @Sendable language in
                RedisQueryCode.generate(RedisScript(text), profile: profile, database: database, node: node, language: RedisQueryCode.Language(rawValue: language)!)
            })
        }
    }()

    // MARK: SQL Server

    static let sqlServer: [Case] = {
        let select = """
            SELECT o.id, o.[Total] AS total, N'it''s 100%' AS note
            FROM dbo.orders AS o -- the "orders" table
            WHERE o.total > @minimum AND o.status = @Status
              AND o.note LIKE '50%'
            """
        let selectValues = [RelationalParameter(name: "@minimum", value: "10"), RelationalParameter(name: "status", value: nil)]
        let tricky = "SELECT 'C:\\temp' AS path, '`tick` ${x} \"\"\" %s' AS marks\r\nSQL;\nFROM t WHERE a = @a AND b = @A OR c = @c \u{2028}"
        let trickyValues = [RelationalParameter(name: "@a", value: "it's \"quoted\"\nline"), RelationalParameter(name: "@c", value: "\u{200B}\\")]
        let update = "UPDATE dbo.orders SET seen = 1 WHERE id = @id OR parent = @ID;"
        let updateValues = [RelationalParameter(name: "@id", value: "7")]
        let exec = "EXEC dbo.report @from, @to"
        let execValues = [RelationalParameter(name: "@from", value: "2026-01-01"), RelationalParameter(name: "@to", value: nil)]
        func profile(_ authentication: SQLServerAuthentication, kind: DatabaseKind = .sqlServer, host: String = "sql.example.com", port: Int? = 1433,
                     instance: String? = nil, database: String = "shop", encryption: SQLServerEncryption = .mandatory, trust: Bool = false,
                     certificateName: String? = nil, readOnly: Bool = false, multiSubnet: Bool = false) -> SQLServerProfile {
            SQLServerProfile(name: "Shop", kind: kind, host: host, port: port, instanceName: instance, database: database, authentication: authentication,
                             encryption: encryption, trustServerCertificate: trust, hostNameInCertificate: certificateName,
                             applicationIntent: readOnly ? .readOnly : .readWrite, multiSubnetFailover: multiSubnet)
        }
        let azure = "pug.database.windows.net"
        let cases: [(String, String, [RelationalParameter], SQLServerProfile)] = [
            ("sql-login", select, selectValues, profile(.sqlLogin(user: "sa"))),
            ("sql-login-from-environment", update, updateValues, profile(.sqlLogin(user: ""), port: nil, encryption: .optional, trust: true)),
            ("windows-domain-instance", select, selectValues, profile(.windows(user: "jane", domain: "CORP"), port: nil, instance: "SQLEXPRESS", readOnly: true,
                                                                      multiSubnet: true)),
            ("windows-no-domain", exec, execValues, profile(.windows(user: "jane", domain: ""), port: 1434, trust: true)),
            ("kerberos-principal", select, selectValues, profile(.kerberos(principal: "jane@CORP.EXAMPLE.COM"), certificateName: "sql.corp.example.com")),
            ("kerberos-default-instance", update, updateValues, profile(.kerberos(principal: nil), port: nil, instance: "SALES")),
            ("entra-interactive", select, selectValues, profile(.entraInteractive(loginHint: "jane@example.com"), kind: .azureSQL, host: azure, encryption: .strict,
                                                                certificateName: "*.database.windows.net")),
            ("entra-interactive-no-hint", exec, execValues, profile(.entraInteractive(loginHint: nil), kind: .azureSQL, host: azure)),
            ("entra-device-code", select, selectValues, profile(.entraDeviceCode, kind: .azureSQL, host: azure, readOnly: true)),
            ("entra-service-principal", update, updateValues, profile(.entraServicePrincipal(clientID: "11111111-2222-3333-4444-555555555555",
                                                                                              tenantID: "66666666-7777-8888-9999-000000000000"), kind: .azureSQL, host: azure)),
            ("entra-access-token", select, selectValues, profile(.entraAccessToken, kind: .azureSQL, host: azure, encryption: .strict)),
            ("tricky", tricky, trickyValues, profile(.sqlLogin(user: "o'brien \"x\""), host: "::1", database: "my;db{x}=y ")),
            ("batches", "SELECT 1\nGO\nSELECT 2\nGO 2", [], profile(.sqlLogin(user: "sa"), database: "")),
            ("no-parameters", "SELECT name FROM sys.databases", [RelationalParameter(name: "@unused", value: "1")], profile(.sqlLogin(user: "sa"))),
        ]
        return cases.map { name, sql, parameters, profile in
            (name, { @Sendable language in
                SQLServerQueryCode.generate(sql: sql, parameters: parameters, profile: profile, database: "", language: SQLServerQueryCode.Language(rawValue: language)!)
            })
        }
    }()

    // MARK: MySQL and Aurora MySQL

    private static let mySQLSelect = "SELECT id, name\nFROM orders\nWHERE total > ? AND name LIKE '50%' AND note = '?';"
    private static let mySQLTricky = "SELECT `order id`, 'C:\\\\temp', \"q\" -- it's\nFROM `my``table`\nWHERE x = ? AND y LIKE '%${z}%' \"\"\"\r\nSQL;\nAND z = ? \u{2028}"
    private static let mySQLUpdate = "UPDATE orders SET total = 0 WHERE id = ?"
    private static let mySQLCall = "CALL report(?, ?)"
    static let rdsHost = "puggledb-test.c0ffee123abc.us-east-1.rds.amazonaws.com"
    private static let secretARN = "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-abc"

    private static func mySQLCases(_ cases: [(String, String, [String?], MySQLProfile)]) -> [Case] {
        cases.map { name, sql, values, profile in
            (name, { @Sendable language in
                MySQLQueryCode.generate(sql: sql, parameters: values.map { RelationalParameter(value: $0) }, profile: profile, database: "",
                                        language: MySQLQueryCode.Language(rawValue: language)!)
            })
        }
    }

    private static func mySQLProfile(_ authentication: MySQLAuthentication, _ tls: MySQLTLSMode, _ authorities: MySQLCertificateAuthorities,
                                     kind: DatabaseKind = .mySQL, host: String = rdsHost, database: String = "shop") -> MySQLProfile {
        MySQLProfile(name: "Shop", kind: kind, host: host, database: database, authentication: authentication, tlsMode: tls,
                     certificateAuthorities: authorities)
    }

    static let mySQL: [Case] = {
        let custom = MySQLCertificateAuthorities.custom(CACertificate(fileName: "company-ca.pem", pem: "-----BEGIN CERTIFICATE-----"))
        var settings = mySQLProfile(.password(user: "admin"), .verifyIdentity, .amazonRDS)
        settings.sessionTimeZone = "+02:00"
        settings.sqlMode = "STRICT_TRANS_TABLES,NO_BACKSLASH_ESCAPES"
        var notes = mySQLProfile(.password(user: "admin"), .verifyIdentity, .system, host: "db.example.com")
        notes.transport = .ssh
        notes.ssh = SSHSettings(host: "bastion.example.com", username: "pug")
        notes.tls.usesClientCertificate = true
        notes.initStatements = "SET @x = 1"
        return mySQLCases([
            ("password-verify-identity-rds", mySQLSelect, ["10"], settings),
            ("password-verify-ca-custom", mySQLSelect, ["10"], mySQLProfile(.password(user: "admin"), .verifyCA, custom, host: "db.example.com")),
            ("password-verify-ca-system", mySQLUpdate, [nil], mySQLProfile(.password(user: "admin"), .verifyCA, .system, host: "db.example.com")),
            ("password-verify-identity-system", mySQLCall, ["2026-01-01", "2026-12-31"], mySQLProfile(.password(user: "admin"), .verifyIdentity, .system,
                                                                                                      host: "db.example.com")),
            ("password-required-no-database", mySQLSelect, ["10"], mySQLProfile(.password(user: "admin"), .required, .system, host: "db.example.com", database: "")),
            ("password-required-custom-ca", mySQLSelect, ["10"], mySQLProfile(.password(user: "admin"), .required, custom, host: "db.example.com")),
            ("password-preferred", mySQLSelect, ["10"], mySQLProfile(.password(user: "admin"), .preferred, .system, host: "db.example.com")),
            ("password-disabled", mySQLUpdate, [nil], mySQLProfile(.password(user: "admin"), .disabled, .system, host: "db.example.com")),
            ("iam-verify-identity", mySQLSelect, ["10"], mySQLProfile(.awsIAM(user: "jane_iam"), .verifyIdentity, .amazonRDS)),
            ("iam-verify-ca-custom", mySQLUpdate, [nil], mySQLProfile(.awsIAM(user: "jane_iam"), .verifyCA, custom)),
            // IAM over Disabled: as PuggleDB sends a token only over TLS, the programs use Required in its place, and say so.
            // `QueryCodeIAMTokenTests` checks the tokens this case's programs make.
            ("iam-disabled", mySQLSelect, ["10"], mySQLProfile(.awsIAM(user: "jane_iam"), .disabled, .amazonRDS)),
            ("secrets-verify-ca", mySQLCall, ["a", nil], mySQLProfile(.secretsManager(secretID: secretARN), .verifyCA, .amazonRDS)),
            ("secrets-required", mySQLSelect, ["10"], mySQLProfile(.secretsManager(secretID: secretARN), .required, .system)),
            ("notes", mySQLSelect, [], notes),
            ("tricky", mySQLTricky, ["line\nbreak\u{200B}\"'\\", nil], mySQLProfile(.password(user: "o'brien \"x\""), .verifyIdentity, custom, host: "::1",
                                                                                       database: "shop;host=evil")),
        ])
    }()

    static let aurora: [Case] = {
        let cluster = "puggledb-test.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com"
        var iam = mySQLProfile(.awsIAM(user: "jane_iam"), .verifyIdentity, .amazonRDS, kind: .auroraMySQL, host: cluster)
        iam.aws = MySQLAWSSettings(region: "eu-west-1")
        var secret = mySQLProfile(.secretsManager(secretID: secretARN), .verifyCA, .amazonRDS, kind: .auroraMySQL, host: cluster)
        secret.aws = MySQLAWSSettings(region: "eu-west-1")
        return mySQLCases([
            ("aurora-iam", mySQLSelect, ["10"], iam),
            ("aurora-secret", mySQLUpdate, [nil], secret),
            ("aurora-password", mySQLCall, ["a", "b"], mySQLProfile(.password(user: "admin"), .required, .amazonRDS, kind: .auroraMySQL, host: cluster)),
        ])
    }()

    // MARK: MariaDB

    static let mariaDB: [Case] = {
        let custom = MySQLCertificateAuthorities.custom(CACertificate(fileName: "company-ca.pem", pem: "-----BEGIN CERTIFICATE-----"))
        func profile(_ authentication: MySQLAuthentication, _ tls: MySQLTLSMode, _ authorities: MySQLCertificateAuthorities,
                     host: String = "maria.example.com", database: String = "shop") -> MySQLProfile {
            mySQLProfile(authentication, tls, authorities, kind: .mariaDB, host: host, database: database)
        }
        return mySQLCases([
            ("password-verify-identity-system", mySQLSelect, ["10"], profile(.password(user: "admin"), .verifyIdentity, .system)),
            ("password-verify-ca-custom", mySQLUpdate, [nil], profile(.password(user: "admin"), .verifyCA, custom)),
            ("password-required", mySQLCall, ["2026-01-01", "2026-12-31"], profile(.password(user: "admin"), .required, .system)),
            ("password-preferred", mySQLSelect, ["10"], profile(.password(user: "admin"), .preferred, .system, database: "")),
            ("password-disabled", mySQLUpdate, [nil], profile(.password(user: "admin"), .disabled, .system)),
            ("returning", "DELETE FROM orders WHERE id = ? RETURNING id, total", ["7"], profile(.password(user: "admin"), .verifyIdentity, .system)),
            ("rds-iam", mySQLSelect, ["10"], profile(.awsIAM(user: "jane_iam"), .verifyIdentity, .amazonRDS,
                                                     host: "shop.c0ffee123abc.us-east-1.rds.amazonaws.com")),
            ("tricky", mySQLTricky, ["line\nbreak\u{200B}\"'\\", nil], profile(.password(user: "o'brien \"x\""), .verifyIdentity, custom, host: "::1",
                                                                                  database: "shop;host=evil")),
        ])
    }()

    // MARK: SQLite

    static let sqlite: [Case] = {
        let integer = RelationalColumnType(name: "INTEGER", category: .integer)
        let real = RelationalColumnType(name: "REAL", category: .floatingPoint)
        let blob = RelationalColumnType(name: "BLOB", category: .binary)
        let attachment = SQLiteAttachment(schemaName: "archive", path: "/tmp/old data.sqlite", isReadOnly: true)
        let cases: [(String, String, [RelationalParameter], SQLiteProfile)] = [
            ("select-typed", "SELECT id, name FROM orders WHERE id = ? AND customer = :customer AND total > ?3 AND photo = ?4",
             [RelationalParameter(value: "7", type: integer), RelationalParameter(name: ":customer", value: "Oslo"),
              RelationalParameter(value: "1.5", type: real), RelationalParameter(value: "0x00FF", type: blob)],
             SQLiteProfile(path: "/Users/pug/shop.sqlite")),
            ("update-null", "UPDATE orders SET note = ? WHERE id = ?", [RelationalParameter(value: nil), RelationalParameter(value: "3", type: integer)],
             SQLiteProfile(path: "/Users/pug/shop.sqlite", enforcesForeignKeys: false, busyTimeoutMilliseconds: 0)),
            ("read-only-attached", "SELECT * FROM archive.orders WHERE id = @id", [RelationalParameter(name: "@id", value: "9", type: integer)],
             SQLiteProfile(path: "/Users/pug/my shop.sqlite", isReadOnly: true, busyTimeoutMilliseconds: 2500, attachments: [attachment])),
            ("immutable", "PRAGMA table_info(orders)", [], SQLiteProfile(path: "/Users/pug/shop.sqlite", isImmutable: true)),
            ("returning", "INSERT INTO orders (name) VALUES (?) RETURNING id", [RelationalParameter(value: "Biscuits")],
             SQLiteProfile(path: "/Users/pug/shop.sqlite")),
            ("several-missing", "UPDATE orders SET total = ?; SELECT ?;", [], SQLiteProfile(path: "/Users/pug/shop.sqlite")),
            ("tricky", "SELECT 'C:\\temp', \"q\" -- it's\nFROM \"my\"\"table\" WHERE x = ? AND y LIKE '%${z}%' AND \"\"\"\" = 1\r\nAND z = $z \u{2028}",
             [RelationalParameter(value: "line\nbreak\u{200B}\"'\\"), RelationalParameter(name: "$z", value: nil)],
             SQLiteProfile(path: "/Users/o'brien \"x\"/shop;mode=ro.sqlite")),
        ]
        return cases.map { name, sql, parameters, profile in
            (name, { @Sendable language in
                SQLiteQueryCode.generate(sql: sql, parameters: parameters, profile: profile, language: SQLiteQueryCode.Language(rawValue: language)!)
            })
        }
    }()

    // MARK: Snowflake

    static let snowflake: [Case] = {
        let select = """
            SELECT o.id, o."Total" AS total, 'it''s 100%' AS note
            FROM shop.public.orders o -- the "orders" table
            WHERE o.total > ? AND o.status = ?
            """
        // `:N` binds out of order and used twice; a `?` and a `:1` in a string, a $$ string and a comment aren't binds.
        let numbered = "SELECT :2 AS second, :1 AS first, :2 AS again, '?' AS mark, $$it's ? and :1$$ AS body -- ? :1\nFROM orders"
        // Backslash escapes, quoted names with doubled quotes, marks other languages read in strings, `\r\n`, U+2028, a tab,
        // and a `:name` bind between `?` binds, the last given no value.
        let tricky = "SELECT 'C:\\\\temp' AS path, 'it\\'s' AS escaped, '`tick` ${x} {$y} #{z} \"\"\" %s %v' AS marks, \"my \"\"odd\"\" column\"\r\n"
            + "FROM \"my\"\"table\" /* ? :1 */ WHERE x = ? AND y LIKE '%?%'\u{2028}AND z = :name\tAND w = ?"
        // Two statements: the programs run the first.
        let several = "UPDATE orders SET seen = TRUE WHERE id = ?;\nSELECT COUNT(*) FROM orders WHERE seen = ?;\n"
        // One statement each: a Scripting block (its `:total` isn't a bind), and a procedure with a $$ body.
        let block = "DECLARE\n  total NUMBER DEFAULT 0;\nBEGIN\n  SELECT COUNT(*) INTO :total FROM orders WHERE note = 'it''s; done';\n  RETURN total;\nEND;"
        let procedure = "CREATE OR REPLACE PROCEDURE shop.public.touch(id NUMBER)\nRETURNS VARCHAR\nLANGUAGE SQL\nAS\n$$\nBEGIN\n"
            + "  UPDATE orders SET seen = TRUE WHERE id = :id;\n  RETURN 'it''s done; ? :1';\nEND;\n$$;"
        func profile(_ authentication: SnowflakeAuthentication, account: String = "myorg-shop", host: String = "", port: Int = 443, user: String = "ALICE",
                     role: String = "ANALYST", warehouse: String = "REPORTING_WH", database: String = "SHOP", schema: String = "PUBLIC") -> SnowflakeProfile {
            SnowflakeProfile(name: "Shop", account: account, host: host, port: port, user: user, authentication: authentication, role: role,
                             warehouse: warehouse, database: database, schema: schema)
        }
        // Reached through an SSH tunnel and a proxy, or a proxy alone: noted. Plain HTTP to a stand-in on this Mac: used.
        var tunneled = profile(.passwordWithMFA(.push))
        tunneled.transport = .ssh
        tunneled.ssh = SSHSettings(host: "bastion.example.com", username: "pug")
        tunneled.proxy = ProxySettings(kind: .socks5, host: "proxy.example.com")
        var proxied = profile(.programmaticAccessToken)
        proxied.proxy = ProxySettings(kind: .httpConnect, host: "proxy.example.com", port: 3128, username: "pug")
        var local = profile(.password, account: "test", host: "127.0.0.1", port: 16461, role: "", warehouse: "")
        local.usesTLS = false
        let cases: [(String, String, [String?], SnowflakeProfile)] = [
            ("password", select, ["10", nil], profile(.password)),
            ("mfa-push", numbered, ["a", "b"], profile(.passwordWithMFA(.push))),
            ("mfa-passcode", "UPDATE orders SET note = ? WHERE id = ?", ["shipped"], profile(.passwordWithMFA(.passcode))),
            ("key-pair-privatelink", select, ["10", "open"], profile(.keyPair(keyFileName: "rsa_key.p8"),
                                                                     host: "myorg-shop.privatelink.snowflakecomputing.com")),
            // A legacy account locator, starting in the user's own role, warehouse, database and schema.
            ("key-pair-locator", "SHOW TABLES", [], profile(.keyPair(keyFileName: nil), account: "xy12345.us-east-2.aws", role: "", warehouse: "",
                                                            database: "", schema: "")),
            ("token-host-port", procedure, [], profile(.programmaticAccessToken, host: "snowflake.example.com", port: 8443)),
            ("browser-sso", block, [], profile(.browserSSO)),
            ("oauth-browser", several, ["7", "true"], profile(.oauth(SnowflakeOAuthSettings(provider: .external, clientID: "puggledb")))),
            ("oauth-access-token", select, ["10", nil], profile(.oauthAccessToken, host: "myorg-shop.snowflakecomputing.cn", database: "")),
            // Names with a `;` stay one value in PHP's DSN.
            ("tricky", tricky, ["line\nbreak\u{200B}\"'\\ $x {$y} ${z}", nil], profile(.password, user: "o'brien \"x\"", role: "Data \"Eng\"",
                                                                                     warehouse: "wh's", database: "shop;host=evil", schema: "my schema;x")),
            ("ssh-and-proxy", select, ["10", nil], tunneled),
            ("http-proxy", numbered, ["a", "b"], proxied),
            ("plain-http-local", select, ["10", "open"], local),
        ]
        return cases.map { name, sql, values, profile in
            (name, { @Sendable language in
                SnowflakeQueryCode.generate(sql: sql, parameters: values.map { RelationalParameter(value: $0) }, profile: profile,
                                            language: SnowflakeQueryCode.Language(rawValue: language)!)
            })
        }
    }()
}

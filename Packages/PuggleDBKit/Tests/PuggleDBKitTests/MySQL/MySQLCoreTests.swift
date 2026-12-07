import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s core types: the profile and its coding, the server’s facts and version gates, session settings, errors, wire
/// types and the dialect’s capabilities.
@Suite("MySQL core", .timeLimit(.minutes(1)))
struct MySQLCoreTests {
    static let clusterHost = "puggledb-test.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com"

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    // MARK: Profiles

    @Test("An Aurora profile verifies the server’s identity against the Amazon RDS roots and gets AWS settings in the host’s region: catches Aurora connecting without TLS checks")
    func auroraDefaults() {
        let aurora = MySQLProfile(kind: .auroraMySQL, host: Self.clusterHost)
        #expect(aurora.kind == .auroraMySQL && aurora.tlsMode == .verifyIdentity && aurora.certificateAuthorities == .amazonRDS)
        #expect(aurora.aws?.region == "eu-west-1" && aurora.aws?.endpoint == .manual)
        #expect(MySQLProfile(kind: .auroraMySQL, host: "10.0.0.5").aws?.region == "us-east-1")
        let mysql = MySQLProfile(host: "db.example.com")
        #expect(mysql.kind == .mySQL && mysql.tlsMode == .preferred && mysql.certificateAuthorities == .system && mysql.aws == nil)
        #expect(MySQLProfile(kind: .postgreSQL).kind == .mySQL)
        #expect(mysql.effectivePort == 3306 && mysql.applicationName == "PuggleDB" && mysql.allowsLocalFiles && !mysql.showsSystemDatabases)
    }

    @Test("A profile with every setting survives coding unchanged: catches a field that’s never saved")
    func profileRoundTrip() throws {
        var profile = MySQLProfile(name: "Aurora prod", color: .red, kind: .auroraMySQL, host: Self.clusterHost, port: 3307, database: "shop",
                                   showsAllDatabases: false, showsSystemDatabases: true, authentication: .secretsManager(secretID: "rds!cluster-1234"),
                                   tlsMode: .verifyCA, certificateAuthorities: .custom(CACertificate(fileName: "eu-west-1-bundle.pem", pem: "PEM")),
                                   tls: TLSSettings(usesClientCertificate: true), transport: .ssh, ssh: SSHSettings(host: "bastion", username: "ec2-user"),
                                   applicationName: "Reports", connectTimeoutSeconds: 60, commandTimeoutSeconds: 30, sessionTimeZone: "+00:00",
                                   sqlMode: "ANSI_QUOTES", allowsLocalFiles: false, initStatements: "SET NAMES utf8mb4", environment: .production,
                                   isReadOnly: true, lastConnectedAt: Date(timeIntervalSince1970: 1_800_000_000), extraParameters: ["connectAttrs": "x"])
        profile.aws = MySQLAWSSettings(region: "eu-west-1", credentials: .environment, clusterIdentifier: "puggledb-test",
                                       clusterResourceID: "cluster-ABC", endpoint: .custom(name: "puggledb-analytics"), managedSecretARN: "arn:secret")
        #expect(try roundTrip(profile) == profile)
        for authentication in [MySQLAuthentication.password(user: "admin"), .awsIAM(user: "jane_iam"), .secretsManager(secretID: "arn")] {
            #expect(try roundTrip(authentication) == authentication)
        }
        for choice in [AuroraEndpointChoice.writer, .reader, .custom(name: "a"), .instance(id: "i-1"), .manual] {
            #expect(try roundTrip(choice) == choice)
        }
        for source in [MySQLAWSCredentialSource.accessKey(accessKeyID: "AKIA"), .environment] {
            #expect(try roundTrip(source) == source)
        }
    }

    @Test("A saved profile missing later fields decodes with its kind’s defaults: catches a field added later hiding a connection")
    func sparseProfile() throws {
        let id = ConnectionProfile.ID(UUID())
        let aurora = try JSONDecoder().decode(MySQLProfile.self, from: Data(#"{"id":"\#(id)","kind":"auroramysql","host":"\#(Self.clusterHost)"}"#.utf8))
        #expect(aurora.id == id && aurora.kind == .auroraMySQL && aurora.tlsMode == .verifyIdentity && aurora.aws?.region == "eu-west-1")
        let mysql = try JSONDecoder().decode(MySQLProfile.self, from: Data(#"{"id":"\#(id)"}"#.utf8))
        #expect(mysql.kind == .mySQL && mysql.host == "localhost" && mysql.authentication == .password(user: "") && mysql.aws == nil)
        let settings = try JSONDecoder().decode(MySQLAWSSettings.self, from: Data("{}".utf8))
        #expect(settings == MySQLAWSSettings())
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(MySQLAuthentication.self, from: Data(#"{"kind":"kerberos"}"#.utf8)) }
    }

    @Test("Lists show the port only when it isn’t 3306, and a profile without a name is named for its cluster: catches “:3306” on every row")
    func profileNames() {
        var profile = MySQLProfile(host: "db.example.com", database: "shop")
        #expect(profile.serverDescription == "db.example.com" && profile.suggestedName == "db.example.com/shop")
        profile.port = 3307
        #expect(profile.serverDescription == "db.example.com:3307")
        profile.host = "::1"
        #expect(profile.serverDescription == "[::1]:3307")
        var aurora = MySQLProfile(name: "Pug", kind: .auroraMySQL, host: Self.clusterHost)
        aurora.aws?.clusterIdentifier = "puggledb-test"
        #expect(aurora.suggestedName == "puggledb-test")
        let copy = aurora.duplicate(id: ConnectionProfile.ID(UUID()))
        #expect(copy.name == "Pug copy" && copy.id != aurora.id && copy.lastConnectedAt == nil)
    }

    @Test("Each sign-in says whether it needs a password or AWS keys: catches IAM asking for a password")
    func authenticationFacts() {
        #expect(MySQLAuthentication.password(user: "admin").usesPassword && !MySQLAuthentication.password(user: "admin").usesAWS)
        #expect(!MySQLAuthentication.awsIAM(user: "jane").usesPassword && MySQLAuthentication.awsIAM(user: "jane").usesAWS)
        #expect(MySQLAuthentication.secretsManager(secretID: "s").usesAWS && MySQLAuthentication.secretsManager(secretID: "s").userName == nil)
        #expect(MySQLAuthentication.awsIAM(user: "jane").userName == "jane" && MySQLAuthentication.awsIAM(user: "jane").displayName == "AWS IAM")
        #expect(MySQLTLSMode.verifyIdentity.verifiesHostName && MySQLTLSMode.verifyCA.verifiesCertificate && !MySQLTLSMode.verifyCA.verifiesHostName)
        #expect(MySQLTLSMode.required.requiresTLS && !MySQLTLSMode.preferred.requiresTLS && MySQLTLSMode.verifyCA.sslModeName == "VERIFY_CA")
    }

    @Test("AWS keys come from the keychain or the environment, and each missing piece is a sentence: catches signing with an empty secret key")
    func resolveCredentials() throws {
        let keys = MySQLAWSSettings(credentials: .accessKey(accessKeyID: " AKIAPUGGLEDBTEST0001 "))
        let secrets = ConnectionSecrets(awsSessionToken: "", awsSecretAccessKey: "secret")
        #expect(try keys.resolveCredentials(secrets: secrets, environment: [:]) == AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "secret"))
        #expect(throws: DatabaseError.configuration(message: "Enter the secret access key for AKIA… in the connection’s AWS settings.")) {
            try keys.resolveCredentials(secrets: ConnectionSecrets(), environment: [:])
        }
        #expect(throws: DatabaseError.configuration(message: "Enter the AWS access key ID in the connection’s AWS settings.")) {
            try MySQLAWSSettings().resolveCredentials(secrets: secrets, environment: [:])
        }
        let environment = MySQLAWSSettings(credentials: .environment)
        let found = try environment.resolveCredentials(secrets: ConnectionSecrets(), environment: ["AWS_ACCESS_KEY_ID": "ASIA", "AWS_SECRET_ACCESS_KEY": "s",
                                                                                                   "AWS_SESSION_TOKEN": "t"])
        #expect(found.sessionToken == "t")
        #expect(throws: DatabaseError.self) { try environment.resolveCredentials(secrets: ConnectionSecrets(), environment: [:]) }
    }

    @Test("The AWS secret access key is a keychain secret of its own and never printed: catches the key lost on save or shown in a log")
    func secretAccessKey() {
        var secrets = ConnectionSecrets(password: "db-password")
        secrets[.awsSecretAccessKey] = Data("zebra-secret".utf8)
        #expect(secrets.awsSecretAccessKey == "zebra-secret" && secrets.password == "db-password")
        #expect(secrets[.awsSecretAccessKey] == Data("zebra-secret".utf8) && SecretKind.allCases.contains(.awsSecretAccessKey))
        #expect(!String(describing: secrets).contains("zebra") && String(describing: secrets).contains("awsSecretAccessKey: ****"))
    }

    // MARK: The server

    @Test("Versions read from any server’s version text and compare by number: catches 8.0.9 sorting after 8.0.16")
    func versions() {
        #expect(MySQLVersion("8.0.42-log") == MySQLVersion(major: 8, minor: 0, patch: 42))
        #expect(MySQLVersion("8.0.32-0ubuntu0.22.04.2") == MySQLVersion(major: 8, minor: 0, patch: 32))
        #expect(MySQLVersion("5.5.5-10.11.6-MariaDB") == MySQLVersion(major: 10, minor: 11, patch: 6))
        #expect(MySQLVersion("8.4") == MySQLVersion(major: 8, minor: 4) && MySQLVersion("") == nil && MySQLVersion("v8") == nil)
        #expect(MySQLVersion(major: 8, minor: 0, patch: 9) < MySQLVersion(major: 8, minor: 0, patch: 16) && MySQLVersion(major: 8, minor: 4).description == "8.4.0")
    }

    @Test("Features follow the version, Aurora reports its major line, and MariaDB gets none of MySQL’s gates: catches SHOW SLAVE STATUS sent to 8.4")
    func serverGates() throws {
        let old = MySQLServerInfo(versionString: "8.0.15")
        #expect(!old.supportsCheckConstraints && !old.supportsExplainAnalyze && !old.usesReplicaTerminology && old.supportsFunctionalIndexes)
        let aurora3 = MySQLServerInfo(versionString: "8.0.32", flavor: .auroraMySQL(auroraVersion: "3.05.2"))
        #expect(aurora3.isAurora && aurora3.auroraMajorVersion == 3 && aurora3.usesReplicaTerminology && aurora3.supportsInstantAddDropAnywhere)
        #expect(!aurora3.supportsJSONExplainV2 && aurora3.serverDescription == "Amazon Aurora MySQL 3.05.2 (MySQL 8.0.32)")
        let aurora84 = MySQLServerInfo(versionString: "8.4.7", flavor: .auroraMySQL(auroraVersion: "8.4.7.1"))
        #expect(aurora84.auroraMajorVersion == 8 && aurora84.supportsJSONExplainV2 && aurora84.supportsErrorLogTable)
        let mariaDB = MySQLServerInfo(versionString: "5.5.5-10.11.6-MariaDB", flavor: .mariaDB)
        #expect(mariaDB.version.major == 10 && !mariaDB.supportsCheckConstraints && !mariaDB.usesReplicaTerminology && mariaDB.serverDescription == "MariaDB 10.11.6")
        #expect(MySQLServerInfo(versionString: "8.4.7").serverDescription == "MySQL 8.4.7" && MySQLServerInfo(versionString: "8.4.7").auroraVersion == nil)
        #expect(try roundTrip(aurora84) == aurora84)
        #expect(try roundTrip(mariaDB) == mariaDB)
    }

    @Test("Session settings become SET statements, with nil ones left as the server has them and quotes doubled: catches a time zone breaking out of its literal")
    func sessionOptions() throws {
        #expect(MySQLSessionOptions().setStatements == ["SET autocommit = 1", "SET sql_safe_updates = 0", "SET foreign_key_checks = 1", "SET unique_checks = 1"])
        let options = MySQLSessionOptions(autocommit: false, isolationLevel: .readCommitted, sqlSafeUpdates: true, maxExecutionTimeMs: -5,
                                          foreignKeyChecks: false, uniqueChecks: false, sqlMode: "ANSI", timeZone: #"it's\x"#)
        #expect(options.setStatements == ["SET autocommit = 0", "SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED", "SET sql_safe_updates = 1",
                                          "SET max_execution_time = 0", "SET foreign_key_checks = 0", "SET unique_checks = 0", "SET sql_mode = 'ANSI'",
                                          #"SET time_zone = 'it''s\\x'"#])
        #expect(try roundTrip(options) == options)
        #expect(try JSONDecoder().decode(MySQLSessionOptions.self, from: Data(#"{"autocommit":false}"#.utf8)) == MySQLSessionOptions(autocommit: false))
    }

    @Test("Server errors say what they are: lost connections, read-only refusals, access denied and timeouts by number: catches 1290 retried as a lost connection")
    func serverErrors() {
        let missing = MySQLServerError(code: 1146, sqlState: "42S02", message: "Table 'shop.nope' doesn't exist")
        #expect(missing.serverMessage == RelationalMessage(severity: .error, code: "42S02", number: 1146, message: "Table 'shop.nope' doesn't exist"))
        #expect(missing.errorDescription == "Table 'shop.nope' doesn't exist" && !missing.isTimeout && !missing.isReadOnly)
        #expect(MySQLServerError(code: 3024, message: "timeout").isTimeout && MySQLServerError(code: 1317, message: "x", isTimeout: true).isTimeout)
        #expect([1290, 1792, 1836].allSatisfy { MySQLServerError(code: $0, message: "").isReadOnly })
        #expect([1045, 1044, 1142, 1227].allSatisfy { MySQLServerError(code: $0, message: "").isAccessDenied })
        #expect([2013, 1927, 4031, 1053].allSatisfy { MySQLServerError(code: $0, message: "").isLostConnection })
        #expect(!MySQLServerError(code: 1290, message: "").isLostConnection && MySQLServerError(code: 1205, message: "").sqlState == "HY000")
    }

    @Test("Connecting says what it’s doing in a sentence, waiting for a paused instance in seconds: catches a silent 30-second wake-up")
    func connectProgress() {
        #expect(MySQLConnectProgress.waitingForServer(elapsed: .seconds(20)).sentence == "Waking the database up (20 seconds so far)…")
        #expect(MySQLConnectProgress.connecting(host: "::1", port: 3306).sentence == "Connecting to [::1]:3306…")
        #expect(MySQLConnectProgress.signingIn(user: "admin").sentence == "Signing in as admin…" && MySQLConnectProgress.ready.sentence == "Connected.")
    }

    // MARK: Wire types

    @Test("Field types and flags have MySQL’s byte values, and each type its binary layout: catches a JSON column read as a geometry")
    func wireTypes() {
        let codes: [MySQLFieldType: UInt8] = [.decimal: 0, .tiny: 1, .longLong: 8, .int24: 9, .year: 13, .varchar: 15, .bit: 16, .time2: 19, .typedArray: 20,
                                              .vector: 242, .invalid: 243, .bool: 244, .json: 245, .newDecimal: 246, .enumeration: 247, .set: 248,
                                              .blob: 252, .varString: 253, .string: 254, .geometry: 255]
        #expect(codes.allSatisfy { $0.key.rawValue == $0.value } && Set(MySQLFieldType.allCases.map(\.rawValue)).count == MySQLFieldType.allCases.count)
        #expect(MySQLFieldType.tiny.binaryLayout == .fixed(1) && MySQLFieldType.year.binaryLayout == .fixed(2) && MySQLFieldType.int24.binaryLayout == .fixed(4))
        #expect(MySQLFieldType.double.binaryLayout == .fixed(8) && MySQLFieldType.dateTime.binaryLayout == .lengthByte && MySQLFieldType.time.binaryLayout == .lengthByte)
        #expect(MySQLFieldType.newDecimal.binaryLayout == .lengthEncoded && MySQLFieldType.json.binaryLayout == .lengthEncoded)
        #expect(MySQLColumnFlags.notNull.rawValue == 1 && MySQLColumnFlags.unsigned.rawValue == 32 && MySQLColumnFlags.binary.rawValue == 128)
        #expect(MySQLColumnFlags.autoIncrement.rawValue == 512 && MySQLColumnFlags.partOfKey.rawValue == 16_384 && MySQLColumnFlags.number == .group)
        #expect(MySQLServerStatus.inTransaction.rawValue == 1 && MySQLServerStatus.moreResultsExist.rawValue == 8 && MySQLServerStatus.sessionStateChanged.rawValue == 0x4000)
        let column = MySQLColumnDefinition(name: "id", characterSetID: MySQLCharacterSet.binaryID, type: .longLong, flags: [.notNull, .unsigned, .primaryKey])
        #expect(column.isBinary && column.isUnsigned && !column.isNullable && MySQLColumnDefinition(name: "n", type: .string).isNullable)
    }

    // MARK: The dialect

    @Test("The dialect’s capabilities follow the server: no schemas or transactional DDL, version-gated features, bulk load only with local files: catches EXPLAIN ANALYZE offered on 8.0.12")
    func dialectCapabilities() {
        let unconnected = MySQLDialect(server: nil).capabilities
        #expect(unconnected.isSuperset(of: [.explainAnalyze, .functionalIndexes, .invisibleColumns, .bulkLoad, .autoIncrementColumns, .switchesDatabases]))
        let old = MySQLDialect(server: MySQLServerInfo(versionString: "8.0.12", localInfile: false)).capabilities
        #expect(old.isDisjoint(with: [.explainAnalyze, .functionalIndexes, .invisibleColumns, .bulkLoad]))
        #expect(old.isSuperset(of: [.roles, .crossDatabaseQueries, .multipleResultSets, .computedColumns, .events, .unsignedIntegers, .enumTypes]))
        for capabilities in [unconnected, old] {
            #expect(capabilities.isDisjoint(with: [.schemas, .transactionalDDL, .batches, .identityColumns, .sequences, .returnStatus]))
        }
        #expect(MySQLDialect(server: MySQLServerInfo(versionString: "8.0.32", flavor: .auroraMySQL(auroraVersion: "3.05.2"))).kind == .auroraMySQL)
        #expect(MySQLDialect(server: nil).kind == .mySQL)
    }

    @Test("MySQL’s capabilities each have a bit of their own, after the existing ones: catches a renumbered capability read as another")
    func capabilityBits() {
        let added: [RelationalCapabilities] = [.autoIncrementColumns, .invisibleColumns, .functionalIndexes, .fullTextIndexes, .spatialIndexes, .events,
                                               .unsignedIntegers, .enumTypes]
        #expect(added.allSatisfy { $0.rawValue.nonzeroBitCount == 1 && $0.rawValue > RelationalCapabilities.synonyms.rawValue })
        #expect(Set(added.map(\.rawValue)).count == added.count)
    }

    @Test("MySQL’s connection string and certificate problems are sentences: catches an error code shown instead")
    func sentences() {
        let errors: [ConnectionStringError] = [.emptyMySQL, .notMySQL, .invalidMySQLValue(key: "ssl-mode", value: "maybe", expected: "VERIFY_IDENTITY"),
                                               .unsupportedMySQLSetting(key: "socket", reason: "PuggleDB connects over TCP.")]
        #expect(errors.allSatisfy { ($0.errorDescription ?? "").hasSuffix(".") })
        let mismatch = CFErrorCreate(nil, kCFErrorDomainOSStatus, CFIndex(errSecHostNameMismatch), nil)
        #expect(TrustFailure.message(for: mismatch, host: "10.0.0.5", hasCustomCA: true, wording: .mySQL).contains("Verify CA"))
    }
}

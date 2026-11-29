import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server’s core types: profiles and how the library keeps them, server facts, collations and TDS types, SET
/// options, the dialect’s capabilities, and the seams SQL Server added to shared types.
@Suite("SQL Server core", .timeLimit(.minutes(1)))
struct SQLServerCoreTests {
    private static let id = ConnectionProfile.ID(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!)

    // MARK: Profiles

    @Test("A profile saved with only its ID reads with every default, and a full one reads back as it was: catches a connection hidden by a field added later")
    func profileCoding() throws {
        let minimal = try JSONDecoder().decode(SQLServerProfile.self, from: Data(#"{"id": "6F9619FF-8B86-D011-B42D-00C04FC964FF"}"#.utf8))
        #expect(minimal == SQLServerProfile(id: Self.id))
        #expect(minimal.encryption == .mandatory && minimal.applicationName == "PuggleDB" && minimal.kind == .sqlServer && minimal.port == nil)
        let full = SQLServerProfile(id: Self.id, name: "Shop", color: .green, kind: .azureSQL, host: "shop.database.windows.net", port: 1433,
                                    instanceName: "PROD", database: "shop", showsAllDatabases: false, hidesSystemObjects: false,
                                    authentication: .entraServicePrincipal(clientID: "client", tenantID: "tenant"), encryption: .strict,
                                    trustServerCertificate: true, hostNameInCertificate: "*.database.windows.net",
                                    serverCertificate: CACertificate(fileName: "server.pem", pem: "-----BEGIN CERTIFICATE-----"),
                                    transport: .ssh, ssh: SSHSettings(host: "bastion"), proxy: ProxySettings(host: "proxy"), applicationName: "Reports",
                                    applicationIntent: .readOnly, multiSubnetFailover: true, failoverPartner: "mirror", connectTimeoutSeconds: 30,
                                    commandTimeoutSeconds: 60, packetSize: 8000, environment: .production, isReadOnly: true,
                                    lastConnectedAt: Date(timeIntervalSince1970: 1_000_000), extraParameters: ["Workstation ID": "MAC"])
        #expect(try JSONDecoder().decode(SQLServerProfile.self, from: JSONEncoder().encode(full)) == full)
    }

    @Test("Every sign-in reads back as it was saved, and one this version doesn’t know fails rather than signing in another way",
          arguments: [SQLServerAuthentication.sqlLogin(user: "sa"), .windows(user: "pug", domain: "CORP"), .kerberos(principal: nil),
                      .kerberos(principal: "pug@CORP.EXAMPLE"), .entraInteractive(loginHint: "pug@example.com"), .entraDeviceCode,
                      .entraServicePrincipal(clientID: "a", tenantID: "b"), .entraAccessToken])
    func authenticationCoding(_ authentication: SQLServerAuthentication) throws {
        #expect(try JSONDecoder().decode(SQLServerAuthentication.self, from: JSONEncoder().encode(authentication)) == authentication)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SQLServerAuthentication.self, from: Data(#"{"kind": "magic"}"#.utf8)) }
    }

    @Test("Servers read the way SQL Server writes them, a port winning over an instance: catches a named instance shown as port 1433")
    func serverDescriptions() {
        #expect(SQLServerProfile(host: "db.example.com").serverDescription == "db.example.com")
        #expect(SQLServerProfile(host: "db.example.com", port: 1500).serverDescription == "db.example.com,1500")
        #expect(SQLServerProfile(host: "db.example.com", instanceName: "SQLEXPRESS").serverDescription == "db.example.com\\SQLEXPRESS")
        #expect(SQLServerProfile(host: "db.example.com", port: 1433, instanceName: "SQLEXPRESS").serverDescription == "db.example.com,1433")
        #expect(SQLServerProfile(host: "::1").serverDescription == "[::1]")
        #expect(SQLServerProfile(host: "db.example.com", database: "shop").suggestedName == "db.example.com/shop")
        let copy = SQLServerProfile(name: "Shop", lastConnectedAt: Date()).duplicate(id: Self.id)
        #expect(copy.name == "Shop copy" && copy.lastConnectedAt == nil && copy.id == Self.id)
    }

    @Test("SQL Server and Azure SQL Database connections both keep their settings under one key, the entry’s kind saying which: catches an Azure tile turned into SQL Server")
    func libraryEntries() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-sqlserver-\(UUID().uuidString)/Connections.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var azure = SavedConnection(sqlServer: SQLServerProfile(name: "Cloud", kind: .azureSQL, host: "x.database.windows.net"))
        azure.tags = [ConnectionTag(key: "env", value: "prod")]
        let box = SavedConnection(sqlServer: SQLServerProfile(name: "Box"))
        let store = ConnectionLibraryStore(fileURL: url)
        try store.save(ConnectionLibrary(connections: [azure, box]))
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(written.contains(#""kind" : "azuresql""#) && written.contains(#""kind" : "sqlserver""#) && written.contains(#""sqlserver" : {"#))
        let loaded = store.load().library.connections
        #expect(loaded == [azure, box] && loaded.map(\.kind) == [.azureSQL, .sqlServer] && loaded[0].tags == azure.tags)
        #expect(loaded[0].displayName == "Cloud" && loaded[1].serverDescription == "localhost" && loaded[0].sqlServer?.kind == .azureSQL)
    }

    @Test("Azure SQL Database opens in SQL Server windows and Aurora MySQL in MySQL’s; the rest in their own: catches an Azure connection in a window of its own")
    func windowKinds() {
        #expect(DatabaseKind.azureSQL.windowKind == .sqlServer && DatabaseKind.auroraMySQL.windowKind == .mySQL)
        #expect([DatabaseKind.mongoDB, .postgreSQL, .redis, .sqlServer, .mySQL, .sqlite].allSatisfy { $0.windowKind == $0 })
    }

    // MARK: The server

    @Test("Engine editions keep SQL Server’s numbers, unknown ones included, and only Azure’s services count as the cloud")
    func engineEditions() throws {
        for value in [1, 2, 3, 4, 5, 6, 8, 9, 11, 12, 99] {
            #expect(SQLServerEngineEdition(rawValue: value).rawValue == value)
        }
        #expect(SQLServerEngineEdition(rawValue: 5) == .sqlDatabase && SQLServerEngineEdition(rawValue: 8) == .managedInstance)
        #expect(SQLServerEngineEdition(rawValue: 7) == .unknown(7) && SQLServerEngineEdition.unknown(7).displayName == "Engine Edition 7")
        #expect([5, 6, 8, 11, 12].allSatisfy { SQLServerEngineEdition(rawValue: $0).isCloud } && ![1, 2, 3, 4, 9].contains { SQLServerEngineEdition(rawValue: $0).isCloud })
        #expect(try JSONDecoder().decode(SQLServerEngineEdition.self, from: JSONEncoder().encode(SQLServerEngineEdition.unknown(42))) == .unknown(42))
    }

    @Test("Features follow the version, and Azure’s version 12 counts as newer than any installed one: catches Azure SQL Database treated as SQL Server 2014")
    func serverFeatures() {
        func server(_ major: Int, _ edition: SQLServerEngineEdition = .enterprise, level: String = "RTM") -> SQLServerServerInfo {
            SQLServerServerInfo(productVersion: "\(major).0.1000.0", majorVersion: major, productLevel: level, edition: "Developer Edition (64-bit)",
                                engineEdition: edition)
        }
        #expect(!server(14).supportsUTF8Collations && server(15).supportsUTF8Collations && server(12, .sqlDatabase).supportsUTF8Collations)
        #expect(!server(16).supportsJSONType && server(17).supportsJSONType && server(12, .sqlDatabase).supportsVectorType)
        #expect(!server(13).supportsCreateOrAlter && server(13, level: "SP1").supportsCreateOrAlter && server(14).supportsCreateOrAlter)
        #expect(!server(15).supportsStrictEncryption && server(16).supportsStrictEncryption && server(12, .managedInstance).supportsStrictEncryption)
        #expect(server(16).hasAgent && !server(16, .express).hasAgent && !server(12, .sqlDatabase).hasAgent && server(12, .managedInstance).hasAgent)
        #expect(server(16).serverDescription == "SQL Server 2022 (16.0.1000.0), Developer Edition (64-bit)")
        #expect(server(12, .sqlDatabase).serverDescription == "Azure SQL Database (12.0.1000.0)")
    }

    @Test("The dialect offers what the server has: no USE on Azure SQL Database, ledger tables from 2022: catches a database switch offered where it fails")
    func dialectCapabilities() {
        let box = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 15))
        let azure = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 12, engineEdition: .sqlDatabase))
        #expect(box.capabilities.contains([.switchesDatabases, .crossDatabaseQueries, .temporalTables, .graphTables]) && !box.capabilities.contains(.ledgerTables))
        #expect(!azure.capabilities.contains(.switchesDatabases) && azure.capabilities.contains([.ledgerTables, .temporalTables]))
        #expect(SQLServerDialect(server: SQLServerServerInfo(majorVersion: 16)).capabilities.contains(.ledgerTables))
        #expect(box.kind == .sqlServer && azure.kind == .azureSQL && SQLServerDialect(server: nil).capabilities.contains([.batches, .multipleResultSets]))
    }

    // MARK: Values

    @Test("A collation reads from TDS’s five bytes and writes them back, with its UTF-8 flag: catches varchar decoded in the wrong code page")
    func collations() throws {
        let latin = try #require(SQLServerCollation(bytes: [0x09, 0x04, 0xD0, 0x00, 0x34]))
        #expect(latin.lcid == 0x0409 && latin.flags == 0x0D && latin.version == 0 && latin.sortID == 52 && !latin.isUTF8 && !latin.isRaw)
        #expect(latin.bytes == [0x09, 0x04, 0xD0, 0x00, 0x34])
        let utf8 = SQLServerCollation(lcid: 0x0409, flags: 0x41, version: 2, sortID: 0)
        #expect(utf8.isUTF8 && SQLServerCollation(bytes: utf8.bytes) == utf8)
        #expect(SQLServerCollation(bytes: [0, 0, 0, 0, 0])?.isRaw == true && SQLServerCollation(bytes: [1, 2]) == nil)
    }

    @Test("TDS types keep their bytes, and type info tells (max) types and row versions apart: catches a rowversion edited as binary")
    func tdsTypes() {
        let expected: [TDSTypeID: UInt8] = [.int4: 0x38, .intN: 0x26, .decimalN: 0x6A, .guid: 0x24, .datetime2N: 0x2A, .datetimeOffsetN: 0x2B, .bigVarChar: 0xA7,
                                            .nVarChar: 0xE7, .bigBinary: 0xAD, .xml: 0xF1, .udt: 0xF0, .sqlVariant: 0x62, .json: 0xF4, .vector: 0xF5]
        #expect(expected.allSatisfy { $0.key.rawValue == $0.value } && Set(TDSTypeID.allCases.map(\.rawValue)).count == TDSTypeID.allCases.count)
        #expect(TDSTypeID.int8.fixedLength == 8 && TDSTypeID.intN.fixedLength == nil && TDSTypeID.numeric.isLegacy && TDSTypeID.nChar.hasCollation)
        #expect(TDSTypeInfo(type: .nVarChar, length: 0xFFFF, isPLP: true).isMax && !TDSTypeInfo(type: .nVarChar, length: 100).isMax)
        #expect(TDSTypeInfo(type: .bigBinary, length: 8, userType: 0x50).isRowVersion && !TDSTypeInfo(type: .bigBinary, length: 8).isRowVersion)
    }

    // MARK: Sessions

    @Test("SET options start at SQL Server’s interactive defaults, sent in its tools' order, with XACT_ABORT only when on: catches ARITHABORT left off")
    func sessionOptions() throws {
        let defaults = SQLServerSessionOptions()
        #expect(Array(defaults.setStatements.prefix(17)) == [
            "SET ROWCOUNT 0", "SET TEXTSIZE 2147483647", "SET NOCOUNT OFF", "SET CONCAT_NULL_YIELDS_NULL ON", "SET ARITHABORT ON", "SET LOCK_TIMEOUT -1",
            "SET QUERY_GOVERNOR_COST_LIMIT 0", "SET DEADLOCK_PRIORITY NORMAL", "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", "SET ANSI_NULLS ON",
            "SET ANSI_NULL_DFLT_ON ON", "SET ANSI_PADDING ON", "SET ANSI_WARNINGS ON", "SET CURSOR_CLOSE_ON_COMMIT OFF", "SET IMPLICIT_TRANSACTIONS OFF",
            "SET QUOTED_IDENTIFIER ON", "SET STATISTICS IO OFF",
        ])
        #expect(!defaults.setStatements.contains { $0.contains("XACT_ABORT") } && defaults.beforeRunStatements.isEmpty)
        var changed = defaults
        changed.xactAbort = true
        changed.noExec = true
        changed.isolationLevel = .snapshot
        #expect(changed.setStatements.contains("SET XACT_ABORT ON") && changed.setStatements.contains("SET TRANSACTION ISOLATION LEVEL SNAPSHOT"))
        #expect(changed.beforeRunStatements == ["SET NOEXEC ON"] && changed.afterRunStatements == ["SET NOEXEC OFF"])
        #expect(try JSONDecoder().decode(SQLServerSessionOptions.self, from: Data(#"{"noCount": true}"#.utf8)) == SQLServerSessionOptions(noCount: true))
    }

    @Test("A read-only connection’s EXEC allowlist holds only SQL Server’s reading procedures, in lower case: catches sp_executesql let through")
    func readOnlyProcedures() {
        let list = SQLServerStatementSafety.readOnlyProcedures
        #expect(list.allSatisfy { $0 == $0.lowercased() } && list.isSuperset(of: ["sp_help", "sp_helptext", "sp_who2", "sp_spaceused", "sp_describe_first_result_set"]))
        #expect(!list.contains("sp_executesql") && !list.contains("sp_rename") && !list.contains("xp_cmdshell"))
    }

    // MARK: Shared seams

    @Test("A service principal’s client secret goes to the keychain as its own kind and never prints: catches a secret lost between runs, or logged")
    func clientSecret() async throws {
        var secrets = ConnectionSecrets(password: "pw")
        secrets[.clientSecret] = Data("s3cret".utf8)
        #expect(secrets.clientSecret == "s3cret" && secrets[.clientSecret] == Data("s3cret".utf8))
        #expect(String(describing: secrets).contains("clientSecret: ****") && !String(describing: secrets).contains("s3cret"))
        let store = MemorySecretStore()
        try await store.setSecrets(secrets, for: Self.id)
        #expect(try await store.secrets(for: Self.id) == secrets)
    }

    @Test("A SQL Server query reads back from the library as it was saved, under its own kind: catches T-SQL opened as another kind’s query")
    func savedQueries() throws {
        let body = QueryBody.sqlServer("SELECT TOP (10) * FROM dbo.orders;\nGO")
        let decoded = try JSONDecoder().decode(QueryBody.self, from: JSONEncoder().encode(body))
        #expect(decoded == body && decoded.kind == .sqlServer && decoded.text.hasPrefix("SELECT TOP") && QueryBody.Kind.sqlServer.displayName == "SQL Server Query")
    }

    @Test("The live helpers split addresses and name scratch databases so nothing else is ever dropped: catches a sweep matching someone’s database")
    func liveHelpers() {
        #expect(SQLServerLive.hostAndPort("127.0.0.1:14322") == ("127.0.0.1", 14322) && SQLServerLive.hostAndPort("[::1]:1500") == ("::1", 1500))
        #expect(SQLServerLive.hostAndPort("db.example.com") == ("db.example.com", 1433))
        let name = SQLServerLive.scratchName("Catalog Reader!")
        #expect(name.hasPrefix("puggledb_t_catalog_reader__") && name.count == "puggledb_t_catalog_reader__".count + 8 && SQLServerLive.isScratchName(name))
        #expect(!SQLServerLive.isScratchName("shop") && !SQLServerLive.isScratchName("puggledb_t_x]; DROP DATABASE shop; --"))
    }
}

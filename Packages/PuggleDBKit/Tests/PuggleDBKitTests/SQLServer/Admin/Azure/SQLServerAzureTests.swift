import Foundation
import Testing
@testable import PuggleDBKit

/// Azure SQL Database’s tools: firewall rules, resource use, service objectives and scaling, operations, automatic
/// tuning, geo-replication and copies, each where it runs and refused elsewhere with a sentence.
@Suite("SQL Server Azure tools", .timeLimit(.minutes(1)))
struct SQLServerAzureTests {
    private static func azure(_ replies: [(String, [RelationalEvent])]) -> ServerAdminSession {
        ServerAdminSession(server: ServerAdminTest.azure, defaultDatabase: "shop", replies: replies)
    }

    @Test("Azure’s tools refuse other servers with a sentence before sending anything, and automatic tuning is there from SQL Server 2017: catches firewall queries sent to a box")
    func availability() async throws {
        let box = ServerAdminSession(replies: [])
        #expect(SQLServerAzure.unavailableReason(server: ServerAdminTest.sql2022) == "These are Azure SQL Database’s tools; SQL Server 2022 doesn’t have them.")
        await #expect(throws: DatabaseError.self) { try await SQLServerAzure.firewallRules(session: box) }
        await #expect(throws: DatabaseError.self) { try await SQLServerAzure.resourceHistory(of: "shop", session: box) }
        await #expect(throws: DatabaseError.self) { try await SQLServerAzure.databaseCopies(session: box) }
        #expect(box.calls.isEmpty)
        #expect(SQLServerAzure.automaticTuningUnavailableReason(server: ServerAdminTest.sql2017) == nil)
        #expect(SQLServerAzure.automaticTuningUnavailableReason(server: SQLServerServerInfo(majorVersion: 13, engineEdition: .enterprise)) != nil)
    }

    @Test("Firewall rules read in master or the database, check their addresses, and are set with the procedure for their level: catches a server rule made in a user database")
    func firewall() async throws {
        let session = Self.azure([("FROM sys.firewall_rules", ServerAdminTest.rows(["id", "name", "start_ip_address", "end_ip_address", "create_date", "modify_date"],
                                                                                   [["1", "AllowAllWindowsAzureIps", "0.0.0.0", "0.0.0.0", "2026-01-01T00:00:00.000", nil],
                                                                                    ["2", "office", "203.0.113.10", "203.0.113.20", nil, nil]])),
                                  ("FROM sys.database_firewall_rules", ServerAdminTest.rows(["id", "name", "start_ip_address", "end_ip_address", "create_date",
                                                                                             "modify_date"], [["3", "app", "198.51.100.7", "198.51.100.7", nil, nil]]))])
        let rules = try await SQLServerAzure.firewallRules(session: session)
        #expect(rules.count == 2 && rules[0].allowsAzureServices && !rules[1].allowsAzureServices && session.calls[0].database == "master")
        let databaseRules = try await SQLServerAzure.firewallRules(databaseLevel: true, session: session)
        #expect(databaseRules[0].isDatabaseLevel && session.calls[1].database == "shop")

        #expect(SQLServerAzure.firewallRuleProblems(name: "office", startAddress: "203.0.113.20", endAddress: "203.0.113.10")
            == ["The first address must come before the last one."])
        #expect(SQLServerAzure.firewallRuleProblems(name: "", startAddress: "203.0.113.256", endAddress: "1.2.3.4")
            == ["Enter the rule’s name.", "Write the first address as an IPv4 address: 203.0.113.10."])
        #expect(SQLServerAzure.firewallRuleProblems(name: "x", startAddress: "10.0.0.1", endAddress: "10.0.0.1").isEmpty)
        let set = SQLServerAzure.setFirewallRule(named: "O'Neil", startAddress: "203.0.113.10", endAddress: "203.0.113.10")
        #expect(set.batches == ["EXEC sys.sp_set_firewall_rule @name = N'O''Neil', @start_ip_address = N'203.0.113.10', @end_ip_address = N'203.0.113.10'"])
        #expect(set.database == "master")
        let local = SQLServerAzure.setFirewallRule(named: "app", startAddress: "0.0.0.0", endAddress: "0.0.0.0", databaseLevel: true, database: "shop")
        #expect(local.batches[0].hasPrefix("EXEC sys.sp_set_database_firewall_rule") && local.database == "shop" && local.notes.count == 1)
        #expect(SQLServerAzure.deleteFirewallRule(named: "office").batches == ["EXEC sys.sp_delete_firewall_rule @name = N'office'"])
    }

    @Test("Resource history, service objectives and operations read where Azure keeps them: catches master’s views asked for in a user database")
    func resourcesAndObjectives() async throws {
        let session = Self.azure([
            ("FROM sys.resource_stats", ServerAdminTest.rows(["start_time", "end_time", "database_name", "sku", "storage_in_megabytes",
                                                              "allocated_storage_in_megabytes", "avg_cpu_percent", "avg_data_io_percent", "avg_log_write_percent",
                                                              "max_worker_percent", "max_session_percent", "dtu_limit", "cpu_limit"],
                                                             [["2026-11-29T12:00:00.000", "2026-11-29T12:05:00.000", "shop", "GeneralPurpose", "2048.5", "4096",
                                                               "12.5", "3", "1", "2", "1", nil, "2"]])),
            ("DATABASEPROPERTYEX(DB_NAME(), 'Edition')", ServerAdminTest.rows(["database_name", "edition", "service_objective", "max_size_bytes", "elastic_pool_name"],
                                                                              [["shop", "GeneralPurpose", "GP_Gen5_2", "34359738368", nil]])),
            ("JOIN sys.database_service_objectives AS so ON so.database_id = d.database_id", ServerAdminTest.rows(
                ["database_name", "edition", "service_objective", "elastic_pool_name"], [["master", "System", "System0", nil], ["shop", "Standard", "ElasticPool", "pool1"]])),
            ("FROM sys.dm_operation_status", ServerAdminTest.rows(["major_resource_id", "operation", "state_desc", "percent_complete", "start_time",
                                                                   "last_modify_time", "error_code", "error_desc"],
                                                                  [["shop", "ALTER DATABASE", "IN_PROGRESS", "40", "2026-11-29T12:00:00.000", nil, "0", ""]])),
        ])
        let history = try await SQLServerAzure.resourceHistory(of: "shop", hours: 1_000, session: session)
        #expect(history.count == 1 && history[0].cpuPercent == 12.5 && history[0].storageMB == 2_048.5 && session.calls[0].database == "master")
        #expect(session.sentSQL[0].contains("DATEADD(hour, -336, SYSUTCDATETIME())"))
        let objective = try await SQLServerAzure.serviceObjective(of: "shop", session: session)
        #expect(objective == SQLServerServiceObjective(database: "shop", edition: "GeneralPurpose", serviceObjective: "GP_Gen5_2", maxSizeBytes: 34_359_738_368))
        #expect(session.calls[1].database == "shop")
        let all = try await SQLServerAzure.serviceObjectives(session: session)
        #expect(all.map(\.elasticPool) == [nil, "pool1"] && session.calls[2].database == "master")
        let operations = try await SQLServerAzure.operations(of: "shop", session: session)
        #expect(operations.first?.percentComplete == 40 && operations.first?.errorCode == nil && operations.first?.errorDescription == nil)
        #expect(session.sentSQL[3].contains("WHERE major_resource_id = N'shop'"))
    }

    @Test("Scaling writes one MODIFY with what changes, in master, and an elastic pool takes the pool’s objective: catches SERVICE_OBJECTIVE and ELASTIC_POOL written together")
    func scaling() {
        #expect(SQLServerAzure.scale("shop", edition: "GeneralPurpose", serviceObjective: "GP_Gen5_4", maxSizeGB: 250).batches
            == ["ALTER DATABASE [shop] MODIFY (EDITION = 'GeneralPurpose', SERVICE_OBJECTIVE = 'GP_Gen5_4', MAXSIZE = 250 GB)"])
        #expect(SQLServerAzure.scale("shop", elasticPool: "pool1").batches == ["ALTER DATABASE [shop] MODIFY (SERVICE_OBJECTIVE = ELASTIC_POOL (name = [pool1]))"])
        #expect(SQLServerAzure.scale("shop").isEmpty && SQLServerAzure.scale("shop", maxSizeGB: 5).database == "master")
        #expect(SQLServerAzure.scaleProblems(edition: "Premiumish", serviceObjective: "GP Gen5", maxSizeGB: 0) == [
            "The edition is one of Basic, Standard, Premium, GeneralPurpose, BusinessCritical or Hyperscale.",
            "Write the service objective as Azure names it: S0, GP_Gen5_2, HS_S_Gen5_4.", "The largest size is a number of gigabytes above 0.",
        ])
        #expect(SQLServerAzure.scaleProblems() == ["Choose what to change."])
        #expect(SQLServerAzure.scaleProblems(serviceObjective: "S1", elasticPool: "pool1") == ["A database in an elastic pool takes the pool’s service objective."])
    }

    @Test("Automatic tuning reads Azure’s mode, its options and recommendations, and SQL Server’s without a mode: catches a 2017 server failing on Azure’s mode view")
    func automaticTuning() async throws {
        let options = ServerAdminTest.rows(["name", "desired_state_desc", "actual_state_desc", "reason_desc"],
                                           [["CREATE_INDEX", "DEFAULT", "OFF", "INHERITED_FROM_SERVER"], ["FORCE_LAST_GOOD_PLAN", "ON", "ON", nil]])
        let recommendations = ServerAdminTest.rows(["name", "type", "reason", "valid_since", "last_refresh", "state", "is_executable_action", "is_revertable_action",
                                                    "execute_action_start_time", "execute_action_initiated_by", "details"],
                                                   [["PR_1", "FORCE_LAST_GOOD_PLAN", "Average query CPU time changed from 4ms to 14ms", "2026-11-29T10:00:00.000",
                                                     "2026-11-29T12:00:00.000", #"{"currentValue":"Active"}"#, "1", "0", nil, nil, #"{"planForceDetails":{}}"#]])
        let session = Self.azure([("sys.database_automatic_tuning_mode", ServerAdminTest.rows(["desired_state_desc", "actual_state_desc"], [["INHERIT", "AUTO"]])
                                    + options + recommendations)])
        let tuning = try await SQLServerAzure.automaticTuning(of: "shop", session: session)
        #expect(tuning.desiredMode == "INHERIT" && tuning.actualMode == "AUTO" && tuning.options.count == 2 && tuning.options[0].reason == "INHERITED_FROM_SERVER")
        #expect(tuning.recommendations.first?.isExecutable == true && tuning.recommendations.first?.state == #"{"currentValue":"Active"}"#)
        #expect(!SQLServerAzureStatements.tuningQuery(server: ServerAdminTest.sql2017).contains("sys.database_automatic_tuning_mode"))
        #expect(SQLServerAzure.setAutomaticTuningMode(.custom, in: "shop").batches == ["ALTER DATABASE CURRENT SET AUTOMATIC_TUNING = CUSTOM"])
        let index = SQLServerAzure.setAutomaticTuningOption(.createIndex, to: .on, in: "shop", server: ServerAdminTest.sql2022)
        #expect(index.batches == ["ALTER DATABASE CURRENT SET AUTOMATIC_TUNING (CREATE_INDEX = ON)"] && index.notes.count == 1 && index.database == "shop")
        #expect(SQLServerAzure.setAutomaticTuningOption(.forceLastGoodPlan, to: .default, in: "shop", server: ServerAdminTest.azure).notes.isEmpty)
    }

    @Test("Geo-replication and copies read their state, and their statements name partner servers without the domain: catches ADD SECONDARY refused for a full host name")
    func replicationAndCopies() async throws {
        let session = Self.azure([
            ("sys.dm_geo_replication_link_status", ServerAdminTest.rows(["link_guid", "partner_server", "partner_database", "replication_state_desc", "role_desc",
                                                                         "secondary_allow_connections_desc", "last_replication", "replication_lag_sec"],
                                                                        [["L-1", "shop-dr", "shop", "CATCH_UP", "PRIMARY", "ALL", "2026-11-29T12:00:00.000", "3"]])),
            ("sys.dm_database_copies", ServerAdminTest.rows(["database_name", "state_desc", "percent_complete", "replication_state_desc", "error_code", "error_desc",
                                                             "start_date"], [["shop_copy", "COPYING", "62.5", "SEEDING", nil, nil, "2026-11-29T11:00:00.000"]])),
        ])
        let links = try await SQLServerAzure.geoReplicationLinks(of: "shop", session: session)
        #expect(links.first?.partnerServer == "shop-dr" && links.first?.lagSeconds == 3 && links.first?.lastReplication == ServerAdminTest.utc("2026-11-29T12:00:00"))
        #expect(session.calls[0].database == "shop")
        #expect(SQLServerAzure.addSecondary(of: "shop", onServer: "shop-dr.database.windows.net", serviceObjective: "GP_Gen5_2").batches
            == ["ALTER DATABASE [shop] ADD SECONDARY ON SERVER [shop-dr] WITH (ALLOW_CONNECTIONS = ALL, SERVICE_OBJECTIVE = 'GP_Gen5_2')"])
        #expect(SQLServerAzure.removeSecondary(of: "shop", onServer: "shop-dr").batches == ["ALTER DATABASE [shop] REMOVE SECONDARY ON SERVER [shop-dr]"])
        #expect(SQLServerAzure.failover(of: "shop", allowingDataLoss: true).batches == ["ALTER DATABASE [shop] FORCE_FAILOVER_ALLOW_DATA_LOSS"])
        #expect(SQLServerAzure.failover(of: "shop").notes.count == 1)
        #expect(SQLServerAzure.copyDatabase("shop", fromServer: "shop-server.database.windows.net", as: "shop_copy", serviceObjective: "S0").batches
            == ["CREATE DATABASE [shop_copy] AS COPY OF [shop-server].[shop] (SERVICE_OBJECTIVE = 'S0')"])
        #expect(SQLServerAzure.copyDatabase("shop", as: "shop_copy").batches == ["CREATE DATABASE [shop_copy] AS COPY OF [shop]"])
        let copies = try await SQLServerAzure.databaseCopies(session: session)
        #expect(copies == [SQLServerDatabaseCopy(database: "shop_copy", state: "COPYING", percentComplete: 62.5, replicationState: "SEEDING",
                                                 start: ServerAdminTest.utc("2026-11-29T11:00:00"))])
        #expect(session.calls.last?.database == "master")
    }

    @Test("What scaling asks for is one string whatever joins its quotes: catches an edition or objective that runs as SQL")
    func joinedMarks() {
        let accent = SQLServerJoinedMarks.accent
        let edition = SQLServerAzure.scale("shop", edition: "x'" + accent).batches.first
        #expect(SQLServerJoinedMarks.scalars(edition) == SQLServerJoinedMarks.scalars("ALTER DATABASE [shop] MODIFY (EDITION = 'x''" + accent + "')"))
        let objective = SQLServerAzure.scale("shop", serviceObjective: "x" + SQLServerJoinedMarks.sign + "'").batches.first
        #expect(SQLServerJoinedMarks.scalars(objective) == SQLServerJoinedMarks.scalars("ALTER DATABASE [shop] MODIFY (SERVICE_OBJECTIVE = 'x" + SQLServerJoinedMarks.sign + "''')"))
    }
}

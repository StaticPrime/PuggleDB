import Foundation
import Testing
@testable import PuggleDBKit

/// The read-only topology views: Resource Governor, Always On, and linked servers with Test Connection.
@Suite("SQL Server topology", .timeLimit(.minutes(1)))
struct SQLServerTopologyTests {
    @Test("Resource Governor reads its classifier, pools and groups with what they use, and says when the edition can’t use it: catches Express shown as governed")
    func resourceGovernor() async throws {
        let reply = ServerAdminTest.rows(["is_enabled", "max_outstanding_io_per_volume", "classifier", "classifier_definition"],
                                         [["1", "0", "dbo.fn_classify", "CREATE FUNCTION dbo.fn_classify() …"]])
            + ServerAdminTest.rows(["pool_id", "name", "min_cpu_percent", "max_cpu_percent", "cap_cpu_percent", "min_memory_percent", "max_memory_percent",
                                    "min_iops_per_volume", "max_iops_per_volume", "total_cpu_usage_ms", "used_memory_kb", "active_memgrant_count"],
                                   [["1", "internal", "0", "100", "100", "0", "100", "0", "0", "900", "2048", "0"],
                                    ["256", "reports", "10", "40", "50", "0", "30", "0", "500", "120", "512", "1"]])
            + ServerAdminTest.rows(["group_id", "name", "pool_id", "pool_name", "importance", "request_max_memory_grant_percent", "request_max_cpu_time_sec",
                                    "request_memory_grant_timeout_sec", "max_dop", "group_max_requests", "total_request_count", "active_request_count",
                                    "queued_request_count", "total_cpu_usage_ms", "blocked_task_count"],
                                   [["256", "reporting", "256", "reports", "Low", "25", "0", "0", "2", "0", "40", "1", "0", "120", "0"]])
        let session = ServerAdminSession(replies: [("sys.resource_governor_configuration", reply)])
        let state = try await SQLServerTopology.resourceGovernor(session: session)
        #expect(state.isEnabled && state.classifier == "dbo.fn_classify" && state.pools.count == 2 && state.pools[1].capCPUPercent == 50)
        #expect(state.groups[0].pool == "reports" && state.groups[0].importance == "Low" && state.groups[0].maxDegreeOfParallelism == 2 && state.isEditionSupported)
        let express = ServerAdminSession(server: ServerAdminTest.express2019, replies: [("sys.resource_governor_configuration", reply)])
        #expect(try await SQLServerTopology.resourceGovernor(session: express).isEditionSupported == false)
        #expect(SQLServerTopologyReading.supportsResourceGovernor(SQLServerServerInfo(majorVersion: 17, engineEdition: .standard)))
        let azure = ServerAdminSession(server: ServerAdminTest.azure, replies: [])
        await #expect(throws: DatabaseError.self) { try await SQLServerTopology.resourceGovernor(session: azure) }
    }

    @Test("Availability groups read their replicas and databases, and a secondary’s recovery time and data loss are estimated from its queues and the primary’s last commit: catches a lagging secondary shown as caught up")
    func alwaysOn() async throws {
        let session = ServerAdminSession(replies: [
            ("SERVERPROPERTY('IsHadrEnabled')", ServerAdminTest.rows(["is_hadr_enabled"], [["1"]])),
            ("sys.availability_groups AS ag", ServerAdminTest.rows(["group_id", "name", "cluster_type_desc", "is_distributed", "primary_replica",
                                                                     "synchronization_health_desc", "primary_recovery_health_desc"],
                                                                    [["AG-1", "shopag", "NONE", "0", "SQL1", "HEALTHY", "ONLINE"]])
                + ServerAdminTest.rows(["group_id", "dns_name", "port", "ip_configuration_string_from_cluster"], [["AG-1", "shop-listener", "1433", nil]])
                + ServerAdminTest.rows(["group_id", "replica_id", "replica_server_name", "endpoint_url", "availability_mode_desc", "failover_mode_desc",
                                        "primary_role_allow_connections_desc", "secondary_role_allow_connections_desc", "role_desc", "operational_state_desc",
                                        "connected_state_desc", "synchronization_health_desc", "last_connect_error_number", "last_connect_error_description",
                                        "last_connect_error_timestamp", "is_local"],
                                       [["AG-1", "R-1", "SQL1", "TCP://sql1:5022", "SYNCHRONOUS_COMMIT", "MANUAL", "ALL", "READ_ONLY", "PRIMARY", "ONLINE",
                                         "CONNECTED", "HEALTHY", nil, nil, nil, "1"],
                                        ["AG-1", "R-2", "SQL2", "TCP://sql2:5022", "ASYNCHRONOUS_COMMIT", "MANUAL", "ALL", "NO", "SECONDARY", nil, "CONNECTED",
                                         "PARTIALLY_HEALTHY", "35206", "A connection timeout has occurred.", "2026-11-29T11:00:00.000", "0"]])
                + ServerAdminTest.rows(["group_id", "group_database_id", "replica_server_name", "database_name", "cluster_database_name", "is_primary_replica",
                                        "synchronization_state_desc", "synchronization_health_desc", "is_suspended", "suspend_reason_desc", "log_send_queue_size",
                                        "log_send_rate", "redo_queue_size", "redo_rate", "last_commit_time", "last_hardened_time", "last_redone_time",
                                        "secondary_lag_seconds", "is_failover_ready"],
                                       [["AG-1", "D-1", "SQL1", "shop", "shop", "1", "SYNCHRONIZED", "HEALTHY", "0", nil, nil, nil, nil, nil,
                                         "2026-11-29T12:00:10.000", nil, nil, nil, "1"],
                                        ["AG-1", "D-1", "SQL2", nil, "shop", "0", "SYNCHRONIZING", "PARTIALLY_HEALTHY", "0", nil, "2048", "512", "4096", "1024",
                                         "2026-11-29T12:00:00.000", nil, nil, "10", "0"]])),
        ])
        let state = try await SQLServerTopology.alwaysOn(session: session)
        let group = try #require(state.groups.first)
        #expect(state.isHadrEnabled && group.name == "shopag" && group.clusterType == "NONE" && group.listeners.first?.port == 1433)
        #expect(group.replicas.map(\.server) == ["SQL1", "SQL2"] && group.replicas[1].lastConnectErrorNumber == 35206 && group.replicas[0].isLocal)
        let secondary = try #require(group.databases.first { !$0.isPrimaryReplica })
        #expect(secondary.database == "shop" && secondary.estimatedRecoverySeconds == 4 && secondary.estimatedDataLossSeconds == 10 && secondary.isFailoverReady == false)
        #expect(group.databases.first { $0.isPrimaryReplica }?.estimatedDataLossSeconds == nil)

        let off = ServerAdminSession(replies: [("SERVERPROPERTY('IsHadrEnabled')", ServerAdminTest.rows(["is_hadr_enabled"], [["0"]]))])
        #expect(try await SQLServerTopology.alwaysOn(session: off) == SQLServerAlwaysOnState() && off.calls.count == 1)
        #expect(SQLServerTopologyReading.recoverySeconds(queue: 0, rate: nil) == 0 && SQLServerTopologyReading.recoverySeconds(queue: 5, rate: 0) == nil)
    }

    @Test("Linked servers read their options and login mappings, and Test Connection reports the linked server’s own error: catches a failed test shown as a PuggleDB error")
    func linkedServers() async throws {
        let session = ServerAdminSession(replies: [
            ("FROM sys.servers AS s", ServerAdminTest.rows(["server_id", "name", "product", "provider", "data_source", "location", "provider_string", "catalog",
                                                             "rpc_out", "data_access", "connect_timeout", "query_timeout", "modify_date"],
                                                            [["1", "REPORTS", "", "MSOLEDBSQL", "reports,1433", nil, nil, "dw", "1", "1", "0", "0", nil]])
                + ServerAdminTest.rows(["server_id", "local_login", "uses_self_credential", "remote_name"], [["1", nil, "0", "reader"], ["1", "sa", "1", nil]])),
            ("sp_testlinkedserver N'REPORTS'", []),
            ("sp_testlinkedserver N'GONE'", ServerAdminTest.error("Login timeout expired", number: 258)),
        ])
        let servers = try await SQLServerTopology.linkedServers(session: session)
        #expect(servers.count == 1 && servers[0].allowsRPCOut && servers[0].catalog == "dw" && servers[0].logins.count == 2)
        #expect(servers[0].logins[0].localLogin == nil && servers[0].logins[0].remoteUser == "reader" && servers[0].logins[1].usesSelfCredential)
        #expect(try await SQLServerTopology.testLinkedServer(named: "REPORTS", session: session) == SQLServerLinkedServerTest(succeeded: true, message: "SQL Server reached REPORTS."))
        let failed = try await SQLServerTopology.testLinkedServer(named: "GONE", session: session)
        #expect(!failed.succeeded && failed.message == "SQL Server couldn’t reach GONE: Login timeout expired")
        #expect(SQLServerTopology.linkedServersUnavailableReason(server: ServerAdminTest.azure) != nil)
        #expect(SQLServerTopology.alwaysOnUnavailableReason(server: ServerAdminTest.azure) != nil)
    }

    @Test("A linked server’s test whose task is cancelled finds nothing out: catches a test cut short reported as reaching the server")
    func cancelledLinkedServerTest() async {
        let session = ServerAdminSession { _, _ in
            // Cancelled just as the answer arrives.
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        }
        let test = Task { try await SQLServerTopology.testLinkedServer(named: "REPORTS", session: session) }
        await #expect(throws: CancellationError.self) { _ = try await test.value }
    }
}

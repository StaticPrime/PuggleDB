import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift operations: WLM queues and the query group")
struct RedshiftOpsWorkloadTests {
    static let configColumns = ["service_class", "name", "num_query_tasks", "target_num_query_tasks", "query_working_mem", "target_query_working_mem",
                                "max_execution_time", "user_group_wild_card", "query_group_wild_card", "concurrency_scaling", "query_priority"]
    static let stateColumns = ["service_class", "num_queued_queries", "num_executing_queries", "num_serviced_queries", "num_executed_queries",
                               "num_evicted_queries"]
    static let wlmColumns = ["xid", "task", "query", "service_class", "slot_count", "start_epoch", "state", "queue_time", "exec_time", "query_priority"]

    @Test("Service classes are told apart by number as AWS numbers them")
    func kinds() {
        #expect(RedshiftOpsWorkload.Kind(serviceClass: 3) == .system && RedshiftOpsWorkload.Kind(serviceClass: 5) == .superuser)
        #expect(RedshiftOpsWorkload.Kind(serviceClass: 6) == .manual && RedshiftOpsWorkload.Kind(serviceClass: 13) == .manual)
        #expect(RedshiftOpsWorkload.Kind(serviceClass: 14) == .shortQuery && RedshiftOpsWorkload.Kind(serviceClass: 15) == .maintenance)
        #expect(RedshiftOpsWorkload.Kind(serviceClass: 100) == .automatic && RedshiftOpsWorkload.Kind(serviceClass: 107) == .automatic)
        #expect(RedshiftOpsWorkload.Kind(serviceClass: -1) == .other && RedshiftOpsWorkload.Kind.maintenance.isRedshiftsOwn)
    }

    @Test("A superuser sees each queue's configuration, state, routing conditions, rules and tracked queries; automatic WLM's -1 slots read as automatic: catches -1 shown as a slot count")
    func superuser() async throws {
        let session = OpsScript.session([
            "FROM pg_user": OpsScript.superusers,
            "FROM stv_wlm_query_state": Scripted.resultSet(Self.wlmColumns, [
                ["9001", "70", "88", "100", "1", OpsScript.epoch(OpsScript.now), "Running         ", "0", "5000000", "normal"],
                ["9002", "71", "89", "100", "1", OpsScript.epoch(OpsScript.now), "QueuedWaiting   ", "3000000", "0", "high"],
            ]),
            "FROM stv_wlm_service_class_config": Scripted.resultSet(Self.configColumns, [
                ["5", "Superuser queue   ", "1", "1", "0", "0", "0", "false", "false", "off", "n/a"],
                ["14", "Short query queue ", "6", "6", "0", "0", "0", "false", "false", "off", "n/a"],
                ["100", "Default queue     ", "-1", "-1", "-1", "-1", "0", "false", "true", "auto      ", "Normal"],
            ]),
            "FROM stv_wlm_service_class_state": Scripted.resultSet(Self.stateColumns, [["100", "1", "1", "500", "498", "2"]]),
            "FROM stv_wlm_classification_config": Scripted.resultSet(["id", "condition", "action_service_class"], [
                ["7", "(query group: superuser)   ", "5"], ["8", "(any: [default])", "100"],
            ]),
            "FROM stv_wlm_qmr_config": Scripted.resultSet(["service_class", "rule_name", "action", "metric_name", "metric_operator", "metric_value",
                                                           "action_value"], [["100", "long_runner", "abort", "query_execution_time", ">", "120", ""]]),
        ])
        let snapshot = try await RedshiftOpsWorkload.read(on: session)
        #expect(snapshot.configurationVisibility == .shown && snapshot.problems.isEmpty && snapshot.isAutomatic && !snapshot.queriesMayBeOwnOnly)
        #expect(snapshot.queues.map(\.serviceClass) == [5, 14, 100])
        let auto = try #require(snapshot.queues.last)
        #expect(auto.title == "Default queue" && auto.slots == nil && auto.memoryPerSlot == nil && auto.timeout == nil && auto.queryGroupWildcard)
        #expect(auto.priority == "normal" && auto.concurrencyScaling == "auto" && auto.waitingCount == 1 && auto.runningCount == 1 && auto.executed == 498)
        #expect(auto.conditions == ["(any: [default])"] && auto.rules.map(\.summary) == ["query_execution_time > 120 → abort"])
        #expect(auto.queries.map(\.state) == ["Running", "QueuedWaiting"] && auto.queries[1].isWaiting && auto.queries[0].isRunning)
        #expect(snapshot.queues[0].conditions == ["(query group: superuser)"] && snapshot.queues[1].slots == 6 && snapshot.queues[0].priority.isEmpty)
    }

    @Test("A regular user is told the configuration is a superuser's, gets the queues their own queries are in, and isn't asked the rest")
    func regularUser() async throws {
        let session = OpsScript.session([
            "FROM pg_user": OpsScript.users,
            "FROM stv_wlm_query_state": Scripted.resultSet(Self.wlmColumns, [["9", "1", "2", "101", "1", nil, "Running", "0", "1", "normal"]]),
            "FROM stv_wlm_service_class_config": Scripted.resultSet(Self.configColumns, []),
        ])
        let snapshot = try await RedshiftOpsWorkload.read(on: session)
        #expect(snapshot.configurationVisibility == .superuserOnly && snapshot.configurationVisibility.note.contains("Only a superuser"))
        #expect(snapshot.queues.map(\.title) == ["Automatic WLM queue 101"] && snapshot.queues[0].runningCount == 1 && snapshot.queriesMayBeOwnOnly)
        #expect(session.sentSQL.count == 3 && !session.sentSQL.contains { $0.contains("stv_wlm_service_class_state") })

        let refused = OpsScript.session([
            "FROM pg_user": OpsScript.users,
            "FROM stv_wlm_query_state": Scripted.resultSet(Self.wlmColumns, []),
            "FROM stv_wlm_service_class_config": OpsScript.error("42501", "permission denied for relation stv_wlm_service_class_config"),
        ])
        #expect(try await RedshiftOpsWorkload.read(on: refused).configurationVisibility == .superuserOnly)
    }

    @Test("A Serverless workgroup's queues, rules, limits and query group are read from its settings, and a setting that isn't a list of queues is said so")
    func serverless() {
        let json = #"""
            [{"name": "dashboard", "user_role": ["analyst", "bi"], "query_group": ["dash*"], "query_group_wild_card": 1,
              "rules": [{"rule_name": "too_long", "predicate": [{"metric_name": "query_execution_time", "operator": ">", "value": 60},
                                                              {"metric_name": "scan_row_count", "operator": ">", "value": 1000000}],
                         "action": "abort"}]},
             {"name": "etl", "query_group": ["etl"]}]
            """#
        let workload = RedshiftOpsServerlessWorkload(parameters: [
            RedshiftAWSWorkgroup.Parameter(key: "wlm_json_configuration", value: json),
            RedshiftAWSWorkgroup.Parameter(key: "max_query_queue_time", value: "300"),
            RedshiftAWSWorkgroup.Parameter(key: "max_scan_row_count", value: "5000000"),
            RedshiftAWSWorkgroup.Parameter(key: "query_group", value: "default"),
            RedshiftAWSWorkgroup.Parameter(key: "search_path", value: "$user, public"),
        ])
        #expect(workload.problem.isEmpty && !workload.isEmpty && workload.queryGroup == "default")
        #expect(workload.queues.map(\.name) == ["dashboard", "etl"] && workload.queues[0].userRoles == ["analyst", "bi"])
        #expect(workload.queues[0].queryGroupWildcard && !workload.queues[1].queryGroupWildcard)
        #expect(workload.queues[0].rules.map(\.summary) == ["query_execution_time > 60 and scan_row_count > 1000000 → abort"])
        #expect(workload.limits.map(\.key) == ["max_query_queue_time", "max_scan_row_count"] && workload.limits[0].title == "Time in queue (seconds)")
        let broken = RedshiftOpsServerlessWorkload(parameters: [RedshiftAWSWorkgroup.Parameter(key: "wlm_json_configuration", value: "{not json")])
        #expect(broken.problem.contains("isn’t a list of queues") && broken.isEmpty)
        #expect(RedshiftOpsServerlessWorkload(parameters: []).isEmpty)
        #expect(RedshiftOpsWorkload.serverlessExplanation.count == 4 && RedshiftOpsWorkload.serverlessExplanation[0].contains("service class -1"))
    }

    @Test("The query group is set with an escaped literal, reset for an empty label, read back with unset as none, and explained: catches a label ending its literal early")
    func queryGroup() {
        #expect(RedshiftOpsQueryGroup.setSQL(#"o'neil \ reports"#) == #"SET query_group TO 'o''neil \\ reports'"#)
        #expect(RedshiftOpsQueryGroup.statement(for: "  ") == "RESET query_group" && RedshiftOpsQueryGroup.statement(for: " etl ") == "SET query_group TO 'etl'")
        #expect(RedshiftOpsQueryGroup.label(from: Scripted.result(["query_group"], [["unset"]])).isEmpty)
        #expect(RedshiftOpsQueryGroup.label(from: Scripted.result(["query_group"], [["etl "]])) == "etl")
        #expect(RedshiftOpsQueryGroup.label(from: RelationalResult()).isEmpty)
        #expect(RedshiftOpsQueryGroup.problem(with: "two\nlines") != nil && RedshiftOpsQueryGroup.problem(with: "fine label") == nil)
        let superuser = RedshiftOpsQueryGroup.notes(for: "superuser", deployment: .provisioned, viewer: OpsScript.alice)
        #expect(superuser.contains("Only a superuser’s statements run in the superuser queue."))
        let long = RedshiftOpsQueryGroup.notes(for: String(repeating: "q", count: 31), deployment: .serverless, viewer: nil)
        #expect(long.contains { $0.contains("first 30 characters") } && long.contains { $0.contains("workgroup’s queues") })
        #expect(RedshiftOpsQueryGroup.notes(for: "", deployment: .provisioned, viewer: nil).count == 1)
    }
}

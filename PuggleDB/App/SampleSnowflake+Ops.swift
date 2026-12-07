#if DEBUG
import Foundation
import PuggleDBKit

/// The made-up account's answers for the operations tools (Warehouses, Query History, Running Queries, Time Travel):
/// SHOW WAREHOUSES with every column Snowflake gives (COMPUTE_WH suspended, REPORTING_WH running a statement), a
/// warehouse's parameters and an object's retention, SHOW … HISTORY with a dropped database, schema and tables (one
/// named as a table there now, one past its retention), the query history and the queries running, a query's
/// operator statistics and SYSTEM$CANCEL_QUERY. What reads the history needs a warehouse: a session without one gets
/// error 000606, as Snowflake answers.
nonisolated extension SampleSnowflakeData {
    /// The answer when the statement is one of the operations tools'; nil for the rest.
    static func opsAnswer(_ text: String, upper: String, context: SnowflakeSessionContext) -> [RelationalEvent]? {
        if upper.hasPrefix("SHOW WAREHOUSES") { return opsWarehouses(context: context) }
        // A user's parameters are the access tools' (accessAnswer).
        if upper.hasPrefix("SHOW PARAMETERS"), !upper.contains(" IN USER ") { return opsParameters(upper) }
        if upper.hasPrefix("SHOW DATABASES HISTORY") { return opsDatabaseHistory() }
        if upper.hasPrefix("SHOW SCHEMAS HISTORY") { return opsSchemaHistory(upper) }
        if upper.hasPrefix("SHOW TABLES HISTORY") { return opsTableHistory(upper) }
        let needsWarehouse = upper.contains("INFORMATION_SCHEMA.QUERY_HISTORY") || upper.contains("GET_QUERY_OPERATOR_STATS")
        if needsWarehouse, context.warehouse.isEmpty {
            return [.message(SnowflakeError(.noWarehouse, code: 606, sqlState: "57P03",
                                            message: "No active warehouse selected in the current session.  Select an active warehouse with the 'use warehouse' command.")
                .serverMessage)]
        }
        if upper.contains("INFORMATION_SCHEMA.QUERY_HISTORY") { return opsQueryHistory(text, upper: upper) }
        if upper.contains("GET_QUERY_OPERATOR_STATS") { return opsOperatorStats() }
        if upper.hasPrefix("SELECT SYSTEM$CANCEL_QUERY(") {
            let id = text.split(separator: "'").dropFirst().first.map(String.init) ?? ""
            return show(["SYSTEM$CANCEL_QUERY('\(id.uppercased())')"], [["SYSTEM$CANCEL_QUERY('\(id.uppercased())')": "query [\(id)] terminated."]])
        }
        return nil
    }

    // MARK: Warehouses

    static let opsWarehouseColumns = ["name", "state", "type", "size", "min_cluster_count", "max_cluster_count", "started_clusters", "running", "queued",
                                      "is_default", "is_current", "auto_suspend", "auto_resume", "available", "provisioning", "quiescing", "other",
                                      "created_on", "resumed_on", "updated_on", "owner", "comment", "enable_query_acceleration",
                                      "query_acceleration_max_scale_factor", "resource_monitor", "scaling_policy", "owner_role_type"]

    private static func opsWarehouses(context: SnowflakeSessionContext) -> [RelationalEvent] {
        show(opsWarehouseColumns, warehouses.map { warehouse in
            let reporting = warehouse.name == "REPORTING_WH"
            return ["name": warehouse.name, "state": warehouse.state, "type": "STANDARD", "size": warehouse.size, "min_cluster_count": "1",
                    "max_cluster_count": reporting ? "2" : "1", "started_clusters": reporting ? "1" : "0", "running": reporting ? "1" : "0", "queued": "0",
                    "is_default": "N", "is_current": warehouse.name == context.warehouse ? "Y" : "N", "auto_suspend": reporting ? "600" : "60",
                    "auto_resume": "true", "available": reporting ? "100" : "", "provisioning": "0", "quiescing": "0", "other": "0",
                    "created_on": "2026-01-02 08:00:00.000 -0800", "resumed_on": "2026-12-06 08:00:00.000 -0800",
                    "updated_on": "2026-12-06 08:00:00.000 -0800", "owner": "SYSADMIN", "comment": reporting ? "Dashboards" : "Everyday queries",
                    "enable_query_acceleration": "false", "query_acceleration_max_scale_factor": "8", "resource_monitor": reporting ? "MONTHLY_LIMIT" : "null",
                    "scaling_policy": reporting ? "ECONOMY" : "STANDARD", "owner_role_type": "ROLE"]
        })
    }

    private static func opsParameters(_ upper: String) -> [RelationalEvent] {
        let columns = ["key", "value", "default", "level", "description", "type"]
        if let name = opsWord(after: " IN WAREHOUSE ", in: upper) {
            let own = name == "COMPUTE_WH"
            return show(columns, [
                ["key": "MAX_CONCURRENCY_LEVEL", "value": "8", "default": "8", "level": "", "type": "NUMBER"],
                ["key": SnowflakeWarehouseParameter.statementQueuedTimeout, "value": "0", "default": "0", "level": "", "type": "NUMBER"],
                ["key": SnowflakeWarehouseParameter.statementTimeout, "value": own ? "3600" : "172800", "default": "172800", "level": own ? "WAREHOUSE" : "",
                 "type": "NUMBER"],
            ])
        }
        guard upper.contains("'\(SnowflakeTimeTravel.retentionParameter)'") else { return show(columns, []) }
        let onOrders = opsWord(after: " IN TABLE ", in: upper) == "SHOP.PUBLIC.ORDERS"
        return show(columns, [["key": SnowflakeTimeTravel.retentionParameter, "value": onOrders ? "7" : "1", "default": "1", "level": onOrders ? "TABLE" : "",
                               "description": "number of days to retain the old version of deleted/updated data", "type": "NUMBER"]])
    }

    // MARK: Time Travel

    /// A time some hours before now, as SHOW writes it.
    private static func opsAgo(hours: Double) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS Z"
        return formatter.string(from: Date().addingTimeInterval(-hours * 3600))
    }

    private static func opsDatabaseHistory() -> [RelationalEvent] {
        show(["created_on", "name", "is_default", "is_current", "origin", "owner", "comment", "options", "retention_time", "kind", "dropped_on"], [
            ["name": "SHOP", "kind": "STANDARD", "owner": "SYSADMIN", "retention_time": "1"],
            ["name": "SNOWFLAKE", "kind": "APPLICATION", "origin": "SNOWFLAKE"],
            ["name": "OLD_SHOP", "kind": "STANDARD", "owner": "SYSADMIN", "retention_time": "1", "dropped_on": opsAgo(hours: 5),
             "created_on": "2025-03-01 08:00:00.000 -0800"],
        ])
    }

    private static func opsSchemaHistory(_ upper: String) -> [RelationalEvent] {
        let columns = ["created_on", "name", "is_default", "is_current", "database_name", "owner", "comment", "options", "retention_time", "dropped_on"]
        guard upper.contains("IN DATABASE SHOP ") || upper.hasSuffix("IN DATABASE SHOP") else { return show(columns, []) }
        return show(columns, [
            ["name": "INFORMATION_SCHEMA", "database_name": "SHOP", "retention_time": "1"],
            ["name": "PUBLIC", "database_name": "SHOP", "owner": "SYSADMIN", "retention_time": "1"],
            ["name": "STAGING", "database_name": "SHOP", "owner": "SYSADMIN", "retention_time": "1", "dropped_on": opsAgo(hours: 3)],
        ])
    }

    private static func opsTableHistory(_ upper: String) -> [RelationalEvent] {
        let columns = tableColumns + ["dropped_on", "is_dynamic"]
        guard upper.contains("IN DATABASE SHOP ") || upper.contains("IN SCHEMA SHOP.PUBLIC ") else { return show(columns, []) }
        func row(_ name: String, rows: Int, extra: [String: String] = [:]) -> [String: String] {
            ["created_on": "2026-01-02 08:00:00.000 -0800", "name": name, "database_name": "SHOP", "schema_name": "PUBLIC", "kind": "TABLE", "rows": String(rows),
             "bytes": String(1024 * rows), "owner": "SYSADMIN", "retention_time": "1", "is_external": "N", "is_event": "N", "is_hybrid": "N", "is_iceberg": "N",
             "is_dynamic": "N"].merging(extra) { _, new in new }
        }
        return show(columns, tables.filter { !$0.isView }.map { row($0.name, rows: $0.rows.count) } + [
            row("ORDERS", rows: 12, extra: ["dropped_on": opsAgo(hours: 1), "comment": "Before the import"]),
            row("ARCHIVE_2025", rows: 40, extra: ["dropped_on": opsAgo(hours: 72)]),
        ])
    }

    // MARK: Queries

    /// The query history: a statement that ran, one that failed and one still running, all on REPORTING_WH.
    static func opsQueryRecords() -> [[String: String]] {
        func ago(minutes: Double) -> String { opsAgo(hours: minutes / 60) }
        let common = ["DATABASE_NAME": "SHOP", "SCHEMA_NAME": "PUBLIC", "USER_NAME": "PUGGLE", "ROLE_NAME": "SYSADMIN", "WAREHOUSE_NAME": "REPORTING_WH",
                      "WAREHOUSE_SIZE": "Small", "QUERY_TAG": ""]
        return [
            common.merging(["QUERY_ID": queryID(901), "QUERY_TEXT": "SELECT * FROM SHOP.PUBLIC.ORDERS WHERE TOTAL > 100", "QUERY_TYPE": "SELECT",
                            "SESSION_ID": "1001", "EXECUTION_STATUS": "SUCCESS", "START_TIME": ago(minutes: 10), "END_TIME": ago(minutes: 9.98),
                            "TOTAL_ELAPSED_TIME": "1200", "COMPILATION_TIME": "150", "EXECUTION_TIME": "1050", "BYTES_SCANNED": "4096",
                            "ROWS_PRODUCED": "2"]) { _, new in new },
            common.merging(["QUERY_ID": queryID(902), "QUERY_TEXT": "SELECT * FROM SHOP.PUBLIC.ORDRES", "QUERY_TYPE": "SELECT", "SESSION_ID": "1001",
                            "EXECUTION_STATUS": "FAILED_WITH_ERROR", "ERROR_CODE": "002003",
                            "ERROR_MESSAGE": "SQL compilation error:\nObject 'SHOP.PUBLIC.ORDRES' does not exist or not authorized.",
                            "START_TIME": ago(minutes: 20), "END_TIME": ago(minutes: 20), "TOTAL_ELAPSED_TIME": "85"]) { _, new in new },
            common.merging(["QUERY_ID": queryID(903), "QUERY_TEXT": "CREATE TABLE SHOP.PUBLIC.ORDERS_BIG AS SELECT * FROM SHOP.PUBLIC.ORDERS",
                            "QUERY_TYPE": "CREATE_TABLE_AS_SELECT", "SESSION_ID": "1002", "EXECUTION_STATUS": "RUNNING", "START_TIME": ago(minutes: 2),
                            "TOTAL_ELAPSED_TIME": "120000"]) { _, new in new },
        ]
    }

    private static func opsQueryHistory(_ text: String, upper: String) -> [RelationalEvent] {
        var records = opsQueryRecords()
        if upper.contains("IN ('RUNNING'") {
            // The running ones, and the statement reading them, which is running too.
            records = records.filter { $0["EXECUTION_STATUS"] == "RUNNING" }
            records.append(["QUERY_ID": queryID(904), "QUERY_TEXT": text, "QUERY_TYPE": "SELECT", "SESSION_ID": "1003", "USER_NAME": "PUGGLE",
                            "WAREHOUSE_NAME": "COMPUTE_WH", "EXECUTION_STATUS": "RUNNING", "START_TIME": opsAgo(hours: 0)])
        } else if upper.contains("IN ('SUCCESS')") {
            records = records.filter { $0["EXECUTION_STATUS"] == "SUCCESS" }
        } else if upper.contains("IN ('FAILED_WITH_ERROR'") {
            records = records.filter { $0["EXECUTION_STATUS"]?.hasPrefix("FAILED") == true }
        }
        if let warehouse = opsLiteral(after: "WAREHOUSE_NAME => ", in: text) { records = records.filter { $0["WAREHOUSE_NAME"] == warehouse } }
        if let session = opsWord(after: "SESSION_ID => ", in: upper)?.trimmingCharacters(in: CharacterSet(charactersIn: ",)")) {
            records = records.filter { $0["SESSION_ID"] == session }
        }
        if let limit = opsWord(after: "\nLIMIT ", in: upper).flatMap({ Int($0) }) { records = Array(records.prefix(limit)) }
        return show(SnowflakeQueryHistory.columns, records)
    }

    /// A query's operator statistics: a scan, a filter and the result.
    private static func opsOperatorStats() -> [RelationalEvent] {
        let id = queryID(901)
        return show(["QUERY_ID", "STEP_ID", "OPERATOR_ID", "PARENT_OPERATORS", "OPERATOR_TYPE", "OPERATOR_STATISTICS", "EXECUTION_TIME_BREAKDOWN",
                     "OPERATOR_ATTRIBUTES"], [
            ["QUERY_ID": id, "STEP_ID": "1", "OPERATOR_ID": "0", "OPERATOR_TYPE": "Result", "OPERATOR_STATISTICS": #"{"input_rows":2}"#,
             "EXECUTION_TIME_BREAKDOWN": #"{"overall_percentage":0.05,"processing":0.05}"#,
             "OPERATOR_ATTRIBUTES": #"{"expressions":["ORDERS.ID","ORDERS.TOTAL"]}"#],
            ["QUERY_ID": id, "STEP_ID": "1", "OPERATOR_ID": "1", "PARENT_OPERATORS": "[0]", "OPERATOR_TYPE": "Filter",
             "OPERATOR_STATISTICS": #"{"input_rows":3,"output_rows":2}"#, "EXECUTION_TIME_BREAKDOWN": #"{"overall_percentage":0.15,"processing":0.15}"#,
             "OPERATOR_ATTRIBUTES": #"{"filter_condition":"ORDERS.TOTAL > 100"}"#],
            ["QUERY_ID": id, "STEP_ID": "1", "OPERATOR_ID": "2", "PARENT_OPERATORS": "[1]", "OPERATOR_TYPE": "TableScan",
             "OPERATOR_STATISTICS": #"{"output_rows":3,"io":{"bytes_scanned":4096},"pruning":{"partitions_scanned":1,"partitions_total":1}}"#,
             "EXECUTION_TIME_BREAKDOWN": #"{"overall_percentage":0.8,"local_disk_io":0.3,"processing":0.5}"#,
             "OPERATOR_ATTRIBUTES": #"{"table_name":"SHOP.PUBLIC.ORDERS","columns":["ID","TOTAL"]}"#],
        ])
    }

    // MARK: Reading the statement

    /// Whether a statement names one of the made-up query history's queries (901 to 904), whose profiles are these
    /// tools' answers: a plan's run reads its own statement's, numbered as the session counts its queries (toolsAnswer).
    static func namesHistoryQuery(_ upper: String) -> Bool {
        (901...904).contains { upper.contains(queryID($0).uppercased()) }
    }

    /// The word after `marker`, up to the next space.
    private static func opsWord(after marker: String, in upper: String) -> String? {
        guard let range = upper.range(of: marker) else { return nil }
        return upper[range.upperBound...].split(whereSeparator: \.isWhitespace).first.map(String.init)
    }

    /// The text of the quoted literal after `marker`.
    private static func opsLiteral(after marker: String, in text: String) -> String? {
        guard let range = text.range(of: marker), text[range.upperBound...].hasPrefix("'") else { return nil }
        return text[text.index(after: range.upperBound)...].split(separator: "'", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
    }
}
#endif

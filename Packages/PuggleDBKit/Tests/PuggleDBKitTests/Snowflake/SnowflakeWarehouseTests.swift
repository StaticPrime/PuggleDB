import Foundation
import Testing
@testable import PuggleDBKit

/// Warehouses: SHOW WAREHOUSES's rows, sizes and their credits, and the statements that start, suspend, resize, stop,
/// make, change and drop one, each saying what it does to credits.
@Suite("Snowflake warehouses")
struct SnowflakeWarehouseTests {
    static let columns = ["name", "state", "type", "size", "min_cluster_count", "max_cluster_count", "started_clusters", "running", "queued", "is_default",
                          "is_current", "auto_suspend", "auto_resume", "available", "provisioning", "quiescing", "other", "created_on", "resumed_on",
                          "updated_on", "owner", "comment", "enable_query_acceleration", "query_acceleration_max_scale_factor", "resource_monitor",
                          "actives", "pendings", "failed", "suspended", "uuid", "scaling_policy", "budget", "owner_role_type", "resource_constraint"]

    static let list = SnowflakeCanned.show(columns, [
        ["name": "REPORTING_WH", "state": "STARTED", "type": "STANDARD", "size": "Small", "min_cluster_count": "1", "max_cluster_count": "3",
         "started_clusters": "2", "running": "4", "queued": "1", "is_default": "N", "is_current": "N", "auto_suspend": "600", "auto_resume": "true",
         "owner": "SYSADMIN", "comment": "Dashboards", "enable_query_acceleration": "true", "query_acceleration_max_scale_factor": "4",
         "resource_monitor": "MONTHLY", "scaling_policy": "ECONOMY", "created_on": "2026-01-02 08:00:00.000 -0800"],
        ["name": "COMPUTE_WH", "state": "SUSPENDED", "type": "STANDARD", "size": "X-Small", "min_cluster_count": "1", "max_cluster_count": "1",
         "started_clusters": "0", "running": "0", "queued": "0", "is_default": "Y", "is_current": "Y", "auto_suspend": "0", "auto_resume": "false",
         "owner": "ACCOUNTADMIN", "comment": "", "enable_query_acceleration": "false", "resource_monitor": "null", "scaling_policy": "STANDARD"],
        ["name": "SP_WH", "state": "RESIZING", "type": "SNOWPARK-OPTIMIZED", "size": "Medium", "resource_constraint": "MEMORY_16X"],
    ])

    static func warehouses() async throws -> [SnowflakeWarehouse] {
        try await SnowflakeWarehouses.list(on: SnowflakeCanned.session(["SHOW WAREHOUSES": list]))
    }

    @Test("SHOW WAREHOUSES: state, size, clusters, statements running and queued, auto-suspend (0 is never), auto-resume, monitor (null is none)")
    func listing() async throws {
        let warehouses = try await Self.warehouses()
        #expect(warehouses.map(\.name) == ["COMPUTE_WH", "REPORTING_WH", "SP_WH"])
        let compute = try #require(warehouses.first)
        #expect(compute.state == .suspended && !compute.state.isRunning && compute.size == .xSmall && compute.autoSuspendSeconds == nil)
        #expect(compute.autoSuspendText == "Never" && !compute.autoResume && compute.resourceMonitor == nil && compute.isCurrent && compute.isDefault)
        #expect(compute.clustersText == "1" && !compute.isMultiCluster)
        let reporting = warehouses[1]
        #expect(reporting.state == .started && reporting.state.title == "Started" && reporting.running == 4 && reporting.queued == 1)
        #expect(reporting.clustersText == "1–3" && reporting.isMultiCluster && reporting.startedClusters == 2 && reporting.scalingPolicy == "ECONOMY")
        #expect(reporting.autoSuspendSeconds == 600 && reporting.autoSuspendText == "10 min" && reporting.autoResume && reporting.resourceMonitor == "MONTHLY")
        #expect(reporting.enableQueryAcceleration && reporting.queryAccelerationMaxScaleFactor == 4 && reporting.comment == "Dashboards")
        let snowpark = warehouses[2]
        #expect(snowpark.state == .resizing && snowpark.state.isRunning && snowpark.type == .snowparkOptimized && snowpark.resourceConstraint == "MEMORY_16X")
    }

    @Test("Sizes as SHOW lists them and SQL writes them, with a standard warehouse's credits an hour doubling from X-Small's 1")
    func sizes() {
        #expect(SnowflakeWarehouseSize(listed: "X-Small") == .xSmall && SnowflakeWarehouseSize(listed: "XSMALL") == .xSmall)
        #expect(SnowflakeWarehouseSize(listed: "2X-Large") == .xxLarge && SnowflakeWarehouseSize(listed: "X2LARGE") == .xxLarge)
        #expect(SnowflakeWarehouseSize(listed: "XXXLARGE") == .xxxLarge && SnowflakeWarehouseSize(listed: "6X-Large") == .x6Large)
        #expect(SnowflakeWarehouseSize(listed: "huge") == nil)
        #expect(SnowflakeWarehouseSize.allCases.map(\.standardCreditsPerHour) == [1, 2, 4, 8, 16, 32, 64, 128, 256, 512])
        #expect(SnowflakeWarehouseSize.x4Large.title == "4X-Large" && SnowflakeWarehouseSize.x4Large.rawValue == "X4LARGE")
        #expect(SnowflakeWarehouseType(listed: "snowpark-optimized") == .snowparkOptimized && SnowflakeWarehouseType.snowparkOptimized.sql == "'SNOWPARK-OPTIMIZED'")
    }

    @Test("RESUME says it uses credits, at the size's rate per cluster; one running already, SUSPEND and ABORT ALL QUERIES don't")
    func startAndStop() async throws {
        let warehouses = try await Self.warehouses()
        let compute = warehouses[0], reporting = warehouses[1]
        let resume = SnowflakeWarehouses.resume(compute)
        #expect(resume.statements == ["ALTER WAREHOUSE COMPUTE_WH RESUME IF SUSPENDED"])
        #expect(resume.credits?.contains("Uses credits: COMPUTE_WH starts, and uses 1 credit an hour (X-Small)") == true)
        #expect(resume.credits?.contains("billed by the second") == true)
        #expect(resume.notes.contains { $0.contains("Auto-suspend is off") })
        #expect(SnowflakeWarehouses.resume(reporting).credits == nil)
        var stopped = reporting
        stopped.state = .suspended
        #expect(SnowflakeWarehouses.resume(stopped).credits?.contains("2 credits an hour (Small) for each running cluster") == true)

        let suspend = SnowflakeWarehouses.suspend(reporting)
        #expect(suspend.statements == ["ALTER WAREHOUSE REPORTING_WH SUSPEND"] && suspend.credits == nil)
        #expect(suspend.notes.contains { $0.contains("Auto-resume is on") })
        let abort = SnowflakeWarehouses.abortAllQueries(reporting)
        #expect(abort.statements == ["ALTER WAREHOUSE REPORTING_WH ABORT ALL QUERIES"] && abort.credits == nil)
        #expect(abort.notes.first == "5 statements were running or queued on it when the list was read.")
        var one = reporting
        (one.running, one.queued) = (1, 0)
        #expect(SnowflakeWarehouses.abortAllQueries(one).notes.first == "1 statement was running or queued on it when the list was read.")
        #expect(SnowflakeWarehouses.drop(compute).statements == ["DROP WAREHOUSE COMPUTE_WH"])
        #expect(SnowflakeWarehouses.drop(compute).notes.contains { $0.contains("UNDROP doesn't take warehouses") })
        #expect(SnowflakeWarehouses.suspend(SnowflakeWarehouse(name: "night shift")).statements == ["ALTER WAREHOUSE \"night shift\" SUSPEND"])
    }

    @Test("Resizing a running warehouse up says it uses more credits from now on (and may wait for the new size); a suspended one stays suspended")
    func resize() async throws {
        let warehouses = try await Self.warehouses()
        let up = SnowflakeWarehouses.resize(warehouses[1], to: .large, waitForCompletion: true)
        #expect(up.statements == ["ALTER WAREHOUSE REPORTING_WH SET WAREHOUSE_SIZE = LARGE WAIT_FOR_COMPLETION = TRUE"])
        #expect(up.credits == "Uses more credits: from now on REPORTING_WH uses 8 credits an hour (Large) while it runs, rather than at Small's.")
        let down = SnowflakeWarehouses.resize(warehouses[1], to: .xSmall)
        #expect(down.statements == ["ALTER WAREHOUSE REPORTING_WH SET WAREHOUSE_SIZE = XSMALL"] && down.credits == nil)
        let suspended = SnowflakeWarehouses.resize(warehouses[0], to: .medium, waitForCompletion: true)
        #expect(suspended.statements == ["ALTER WAREHOUSE COMPUTE_WH SET WAREHOUSE_SIZE = MEDIUM"] && suspended.credits == nil)
        #expect(suspended.notes.first?.contains("stays suspended") == true && suspended.notes.first?.contains("4 credits an hour") == true)
        let snowpark = SnowflakeWarehouses.resize(warehouses[2], to: .large)
        #expect(snowpark.credits?.contains("Snowpark-optimized Large warehouse's rate") == true)
    }

    @Test("CREATE WAREHOUSE writes every setting; made suspended it uses no credits, otherwise it says it starts")
    func create() {
        var settings = SnowflakeWarehouseSettings(name: "etl_wh")
        settings.comment = "Nightly 'loads'"
        let suspended = SnowflakeWarehouses.create(settings)
        #expect(suspended.statements == ["""
            CREATE WAREHOUSE "etl_wh"
              WAREHOUSE_TYPE = STANDARD
              WAREHOUSE_SIZE = XSMALL
              AUTO_SUSPEND = 600
              AUTO_RESUME = TRUE
              INITIALLY_SUSPENDED = TRUE
              COMMENT = 'Nightly ''loads'''
            """])
        #expect(suspended.credits == nil && suspended.notes.first?.contains("made suspended") == true)
        settings = SnowflakeWarehouseSettings(name: "BIG_WH")
        settings.size = .xLarge
        settings.initiallySuspended = false
        settings.autoSuspendSeconds = nil
        settings.maxClusterCount = 4
        settings.scalingPolicy = .economy
        settings.enableQueryAcceleration = true
        settings.statementTimeoutSeconds = 3600
        settings.resourceMonitor = "MONTHLY"
        let started = SnowflakeWarehouses.create(settings)
        #expect(started.statements == ["""
            CREATE WAREHOUSE BIG_WH
              WAREHOUSE_TYPE = STANDARD
              WAREHOUSE_SIZE = XLARGE
              AUTO_SUSPEND = NULL
              AUTO_RESUME = TRUE
              INITIALLY_SUSPENDED = FALSE
              MIN_CLUSTER_COUNT = 1
              MAX_CLUSTER_COUNT = 4
              SCALING_POLICY = ECONOMY
              ENABLE_QUERY_ACCELERATION = TRUE
              QUERY_ACCELERATION_MAX_SCALE_FACTOR = 8
              RESOURCE_MONITOR = MONTHLY
              STATEMENT_TIMEOUT_IN_SECONDS = 3600
            """])
        #expect(started.credits?.contains("BIG_WH starts as soon as it's made, and uses 16 credits an hour (X-Large)") == true)
        #expect(started.notes.contains { $0.contains("Auto-suspend is off") } && started.notes.contains { $0.contains("Enterprise Edition") })
        #expect(started.notes.contains { $0.contains("Up to 4 clusters") } && started.notes.contains { $0.contains("Query acceleration uses credits") })
    }

    @Test("ALTER WAREHOUSE sets what changed, unsets what was taken away, renames last, and says when it uses more credits")
    func alter() async throws {
        let reporting = try await Self.warehouses()[1]
        let parameters = SnowflakeWarehouses.parameters(from: Scripted.result(["key", "value", "default", "level", "description", "type"], [
            ["MAX_CONCURRENCY_LEVEL", "8", "8", "", "", "NUMBER"],
            ["STATEMENT_QUEUED_TIMEOUT_IN_SECONDS", "0", "0", "", "", "NUMBER"],
            ["STATEMENT_TIMEOUT_IN_SECONDS", "7200", "172800", "WAREHOUSE", "", "NUMBER"],
        ]))
        let old = SnowflakeWarehouseSettings(reporting, parameters: parameters)
        #expect(old.statementTimeoutSeconds == 7200 && old.statementQueuedTimeoutSeconds == nil && old.resourceMonitor == "MONTHLY")
        #expect(old.size == .small && old.maxClusterCount == 3 && old.scalingPolicy == .economy && !old.initiallySuspended)
        #expect(SnowflakeWarehouses.alter(old, to: old).statements.isEmpty)

        var new = old
        new.size = .medium
        new.autoSuspendSeconds = 1800
        new.statementTimeoutSeconds = nil
        new.statementQueuedTimeoutSeconds = 600
        new.resourceMonitor = ""
        new.comment = ""
        new.name = "REPORTS"
        let change = SnowflakeWarehouses.alter(old, to: new, state: .started)
        #expect(change.statements == [
            "ALTER WAREHOUSE REPORTING_WH SET WAREHOUSE_SIZE = MEDIUM\n  AUTO_SUSPEND = 1800\n  STATEMENT_QUEUED_TIMEOUT_IN_SECONDS = 600",
            "ALTER WAREHOUSE REPORTING_WH UNSET STATEMENT_TIMEOUT_IN_SECONDS, RESOURCE_MONITOR, COMMENT",
            "ALTER WAREHOUSE REPORTING_WH RENAME TO REPORTS",
        ])
        #expect(change.credits == "Uses more credits: from now on it uses 4 credits an hour (Medium) while it runs.")
        #expect(change.notes.contains { $0.contains("30 min") } && change.notes.contains { $0.contains("longer after its last query") })
        #expect(change.notes.contains { $0.contains("ACCOUNTADMIN") } && change.notes.contains { $0.contains("old name") })

        var typed = old
        typed.type = .snowparkOptimized
        let typeChange = SnowflakeWarehouses.alter(old, to: typed)
        #expect(typeChange.statements == ["ALTER WAREHOUSE REPORTING_WH SET WAREHOUSE_TYPE = 'SNOWPARK-OPTIMIZED'"])
        #expect(typeChange.notes.contains { $0.contains("only while it's suspended") })
    }

    @Test("Settings that can't be written say why; durations read as people say them")
    func problemsAndWords() {
        var settings = SnowflakeWarehouseSettings(name: " ")
        #expect(SnowflakeWarehouses.problem(with: settings) == "Type a name for the warehouse.")
        settings.name = "WH"
        settings.minClusterCount = 3
        settings.maxClusterCount = 2
        #expect(SnowflakeWarehouses.problem(with: settings) == "The most clusters can't be fewer than the fewest.")
        settings.maxClusterCount = 3
        settings.queryAccelerationMaxScaleFactor = 101
        #expect(SnowflakeWarehouses.problem(with: settings)?.contains("0 to 100") == true)
        settings.queryAccelerationMaxScaleFactor = 0
        #expect(SnowflakeWarehouses.problem(with: settings) == nil)
        #expect([nil, 0, 45, 60, 90, 600, 3600, 5400, 86_400].map(SnowflakeWarehouses.durationText)
            == ["Never", "Never", "45 s", "1 min", "90 s", "10 min", "1 h", "1 h 30 min", "24 h"])
        #expect(SnowflakeWarehouses.parametersSQL(of: "night shift") == "SHOW PARAMETERS IN WAREHOUSE \"night shift\"")
    }
}

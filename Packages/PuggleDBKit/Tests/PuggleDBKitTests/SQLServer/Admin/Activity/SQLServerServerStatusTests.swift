import Foundation
import Testing
@testable import PuggleDBKit

/// Server Status: readings and the rates between them, processes and blocking chains, waits by category, file I/O,
/// expensive queries, locks, stopping a session, and the Azure SQL Database variant.
@Suite("SQL Server server status", .timeLimit(.minutes(1)))
struct SQLServerServerStatusTests {
    // MARK: Overview

    private static func sampleReply(ticks: Int64, cpu: Int64, io: Int64, batches: Int64, start: String = "2026-11-29T08:00:00.000") -> [RelationalEvent] {
        ServerAdminTest.rows(["sampled_at", "ms_ticks", "cpu_count", "sql_cpu_ms", "io_bytes", "batch_requests", "user_sessions", "active_requests", "server_start"],
                             [["2026-11-29T12:00:00.000", String(ticks), "4", String(cpu), String(io), String(batches), "12", "3", start]])
            + ServerAdminTest.rows(["wait_type", "tasks"], [["LCK_M_X", "2"], ["WAITFOR", "5"], ["SLEEP_TASK", "9"], ["PAGEIOLATCH_SH", "1"]])
    }

    @Test("A reading counts waiting tasks without idle sleeps or WAITFOR, and reads the server’s counters: catches a waiting-tasks chart full of background sleeps")
    func sampleReading() async throws {
        let session = ServerAdminSession(replies: [("sys.dm_os_sys_info", Self.sampleReply(ticks: 1_000, cpu: 500, io: 1_048_576, batches: 40))])
        let sample = try await SQLServerServerStatus.sample(session: session)
        #expect(sample.waitingTasks == 3)
        #expect(sample.ticks == 1_000 && sample.processorCount == 4 && sample.processorMilliseconds == 500)
        #expect(sample.ioBytes == 1_048_576 && sample.batchRequests == 40 && sample.userSessions == 12 && sample.activeRequests == 3)
        #expect(sample.serverStart == ServerAdminTest.utc("2026-11-29T08:00:00"))
        #expect(session.sentSQL.first?.contains("process_kernel_time_ms + si.process_user_time_ms") == true)
    }

    @Test("Rates divide by the ticks between readings and the processor count: catches a processor chart above 100% on a four-core server")
    func activityRates() {
        let earlier = SQLServerActivitySample(time: ServerAdminTest.utc("2026-11-29T12:00:00"), ticks: 10_000, processorCount: 4, processorMilliseconds: 1_000,
                                              ioBytes: 0, batchRequests: 100, serverStart: ServerAdminTest.utc("2026-11-29T08:00:00"))
        var later = earlier
        later.time = earlier.time.addingTimeInterval(2)
        later.ticks = 12_000
        later.processorMilliseconds = 5_000
        later.ioBytes = 4 * 1_048_576
        later.batchRequests = 300
        later.waitingTasks = 7
        let rates = SQLServerServerStatus.rates(from: earlier, to: later)
        #expect(rates?.processorTime == 50 && rates?.databaseIO == 2 && rates?.batchRequests == 100 && rates?.waitingTasks == 7 && rates?.interval == 2)

        var restarted = later
        restarted.serverStart = ServerAdminTest.utc("2026-11-29T12:00:01")
        #expect(SQLServerServerStatus.rates(from: earlier, to: restarted) == nil)
        var cleared = later
        cleared.batchRequests = 5
        #expect(SQLServerServerStatus.rates(from: earlier, to: cleared) == nil)
        #expect(SQLServerServerStatus.rates(from: later, to: later) == nil)
    }

    @Test("A database dropped between readings takes its bytes out of the total, and the rates go on from the databases both readings have: catches every chart blank after a DROP DATABASE")
    func ioWhenADatabaseGoes() async throws {
        let earlier = SQLServerActivitySample(time: ServerAdminTest.utc("2026-11-29T12:00:00"), ticks: 10_000, processorCount: 4, processorMilliseconds: 1_000,
                                              ioBytes: 10 * 1_048_576, ioBytesByDatabase: [1: 2 * 1_048_576, 7: 8 * 1_048_576], batchRequests: 100)
        var later = earlier
        later.ticks = 12_000
        later.processorMilliseconds = 3_000
        // Database 7 was dropped and 9 made; master did 1 MB, and 9 has done 2 MB since it was made.
        later.ioBytesByDatabase = [1: 3 * 1_048_576, 9: 2 * 1_048_576]
        later.ioBytes = 5 * 1_048_576
        let rates = try #require(SQLServerServerStatus.rates(from: earlier, to: later))
        #expect(rates.databaseIO == 1.5 && rates.processorTime == 25)
        // Without the bytes by database (Azure SQL Database), a smaller total still voids the reading.
        var azure = later
        azure.ioBytesByDatabase = [:]
        #expect(SQLServerServerStatus.rates(from: earlier, to: azure) == nil)
        let session = ServerAdminSession(replies: [("sys.dm_os_sys_info", ServerAdminTest.rows(["sampled_at", "io_bytes", "io_by_database"],
                                                                                                [["2026-11-29T12:00:00.000", "300", "1:100,5:200,x:9"]])
                                                    + ServerAdminTest.rows(["wait_type", "tasks"], []))])
        #expect(try await SQLServerServerStatus.sample(session: session).ioBytesByDatabase == [1: 100, 5: 200])
    }

    @Test("Azure SQL Database reads its own files and sessions, has no processor counters, and keeps resource statistics: catches an Azure Server Status that fails on sys.dm_os_sys_info")
    func azureOverview() async throws {
        let session = ServerAdminSession(server: ServerAdminTest.azure, defaultDatabase: "shop", replies: [
            ("sys.dm_db_resource_stats", ServerAdminTest.rows(["end_time", "avg_cpu_percent", "avg_data_io_percent", "avg_log_write_percent",
                                                                "avg_memory_usage_percent", "xtp_storage_percent", "max_worker_percent", "max_session_percent",
                                                                "avg_instance_cpu_percent", "avg_instance_memory_percent", "dtu_limit", "cpu_limit"],
                                                               [["2026-11-29T12:00:15.000", "12.5", "3.25", "1", "40", nil, "2", "1.5", "7", "30", nil, "2"]])),
            ("sampled_at", ServerAdminTest.rows(["sampled_at", "io_bytes", "batch_requests", "user_sessions", "active_requests"],
                                                [["2026-11-29T12:00:00.000", "2048", "77", "4", "1"]]) + ServerAdminTest.rows(["wait_type", "tasks"], [])),
        ])
        let sample = try await SQLServerServerStatus.sample(session: session)
        #expect(sample.processorMilliseconds == nil && sample.ticks == nil && sample.ioBytes == 2_048 && sample.batchRequests == 77)
        let query = try #require(session.sentSQL.first)
        #expect(!query.contains("sys.dm_os_sys_info") && query.contains("sys.dm_io_virtual_file_stats(DB_ID(), NULL)") && query.contains("s.database_id = DB_ID()"))
        let statistics = try await SQLServerServerStatus.resourceStatistics(session: session)
        #expect(statistics.count == 1 && statistics[0].cpuPercent == 12.5 && statistics[0].dataIOPercent == 3.25 && statistics[0].inMemoryStoragePercent == nil)
        #expect(statistics[0].cpuLimit == 2 && statistics[0].end == ServerAdminTest.utc("2026-11-29T12:00:15"))

        let box = ServerAdminSession(replies: [])
        await #expect(throws: DatabaseError.self) { try await SQLServerServerStatus.resourceStatistics(session: box) }
        #expect(box.calls.isEmpty)
    }

    // MARK: Processes

    private static let processColumns = ["session_id", "login_time", "is_user_process", "login_name", "database_name", "task_state", "command", "program_name",
                                         "host_name", "client_net_address", "wait_duration_ms", "wait_type", "wait_resource", "blocked_by", "memory_kb",
                                         "workload_group", "status", "open_transaction_count", "percent_complete", "cpu_ms", "reads", "writes", "logical_reads",
                                         "request_start", "last_request_start", "last_request_end", "is_own"]

    private static func process(_ id: Int, blockedBy: Int? = nil, wait: Int64 = 0, status: String = "running", open: Int = 0, user: Bool = true,
                                own: Bool = false) -> RelationalRow {
        [String(id), "2026-11-29T09:00:00.123", user ? "1" : "0", "app", "shop", status == "sleeping" ? nil : "SUSPENDED", status == "sleeping" ? nil : "UPDATE",
         "Orders API", "web1", "10.0.0.5", String(wait), blockedBy == nil ? nil : "LCK_M_X", blockedBy == nil ? nil : "KEY: 5:72057594043039744 (8194443284a0)",
         blockedBy.map(String.init), "160", "default", status, String(open), nil, "12", "3", "1", "50", nil, "2026-11-29T09:30:00.000", nil, own ? "1" : "0"]
    }

    @Test("A sleeping session holding a transaction heads its chain, and every session below it is counted: catches the missed blocker that runs nothing")
    func sleepingHeadBlocker() async throws {
        let session = ServerAdminSession(replies: [("FROM sys.dm_exec_sessions AS s", ServerAdminTest.rows(Self.processColumns, [
            Self.process(51, status: "sleeping", open: 1),
            Self.process(52, blockedBy: 51, wait: 9_000),
            Self.process(53, blockedBy: 52, wait: 4_000),
            Self.process(54, blockedBy: 51, wait: 12_000),
            Self.process(60, own: true),
        ]))])
        let processes = try await SQLServerServerStatus.processes(session: session)
        let head = try #require(processes.first { $0.sessionID == 51 })
        #expect(head.isHeadBlocker && head.blockedSessionCount == 3 && head.command == nil && head.openTransactionCount == 1)
        #expect(processes.first { $0.sessionID == 52 }?.isHeadBlocker == false && processes.first { $0.sessionID == 52 }?.blockedSessionCount == 1)
        #expect(processes.first { $0.sessionID == 60 }?.isOwnSession == true)
        #expect(head.id == "51@2026-11-29T09:00:00.123" && head.loginTime == ServerAdminTest.utc("2026-11-29T09:00:00.123"))

        let chains = SQLServerServerStatus.blockingChains(in: processes)
        #expect(chains.count == 1 && chains[0].process.sessionID == 51 && chains[0].blockedCount == 3)
        #expect(chains[0].waiters.map(\.process.sessionID) == [54, 52] && chains[0].waiters[1].waiters.map(\.process.sessionID) == [53])
        #expect(chains[0].longestWaitMilliseconds == 12_000)
    }

    @Test("Sessions blocking each other in a circle make no chain, and an orphaned transaction is a special blocker rather than session -2: catches a walk that never ends")
    func cyclesAndSpecialBlockers() throws {
        let rows = SQLServerServerAdmin.Rows(Scripted.result(Self.processColumns, [Self.process(70, blockedBy: 71), Self.process(71, blockedBy: 70),
                                                                                   Self.process(72, blockedBy: -2, wait: 100)]))
        let processes = SQLServerStatusReading.markingBlockers(try rows.all.map(SQLServerStatusReading.process(from:)))
        #expect(SQLServerServerStatus.blockingChains(in: processes).isEmpty)
        let anyHead = processes.contains { $0.isHeadBlocker }
        #expect(!anyHead)
        let orphan = try #require(processes.first { $0.sessionID == 72 })
        #expect(orphan.blockedBy == nil && orphan.specialBlocker == .orphanedDistributedTransaction && orphan.isBlocked)
    }

    @Test("PuggleDB’s own session and SQL Server’s own can’t be stopped, and stopping sends KILL only after those checks: catches PuggleDB cutting its own connection")
    func stoppingSessions() async throws {
        let mine = SQLServerProcess(sessionID: 60, isOwnSession: true)
        let system = SQLServerProcess(sessionID: 12, isUserProcess: false)
        let other = SQLServerProcess(sessionID: 75)
        #expect(SQLServerServerStatus.killRefusal(for: mine)?.contains("PuggleDB’s own") == true)
        #expect(SQLServerServerStatus.killRefusal(for: system)?.contains("SQL Server’s own") == true)
        #expect(SQLServerServerStatus.killRefusal(for: other) == nil)
        #expect(SQLServerServerStatus.kill(other).script == "KILL 75;")

        let session = ServerAdminSession(replies: [("KILL 75", [])])
        try await SQLServerServerStatus.stop(other, session: session)
        await #expect(throws: DatabaseError.self) { try await SQLServerServerStatus.stop(mine, session: session) }
        #expect(session.sentSQL == ["KILL 75;"])

        let readOnly = ServerAdminSession(isReadOnly: true, replies: [])
        await #expect(throws: DatabaseError.self) { try await SQLServerServerStatus.stop(other, session: readOnly) }
        #expect(readOnly.calls.isEmpty)

        let denied = ServerAdminSession(replies: [("KILL", ServerAdminTest.error("User does not have permission to use the KILL statement.", number: 6102))])
        do {
            try await SQLServerServerStatus.stop(other, session: denied)
            Issue.record("A refused KILL went through.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("ALTER ANY CONNECTION") == true)
        }
    }

    @Test("A rollback’s progress is the server’s sentence, and none when nothing is rolling back: catches a status check shown as an error")
    func rollbackProgress() async throws {
        let session = ServerAdminSession(replies: [
            ("KILL 53 WITH STATUSONLY", [.message(Scripted.info("SPID 53: transaction rollback in progress. Estimated rollback completion: 80%."))]),
            ("KILL 54 WITH STATUSONLY", ServerAdminTest.error("Status report cannot be obtained. Rollback operation for Process ID 54 is not in progress.",
                                                              number: 6120)),
        ])
        #expect(try await SQLServerServerStatus.rollbackProgress(of: 53, session: session)?.hasPrefix("SPID 53") == true)
        #expect(try await SQLServerServerStatus.rollbackProgress(of: 54, session: session) == nil)
    }

    @Test("Without VIEW SERVER STATE the list says which permission it needs, by version and platform: catches a raw “permission denied” in Server Status")
    func permissionSentences() async throws {
        let denied = ServerAdminTest.error("VIEW SERVER STATE permission was denied on object 'server', database 'master'.", number: 300)
        for (server, permission) in [(ServerAdminTest.sql2019, "needs VIEW SERVER STATE,"), (ServerAdminTest.sql2022, "VIEW SERVER PERFORMANCE STATE"),
                                     (ServerAdminTest.azure, "VIEW DATABASE STATE")] {
            let session = ServerAdminSession(server: server, replies: [("sys.dm_exec_sessions", denied)])
            do {
                _ = try await SQLServerServerStatus.processes(session: session)
                Issue.record("A refused read went through.")
            } catch {
                #expect((error as? DatabaseError)?.errorDescription?.contains(permission) == true, "\(server.engineEdition)")
            }
        }
        let other = ServerAdminSession(replies: [("sys.dm_exec_sessions", ServerAdminTest.error("Invalid column name 'x'.", number: 207))])
        await #expect(throws: RelationalStatementError.self) { try await SQLServerServerStatus.processes(session: other) }
    }

    @Test("On Azure SQL Database the list is the database’s sessions and leaves Resource Governor out: catches an Azure query naming a view it doesn’t have")
    func azureProcesses() {
        let azure = SQLServerStatusReading.processesQuery(server: ServerAdminTest.azure)
        #expect(azure.contains("WHERE s.database_id = DB_ID()") && !azure.contains("dm_resource_governor_workload_groups"))
        let box = SQLServerStatusReading.processesQuery(server: ServerAdminTest.sql2022)
        #expect(!box.contains("WHERE s.database_id = DB_ID()") && box.contains("dm_resource_governor_workload_groups"))
    }

    @Test("Details read the last batch, the running statement and module, and the session’s locks: catches details that lose the statement running now")
    func processDetails() async throws {
        let session = ServerAdminSession(replies: [("sys.dm_exec_input_buffer(53, NULL)",
                                                    ServerAdminTest.rows(["event_type", "event_info"], [["Language Event", "EXEC dbo.usp_orders 7"]])
                                                    + ServerAdminTest.rows(["statement_text", "batch_text", "object_database", "object_schema", "object_name"],
                                                                           [["UPDATE dbo.orders SET total = 0", "CREATE PROCEDURE …", "shop", "dbo", "usp_orders"]])
                                                    + ServerAdminTest.rows(["request_session_id", "resource_type", "resource_subtype", "database_name",
                                                                            "resource_associated_entity_id", "resource_description", "request_mode",
                                                                            "request_status", "request_owner_type", "lock_count", "schema_name", "object_name"],
                                                                           [["53", "OBJECT", nil, "shop", "901578250", nil, "IX", "GRANT", "TRANSACTION", "1", "dbo", "orders"],
                                                                            ["53", "KEY", nil, "shop", "72057594043039744", "(8194443284a0)", "X", "GRANT", "TRANSACTION", "4",
                                                                             "dbo", "orders"]]))])
        let details = try await SQLServerServerStatus.details(of: 53, session: session)
        #expect(details.lastBatch == "EXEC dbo.usp_orders 7" && details.lastBatchKind == "Language Event")
        #expect(details.runningStatement == "UPDATE dbo.orders SET total = 0" && details.runningObject == "shop.dbo.usp_orders")
        #expect(details.locks.count == 2 && details.locks[1].count == 4 && details.locks[0].object == "dbo.orders" && details.locks[0].entityID == 901_578_250)
        #expect(!details.locks[0].isWaiting)
    }

    // MARK: Waits

    @Test("Waits add what finished waits grew by to what waits still going on grew by, by category: catches a five-minute lock wait invisible until it ends")
    func waitRates() throws {
        let start = ServerAdminTest.utc("2026-11-29T12:00:00")
        let earlier = SQLServerWaitSample(time: start, ticks: 0, finished: ["LCK_M_X": SQLServerWaitCounter(waitingTasks: 1, waitTimeMilliseconds: 1_000),
                                                                             "SLEEP_TASK": SQLServerWaitCounter(waitingTasks: 9, waitTimeMilliseconds: 50_000)],
                                          current: ["LCK_M_X": SQLServerCurrentWaits(tasks: 1, waitMilliseconds: 4_000)])
        let later = SQLServerWaitSample(time: start.addingTimeInterval(10), ticks: 10_000,
                                        finished: ["LCK_M_X": SQLServerWaitCounter(waitingTasks: 2, waitTimeMilliseconds: 11_000),
                                                   "SLEEP_TASK": SQLServerWaitCounter(waitingTasks: 19, waitTimeMilliseconds: 150_000),
                                                   "PAGEIOLATCH_SH": SQLServerWaitCounter(waitingTasks: 5, waitTimeMilliseconds: 500)],
                                        current: ["LCK_M_X": SQLServerCurrentWaits(tasks: 2, waitMilliseconds: 3_000)])
        let rates = try #require(SQLServerServerStatus.waitRates(from: earlier, to: later))
        let lock = try #require(rates.first { $0.category == .lock })
        #expect(lock.waitTimePerSecond == 900 && lock.averageWaiters == 0.9 && lock.currentWaiters == 2 && lock.cumulativeSeconds == 11)
        #expect(rates.first?.category == .idle && rates.first?.category.isHiddenByDefault == true)
        #expect(rates.first { $0.category == .bufferIO }?.waitTimePerSecond == 50)

        let smoothed = try #require(SQLServerServerStatus.waitRates(from: earlier, to: later, previous: [SQLServerWaitRate(category: .lock, recentWaitTimePerSecond: 100)]))
        #expect(abs((smoothed.first { $0.category == .lock }?.recentWaitTimePerSecond ?? 0) - 340) < 0.0001)

        var cleared = later
        cleared.finished["LCK_M_X"] = SQLServerWaitCounter(waitingTasks: 0, waitTimeMilliseconds: 10)
        #expect(SQLServerServerStatus.waitRates(from: earlier, to: cleared) == nil)
    }

    @Test("Wait types fall in Query Store’s categories, exact names before patterns: catches BROKER_RECEIVE_WAITFOR counted as Service Broker work",
          arguments: [("PAGEIOLATCH_SH", SQLServerWaitCategory.bufferIO), ("pagelatch_ex", .bufferLatch), ("LCK_M_IX", .lock), ("BROKER_RECEIVE_WAITFOR", .userWait),
                      ("BROKER_TASK_STOP", .serviceBroker), ("HADR_THROTTLE_LOG_RATE_GOVERNOR", .logRateGovernor), ("HADR_SYNC_COMMIT", .replication),
                      ("CXPACKET", .parallelism), ("SOS_SCHEDULER_YIELD", .cpu), ("SQLCLR_QUANTUM_PUNISHMENT", .sqlCLR), ("SLEEP_TASK", .idle),
                      ("WRITELOG", .transactionLogIO), ("ASYNC_NETWORK_IO", .networkIO), ("RESOURCE_SEMAPHORE", .memory),
                      ("RESOURCE_SEMAPHORE_QUERY_COMPILE", .compilation), ("PREEMPTIVE_OS_WRITEFILE", .preemptive), ("SOMETHING_NEW", .unknown)])
    func waitCategories(_ waitType: String, _ category: SQLServerWaitCategory) {
        #expect(SQLServerWaitCategory.category(of: waitType) == category)
    }

    // MARK: File I/O

    @Test("File rates use the server’s ticks per file, and a file whose counters went back is left out: catches a negative megabytes-per-second after a database restarts")
    func fileRates() throws {
        let earlier = [SQLServerFileIOCounter(databaseID: 5, fileID: 1, reads: 10, bytesRead: 0, readStallMilliseconds: 0, writes: 0, bytesWritten: 0,
                                              writeStallMilliseconds: 0, sampleMilliseconds: 1_000),
                       SQLServerFileIOCounter(databaseID: 6, fileID: 1, reads: 500, bytesRead: 9_000_000, sampleMilliseconds: 1_000)]
        let later = [SQLServerFileIOCounter(databaseID: 5, fileID: 1, logicalName: "shop", reads: 30, bytesRead: 2 * 1_048_576, readStallMilliseconds: 100,
                                            writes: 20, bytesWritten: 1_048_576, writeStallMilliseconds: 300, sampleMilliseconds: 3_000),
                     SQLServerFileIOCounter(databaseID: 6, fileID: 1, reads: 2, bytesRead: 100, sampleMilliseconds: 3_000),
                     SQLServerFileIOCounter(databaseID: 7, fileID: 1, reads: 1, sampleMilliseconds: 3_000)]
        let rates = try #require(SQLServerServerStatus.fileIORates(from: earlier, to: later))
        #expect(rates.count == 1 && rates[0].file.logicalName == "shop")
        #expect(rates[0].readMegabytesPerSecond == 1 && rates[0].writtenMegabytesPerSecond == 0.5 && rates[0].responseTimeMilliseconds == 10)
        #expect(SQLServerServerStatus.fileIORates(from: [], to: later) == nil)
    }

    // MARK: Expensive queries

    @Test("Recent expensive queries are the change between readings, running requests included, and an evicted plan starts again: catches a query invisible until it finishes")
    func recentExpensiveQueries() async throws {
        let session = ServerAdminSession(replies: [("sys.dm_exec_query_stats", ServerAdminTest.rows(
            ["query_hash", "executions", "worker_time_us", "physical_reads", "logical_writes", "logical_reads", "elapsed_time_us", "plan_count", "last_execution"],
            [["0x1A2B3C4D5E6F7081", "10", "2000000", "5", "1", "400", "3000000", "2", "2026-11-29T12:00:09.000"]])
            + ServerAdminTest.rows(["query_hash", "cpu_time", "reads", "writes", "logical_reads", "total_elapsed_time"],
                                   [["0x1A2B3C4D5E6F7081", "1000", "1", "0", "100", "1500"], ["0xFFFFFFFFFFFFFFFF", "3000", "0", "0", "10", "3000"]])
            + ServerAdminTest.rows(["sampled_at"], [["2026-11-29T12:00:10.000"]]))])
        let later = try await SQLServerServerStatus.planCacheSnapshot(session: session)
        #expect(later.queries["0x1A2B3C4D5E6F7081"]?.workerTimeMicroseconds == 3_000_000 && later.queries["0x1A2B3C4D5E6F7081"]?.logicalReads == 500)
        #expect(later.queries["0xFFFFFFFFFFFFFFFF"]?.executions == 0 && later.time == ServerAdminTest.utc("2026-11-29T12:00:10"))

        let earlier = SQLServerPlanCacheSnapshot(time: ServerAdminTest.utc("2026-11-29T12:00:00"), queries: [
            "0x1A2B3C4D5E6F7081": SQLServerQueryTotals(executions: 4, workerTimeMicroseconds: 1_000_000, logicalReads: 100, elapsedMicroseconds: 1_200_000),
            "0xFFFFFFFFFFFFFFFF": SQLServerQueryTotals(executions: 900, workerTimeMicroseconds: 90_000_000, logicalReads: 9_000, elapsedMicroseconds: 99_000_000),
        ])
        let rows = try #require(SQLServerServerStatus.recentExpensiveQueries(from: earlier, to: later))
        #expect(rows.map(\.id) == ["0xFFFFFFFFFFFFFFFF", "0x1A2B3C4D5E6F7081"])
        let first = rows[1]
        #expect(first.executionsPerMinute == 36 && first.cpuPerSecond == 200 && first.logicalReadsPerSecond == 40 && first.planCount == 2)
        #expect(abs((first.averageDurationMilliseconds ?? 0) - 550) < 0.0001)
        #expect(rows[0].cpuPerSecond == 300 && rows[0].averageDurationMilliseconds == nil)
        #expect(SQLServerServerStatus.recentExpensiveQueries(from: later, to: later) == nil)
    }

    @Test("Statements are filled in for the rows shown, by query hash, and Query Store is the source when it’s on: catches every row of the list reading the plan cache’s text")
    func expensiveQueryTextsAndSource() async throws {
        let session = ServerAdminSession(replies: [
            ("WITH latest AS", ServerAdminTest.rows(["query_hash", "plan_handle", "statement_start_offset", "statement_end_offset", "statement_text", "database_name"],
                                                    [["0x1A2B3C4D5E6F7081", "0x0600050012", "0", "-1", "SELECT * FROM dbo.orders", "shop"]])),
            ("sys.database_query_store_options", ServerAdminTest.rows(["actual_state"], [["2"]])),
        ])
        let filled = try await SQLServerServerStatus.expensiveQueryTexts([SQLServerExpensiveQuery(id: "0x1A2B3C4D5E6F7081", source: .planCache,
                                                                                                  queryHash: "0x1A2B3C4D5E6F7081")], session: session)
        #expect(filled[0].statement == "SELECT * FROM dbo.orders" && filled[0].database == "shop" && filled[0].planHandle == "0x0600050012" && filled[0].statementEnd == -1)
        #expect(session.sentSQL[0].contains("WHERE qs.query_hash IN (0x1A2B3C4D5E6F7081)"))
        #expect(try await SQLServerServerStatus.expensiveQuerySource(for: "shop", session: session) == .queryStore(database: "shop"))
        #expect(try await SQLServerServerStatus.expensiveQuerySource(for: nil, session: session) == .planCache)
        let off = ServerAdminSession(replies: [("sys.database_query_store_options", ServerAdminTest.rows(["actual_state"], [["0"]]))])
        #expect(try await SQLServerServerStatus.expensiveQuerySource(for: "shop", session: off) == .planCache)
        await #expect(throws: DatabaseError.self) { try await SQLServerServerStatus.queryStoreExpensiveQueries(in: "shop", session: off) }
    }

    @Test("Query Store’s rows are rates over the intervals they come from: catches executions per minute counted over the wrong span")
    func queryStoreRows() async throws {
        let session = ServerAdminSession(replies: [
            ("sys.database_query_store_options", ServerAdminTest.rows(["actual_state"], [["1"]])),
            ("sys.query_store_runtime_stats", ServerAdminTest.rows(["query_id", "query_hash", "query_sql_text", "executions", "cpu_us", "duration_us", "logical_reads",
                                                                   "physical_reads", "logical_writes", "plan_count", "last_execution", "first_start", "sampled_at"],
                                                                  [["42", "0x00000000000000AB", "SELECT 1", "120", "60000000", "1.2E+8", "3600", "0", "36", "3",
                                                                    "2026-11-29T11:59:00.000", "2026-11-29T11:00:00.000", "2026-11-29T12:00:00.000"]])),
        ])
        let rows = try await SQLServerServerStatus.queryStoreExpensiveQueries(in: "shop", session: session)
        let row = try #require(rows.first)
        #expect(row.id == "query 42" && row.queryID == 42 && row.source == .queryStore(database: "shop") && row.statement == "SELECT 1")
        #expect(row.executionsPerMinute == 2 && abs(row.cpuPerSecond - 16.666_666) < 0.001 && row.logicalReadsPerSecond == 1 && row.averageDurationMilliseconds == 1_000)
        #expect(session.calls.last?.database == "shop")
    }

    @Test("Active queries leave PuggleDB’s own request out and read memory grants: catches a list topped by the query that reads it")
    func activeQueries() async throws {
        let session = ServerAdminSession(replies: [("sys.dm_exec_query_memory_grants", ServerAdminTest.rows(
            ["session_id", "request_id", "start_time", "database_name", "statement_text", "command", "elapsed_ms", "cpu_ms", "physical_reads", "logical_writes",
             "logical_reads", "row_count", "requested_memory_kb", "granted_memory_kb", "used_memory_kb", "required_memory_kb", "ideal_memory_kb", "wait_type",
             "wait_time", "blocked_by", "percent_complete", "plan_handle", "query_hash"],
            [["55", "0", "2026-11-29T11:59:50.000", "shop", "SELECT …", "SELECT", "10000", "9500", "3", "0", "12000", "0", "2048", "2048", "512", "1024", "4096",
              nil, "0", "0", "0", "0x0600050012", "0x1A2B3C4D5E6F7081"]]))])
        let queries = try await SQLServerServerStatus.activeQueries(session: session)
        #expect(queries.count == 1 && queries[0].grantedMemoryKB == 2_048 && queries[0].blockedBy == nil && queries[0].planHandle == "0x0600050012")
        #expect(session.sentSQL[0].contains("r.session_id <> @@SPID"))
    }

    @Test("Locks leave out the shared database lock every session holds unless asked for: catches a lock list that’s mostly DATABASE S rows")
    func locks() async throws {
        let session = ServerAdminSession(replies: [("sys.dm_tran_locks", ServerAdminTest.rows(
            ["request_session_id", "resource_type", "resource_subtype", "database_name", "resource_associated_entity_id", "resource_description", "request_mode",
             "request_status", "request_owner_type", "lock_count", "schema_name", "object_name"],
            [["52", "KEY", nil, "shop", "72057594043039744", "(8194443284a0)", "X", "WAIT", "TRANSACTION", "1", "dbo", "orders"]]))])
        let locks = try await SQLServerServerStatus.locks(session: session)
        #expect(locks.count == 1 && locks[0].isWaiting && locks[0].object == "dbo.orders" && locks[0].mode == "X")
        #expect(session.sentSQL[0].contains("NOT (l.resource_type = N'DATABASE'"))
        _ = try await SQLServerServerStatus.locks(includeDatabaseLocks: true, session: session)
        #expect(!session.sentSQL[1].contains("NOT (l.resource_type = N'DATABASE'"))
    }
}

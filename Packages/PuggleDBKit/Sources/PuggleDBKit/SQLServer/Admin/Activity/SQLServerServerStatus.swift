import Foundation

/// Server Status: the server’s activity as charts and lists. Each call reads once, on the session’s pooled connections;
/// the window calls them on its own timer and works out rates from two readings. Everything works on SQL Server 2017 to
/// 2025 and Managed Instance; on Azure SQL Database the same calls read the database’s own sessions, waits and files,
/// and `resourceStatistics` stands in for the processor chart.
///
/// Reading other sessions needs VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE from SQL Server 2022; VIEW DATABASE
/// STATE on Azure SQL Database); without it a call throws a sentence that names the permission.
public enum SQLServerServerStatus {
    // MARK: Overview

    /// One reading of the counters behind the four charts: processor time, waiting tasks, database I/O and batch
    /// requests, with session counts and the server’s start time.
    public static func sample(session: any SQLServerSession) async throws -> SQLServerActivitySample {
        try await SQLServerStatusReading.sample(session: session)
    }

    /// The charts’ values between two readings; nil when SQL Server restarted in between, a counter went backwards (the
    /// counters were cleared, or an Azure database moved), or no time passed, so a chart draws a gap rather than a
    /// spike.
    public static func rates(from earlier: SQLServerActivitySample, to later: SQLServerActivitySample) -> SQLServerActivityRates? {
        SQLServerStatusReading.rates(from: earlier, to: later)
    }

    /// Azure SQL Database’s use of its limits, 15 seconds a row, the newest first (`sys.dm_db_resource_stats` keeps
    /// about an hour: 240 rows). Throws a sentence on other servers, which don’t keep it.
    public static func resourceStatistics(limit: Int = 240, session: any SQLServerSession) async throws -> [SQLServerResourceStatistic] {
        try SQLServerServerAdmin.require(session.server.isAzureSQLDatabase ? nil : "Resource statistics are Azure SQL Database’s; this server’s charts show its processors instead.")
        let rows = try await SQLServerServerAdmin.rows(SQLServerStatusReading.resourceStatisticsQuery(limit: limit), in: session.defaultDatabase, session: session,
                                                       refusal: SQLServerServerAdmin.stateRefusal("Reading the database’s resource use", server: session.server))
        return try rows.map(SQLServerStatusReading.resourceStatistic(from:))
    }

    // MARK: Processes

    /// Every session, PuggleDB’s own included (`isOwnSession`), in session order, with its request, wait, blocker and
    /// whether it heads a blocking chain. Sleeping sessions that hold a transaction open can head a chain without
    /// running anything; they’re found too.
    public static func processes(session: any SQLServerSession) async throws -> [SQLServerProcess] {
        let rows = try await SQLServerServerAdmin.rows(SQLServerStatusReading.processesQuery(server: session.server), in: session.defaultDatabase,
                                                       session: session,
                                                       refusal: SQLServerServerAdmin.stateRefusal("Reading other sessions", server: session.server))
        return SQLServerStatusReading.markingBlockers(try rows.map(SQLServerStatusReading.process(from:)))
    }

    /// The blocking chains in a list of processes: each head blocker with the sessions waiting on it, those waiting on
    /// them, and so on. Sessions blocking one another in a circle (a deadlock, which SQL Server ends within seconds)
    /// aren’t in any chain.
    public static func blockingChains(in processes: [SQLServerProcess]) -> [SQLServerBlockingChain] {
        SQLServerStatusReading.blockingChains(processes)
    }

    /// A session’s last batch, the statement it runs now (with its batch or module) and its locks.
    public static func details(of sessionID: Int, session: any SQLServerSession) async throws -> SQLServerProcessDetails {
        try await SQLServerStatusReading.details(of: sessionID, session: session)
    }

    /// Why a session can’t be stopped (it’s PuggleDB’s own, or one of SQL Server’s), or nil when it can.
    public static func killRefusal(for process: SQLServerProcess) -> String? {
        SQLServerStatusReading.killRefusal(process)
    }

    /// `KILL <session>` as a change to show before it runs. Stopping a session rolls back its open transaction, which
    /// can take as long as the work it undoes; the note says so.
    public static func kill(_ process: SQLServerProcess) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["KILL \(process.sessionID);"],
                             notes: ["Session \(process.sessionID)’s connection closes, and any transaction it has open is rolled back, which can take as long as the work it undoes."])
    }

    /// Stops a session: `KILL`, after `killRefusal` and the read-only check (refused on a read-only connection before
    /// anything is sent). Stopping others’ sessions needs ALTER ANY CONNECTION (KILL DATABASE CONNECTION on Azure SQL
    /// Database).
    public static func stop(_ process: SQLServerProcess, session: any SQLServerSession) async throws {
        try SQLServerServerAdmin.require(killRefusal(for: process))
        do {
            try await kill(process).apply(session: session)
        } catch let error as SQLServerAdminChangeError {
            if let number = error.serverMessage.number, SQLServerServerAdmin.permissionErrors.contains(number) {
                let permission = session.server.isAzureSQLDatabase ? "KILL DATABASE CONNECTION" : "ALTER ANY CONNECTION"
                throw DatabaseError.configuration(message: SQLServerServerAdmin.refusal("Stopping another session", needs: permission))
            }
            throw error
        }
    }

    /// How far a stopped session’s rollback has got (`KILL … WITH STATUSONLY`): the server’s sentence, such as “SPID 53:
    /// transaction rollback in progress. Estimated rollback completion: 80%. Estimated time remaining: 10 seconds.”, or
    /// nil when it isn’t rolling back.
    public static func rollbackProgress(of sessionID: Int, session: any SQLServerSession) async throws -> String? {
        let messages = try await session.withConnection(to: session.defaultDatabase) { connection in
            var messages: [RelationalMessage] = []
            for try await event in connection.run("KILL \(sessionID) WITH STATUSONLY;", parameters: [], options: RelationalExecuteOptions()) {
                if case .message(let message) = event { messages.append(message) }
            }
            // A stopped task’s run ends early without an error: that isn’t “not rolling back”.
            try Task.checkCancellation()
            return messages
        }
        return messages.first(where: { !$0.isError })?.message
    }

    // MARK: Waits and files

    /// One reading of the server’s waits: finished waits by type, and the waits going on now.
    public static func waits(session: any SQLServerSession) async throws -> SQLServerWaitSample {
        try await SQLServerStatusReading.waits(session: session)
    }

    /// Each wait category between two readings, the busiest first, with the idle and user-wait categories in the list
    /// (`SQLServerWaitCategory.isHiddenByDefault` says which to hide). `previous` (the last result) smooths the recent
    /// column. Nil when SQL Server restarted, the counters were cleared, or no time passed.
    public static func waitRates(from earlier: SQLServerWaitSample, to later: SQLServerWaitSample,
                                 previous: [SQLServerWaitRate] = []) -> [SQLServerWaitRate]? {
        SQLServerStatusReading.waitRates(from: earlier, to: later, previous: previous)
    }

    /// Every database file’s I/O totals (the database’s own files on Azure SQL Database). Names and paths need a
    /// permission that lets the login see the server’s files; without it they’re nil.
    public static func fileIO(session: any SQLServerSession) async throws -> [SQLServerFileIOCounter] {
        let rows = try await SQLServerServerAdmin.rows(SQLServerStatusReading.fileIOQuery(server: session.server), in: session.defaultDatabase, session: session,
                                                       refusal: SQLServerServerAdmin.stateRefusal("Reading the server’s file I/O", server: session.server))
        return try rows.map(SQLServerStatusReading.fileCounter(from:))
    }

    /// Each file’s read and write rates and response time between two readings; files whose database restarted in
    /// between are left out. Nil when no time passed.
    public static func fileIORates(from earlier: [SQLServerFileIOCounter], to later: [SQLServerFileIOCounter]) -> [SQLServerFileIORate]? {
        SQLServerStatusReading.fileRates(from: earlier, to: later)
    }

    // MARK: Expensive queries

    /// Where a database’s expensive queries come from: its Query Store when Query Store is on there (read-write or
    /// read-only), else the plan cache. Without a database, the plan cache.
    public static func expensiveQuerySource(for database: String?, session: any SQLServerSession) async throws -> SQLServerQueryStatsSource {
        guard let database else { return .planCache }
        let rows = try? await SQLServerServerAdmin.rows(SQLServerStatusReading.queryStoreStateQuery, in: database, session: session)
        let state = rows?.first?.int("actual_state") ?? 0
        return state == 1 || state == 2 ? .queryStore(database: database) : .planCache
    }

    /// One reading of the plan cache’s query statistics by query hash, with what running requests have done so far,
    /// for `recentExpensiveQueries`.
    public static func planCacheSnapshot(session: any SQLServerSession) async throws -> SQLServerPlanCacheSnapshot {
        try await SQLServerStatusReading.planCacheSnapshot(session: session)
    }

    /// The queries that did the most work between two plan-cache readings, the most processor time first, at most
    /// `limit`. Their statements aren’t read yet: `expensiveQueryTexts` reads those for the rows shown. Nil when no
    /// time passed.
    public static func recentExpensiveQueries(from earlier: SQLServerPlanCacheSnapshot, to later: SQLServerPlanCacheSnapshot,
                                              limit: Int = 50) -> [SQLServerExpensiveQuery]? {
        SQLServerStatusReading.recentExpensiveQueries(from: earlier, to: later, limit: limit)
    }

    /// The plan-cache rows with their statement, database, plan handle and the statement’s place in the plan filled
    /// in from the plan cache (each query hash’s latest plan); rows whose plan left the cache stay as they were.
    public static func expensiveQueryTexts(_ queries: [SQLServerExpensiveQuery], session: any SQLServerSession) async throws -> [SQLServerExpensiveQuery] {
        let hashes = SQLServerServerAdmin.unique(queries.compactMap { $0.source == .planCache ? $0.queryHash : nil })
        guard !hashes.isEmpty else { return queries }
        let rows = try await SQLServerServerAdmin.rows(SQLServerStatusReading.queryTextsQuery(hashes: hashes), in: session.defaultDatabase, session: session,
                                                       refusal: SQLServerServerAdmin.stateRefusal("Reading the plan cache", server: session.server))
        var found: [String: SQLServerServerAdmin.Row] = [:]
        for row in rows {
            if let hash = SQLServerServerAdmin.hex(row.text("query_hash")) { found[hash] = row }
        }
        return queries.map { query in
            guard let hash = query.queryHash, let row = found[hash] else { return query }
            var query = query
            query.statement = row.text("statement_text")
            query.database = row.text("database_name")
            query.planHandle = SQLServerServerAdmin.hex(row.text("plan_handle"))
            query.statementStart = row.int("statement_start_offset")
            query.statementEnd = row.int("statement_end_offset")
            return query
        }
    }

    /// The queries with the most processor time in a database’s Query Store over about the last `minutes` (Query
    /// Store keeps its numbers per interval, an hour long unless set otherwise, so the span covers whole intervals),
    /// with their text and rates over that span. Throws a sentence when Query Store isn’t on there.
    public static func queryStoreExpensiveQueries(in database: String, minutes: Int = 60, limit: Int = 50,
                                                  session: any SQLServerSession) async throws -> [SQLServerExpensiveQuery] {
        guard case .queryStore = try await expensiveQuerySource(for: database, session: session) else {
            throw DatabaseError.configuration(message: "Query Store isn’t on in \(database), so its expensive queries come from the plan cache.")
        }
        let rows = try await SQLServerServerAdmin.rows(SQLServerStatusReading.queryStoreQuery(minutes: minutes, limit: limit), in: database, session: session,
                                                       refusal: SQLServerServerAdmin.refusal("Reading Query Store", needs: "VIEW DATABASE STATE"))
        return rows.compactMap { SQLServerStatusReading.queryStoreQuery(from: $0, database: database, minutes: minutes) }
    }

    /// A cached plan as showplan XML (`sys.dm_exec_text_query_plan`, which, unlike the XML column, has plans of any
    /// depth): the statement’s own when its place is given, else the whole batch’s. Nil when the plan left the cache.
    public static func queryPlan(planHandle: String, statementStart: Int? = nil, statementEnd: Int? = nil,
                                 session: any SQLServerSession) async throws -> String? {
        guard let handle = SQLServerServerAdmin.hex(planHandle) else { return nil }
        let start = statementStart.map(String.init) ?? "DEFAULT"
        let end = statementEnd.map(String.init) ?? "DEFAULT"
        let rows = try await SQLServerServerAdmin.rows("SELECT query_plan FROM sys.dm_exec_text_query_plan(\(handle), \(start), \(end))",
                                                       in: session.defaultDatabase, session: session,
                                                       refusal: SQLServerServerAdmin.stateRefusal("Reading cached plans", server: session.server))
        return rows.first?.text("query_plan")
    }

    /// Every user request running now but PuggleDB’s, the most processor time first, with its statement and memory
    /// grant.
    public static func activeQueries(session: any SQLServerSession) async throws -> [SQLServerActiveQuery] {
        let rows = try await SQLServerServerAdmin.rows(SQLServerStatusReading.activeQueriesQuery, in: session.defaultDatabase, session: session,
                                                       refusal: SQLServerServerAdmin.stateRefusal("Reading running queries", server: session.server))
        return try rows.map(SQLServerStatusReading.activeQuery(from:))
    }

    /// A running query’s plan with the rows each operator has produced so far (`sys.dm_exec_query_statistics_xml`), as
    /// showplan XML; nil when the session runs nothing. The counts are there from SQL Server 2019 and on Azure; on 2017
    /// they need lightweight profiling turned on, and without it the plan comes without them.
    public static func livePlan(of sessionID: Int, session: any SQLServerSession) async throws -> String? {
        let rows = try await SQLServerServerAdmin.rows("SELECT query_plan FROM sys.dm_exec_query_statistics_xml(\(sessionID))", in: session.defaultDatabase,
                                                       session: session,
                                                       refusal: SQLServerServerAdmin.stateRefusal("Reading a running query’s plan", server: session.server))
        return rows.first?.text("query_plan")
    }

    // MARK: Locks

    /// Every lock but PuggleDB’s own, identical requests of a session counted together, those being waited for first:
    /// at most 5,000 rows. The shared lock every session holds on its database is left out unless asked for.
    public static func locks(includeDatabaseLocks: Bool = false, session: any SQLServerSession) async throws -> [SQLServerLock] {
        let rows = try await SQLServerServerAdmin.rows(SQLServerStatusReading.locksQuery(includeDatabaseLocks: includeDatabaseLocks), in: session.defaultDatabase,
                                                       session: session, refusal: SQLServerServerAdmin.stateRefusal("Reading locks", server: session.server))
        return try rows.map(SQLServerStatusReading.lock(from:))
    }
}

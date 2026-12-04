import Foundation
import Testing
@testable import PuggleDBKit

/// Server Activity, locks, the samples the Server Status charts draw and their rates, table health, settings and the
/// query profiler's statements, read from fakes answering as PostgreSQL does.
@Suite("PostgreSQL monitoring")
struct PGMonitoringTests {
    private static let profile = PostgresProfile(name: "Fake", database: "shop")

    private static var readOnlyProfile: PostgresProfile {
        var profile = profile
        profile.isReadOnly = true
        return profile
    }

    // MARK: Activity

    private static let activityColumns = ["pid", "datname", "usename", "application_name", "client_addr", "client_port", "state", "query",
                                          "backend_type", "backend_start", "xact_start", "query_start", "wait_event_type", "wait_event", "blocked_by"]

    @Test("Activity reads each process as the server describes it, in the server's order, from the session's first database")
    func activity() async throws {
        let session = FakePostgresSession(profile: Self.profile, respond: { _, _, _ in
            [.rows(Self.activityColumns, [
                ["4968", "postgres", "postgres", "PuggleDB 1.2.0", "172.17.0.6", "51478", "active", "SELECT pg_sleep(3)", "client backend",
                 "1795848100.857071", "1795848100.864285", "1795848100.864285", "Timeout", "PgSleep", nil],
                ["4970", "shop", "ann", "", "2001:db8::7", "52144", "active", "SELECT count(*) FROM ledger", "client backend",
                 "1795848101", "1795848102", "1795848102", "Lock", "relation", "[4968,4971]"],
                ["4972", "shop", "ann", "", nil, "-1", "idle", "COMMIT", "client backend", "1795848000", nil, "1795848050", "Client", "ClientRead", nil],
                ["53", nil, nil, "", nil, nil, nil, "", "checkpointer", "1795846529.056072", nil, nil, "Activity", "CheckpointerMain", nil],
                ["4980", "shop", "bo", nil, nil, nil, nil, "<insufficient privilege>", nil, nil, nil, nil, nil, nil, nil],
            ])]
        })
        let processes = try await PGMonitoring.activity(session: session)
        #expect(processes.map(\.processID) == [4968, 4970, 4972, 53, 4980])
        #expect(processes[0] == PGActivity(
            processID: 4968, database: "postgres", user: "postgres", application: "PuggleDB 1.2.0", clientAddress: "172.17.0.6:51478", state: "active",
            query: "SELECT pg_sleep(3)", backendType: "client backend", backendStart: Date(timeIntervalSince1970: 1_795_848_100.857071),
            transactionStart: Date(timeIntervalSince1970: 1_795_848_100.864285), queryStart: Date(timeIntervalSince1970: 1_795_848_100.864285),
            waitEvent: "Timeout: PgSleep"
        ))
        #expect(processes[1].clientAddress == "[2001:db8::7]:52144")
        #expect(processes[1].waitEvent == "Lock: relation")
        #expect(processes[1].blockedBy == [4968, 4971])
        #expect(processes[2].clientAddress == nil && processes[2].transactionStart == nil && processes[2].state == "idle")
        #expect(processes[3] == PGActivity(processID: 53, backendType: "checkpointer", backendStart: Date(timeIntervalSince1970: 1_795_846_529.056072),
                                           waitEvent: "Activity: CheckpointerMain"))
        #expect(processes[4] == PGActivity(processID: 4980, database: "shop", user: "bo", query: "<insufficient privilege>", backendType: ""))
        #expect(session.executed.map(\.sql) == [PGServerActivity.activityQuery])
        #expect(session.executed.map(\.database) == ["shop"])
    }

    @Test("The listing leaves out the process answering, asks for blockers only of processes waiting for a lock, and runs those running something first")
    func activityQuery() {
        let query = PGServerActivity.activityQuery
        #expect(query.contains("WHERE a.pid <> pg_catalog.pg_backend_pid()"))
        #expect(query.contains("CASE WHEN a.wait_event_type = 'Lock' THEN pg_catalog.to_json(pg_catalog.pg_blocking_pids(a.pid)) END"))
        #expect(query.contains("WHEN a.state LIKE 'idle in transaction%' THEN a.xact_start END NULLS LAST"))
    }

    @Test("Client addresses carry their port, in brackets for IPv6, and a wait event its type")
    func addressesAndWaits() {
        #expect(PGServerActivity.clientAddress("192.0.2.7", port: 52_144) == "192.0.2.7:52144")
        #expect(PGServerActivity.clientAddress("::1", port: 52_144) == "[::1]:52144")
        #expect(PGServerActivity.clientAddress("192.0.2.7", port: nil) == "192.0.2.7")
        #expect(PGServerActivity.clientAddress(nil, port: -1) == nil)
        #expect(PGServerActivity.clientAddress("", port: 5) == nil)
        #expect(PGServerActivity.waitEvent(type: "IO", event: "DataFileRead") == "IO: DataFileRead")
        #expect(PGServerActivity.waitEvent(type: nil, event: "DataFileRead") == "DataFileRead")
        #expect(PGServerActivity.waitEvent(type: "IO", event: nil) == nil)
    }

    @Test("A process without a number is a reply PuggleDB can't read")
    func unreadableProcess() async {
        let session = FakePostgresSession(respond: { _, _, _ in [.rows(Self.activityColumns, [["x", nil, nil, "", nil, nil, nil, "", "", nil, nil, nil, nil, nil, nil]])] })
        await #expect(throws: DatabaseError.invalidReply(InvalidReplyError(field: "pid"))) { _ = try await PGMonitoring.activity(session: session) }
    }

    // MARK: Stopping

    @Test("Stopping cancels or terminates by process ID: true when the server signalled it, false when it was gone")
    func stopping() async throws {
        let session = FakePostgresSession(profile: Self.profile, respond: { _, parameters, _ in
            [.rows(["stopped"], [[parameters == ["4968"] ? "t" : "f"]])]
        })
        #expect(try await PGMonitoring.stop(4968, terminating: false, session: session))
        #expect(try await PGMonitoring.stop(4969, terminating: true, session: session) == false)
        #expect(session.executed.map(\.sql) == ["SELECT pg_catalog.pg_cancel_backend($1) AS stopped", "SELECT pg_catalog.pg_terminate_backend($1) AS stopped"])
        #expect(session.executed.map(\.parameters) == [["4968"], ["4969"]])
        #expect(session.executed.map(\.database) == ["shop", "shop"])
    }

    @Test("A read-only connection refuses to stop a process before sending anything; the server's own refusal comes through")
    func stoppingRefused() async {
        let readOnly = FakePostgresSession(profile: Self.readOnlyProfile)
        await #expect(throws: DatabaseError.readOnly) { _ = try await PGMonitoring.stop(1, terminating: true, session: readOnly) }
        #expect(readOnly.executed.isEmpty)
        let refusing = FakePostgresSession(respond: { _, _, _ in
            throw PGError(PGNotice(severity: "ERROR", code: "42501", message: "permission denied to cancel query"))
        })
        let error = await #expect(throws: PGError.self) { _ = try await PGMonitoring.stop(1, terminating: false, session: refusing) }
        #expect(error?.code == "42501")
    }

    // MARK: Locks

    private static let lockColumns = ["pid", "locktype", "mode", "granted", "oid", "datname", "nspname", "relname"]

    @Test("Locks name relations, quoted as SQL needs; those in other databases are named there, once per database, or are their OIDs; repeats show once")
    func locks() async throws {
        let session = FakePostgresSession(profile: Self.profile, respond: { sql, _, database in
            if sql == PGServerActivity.locksQuery {
                return [.rows(Self.lockColumns, [
                    ["176", "relation", "AccessShareLock", "f", "16437", "shop", "public", "Order Lines"],
                    ["169", "relation", "AccessExclusiveLock", "t", "16437", "shop", "public", "Order Lines"],
                    ["169", "virtualxid", "ExclusiveLock", "t", nil, nil, nil, nil],
                    ["169", "transactionid", "ExclusiveLock", "t", nil, nil, nil, nil],
                    ["181", "relation", "RowExclusiveLock", "t", "16500", "warehouse", nil, nil],
                    ["181", "relation", "AccessShareLock", "t", "16501", "warehouse", nil, nil],
                    ["182", "relation", "AccessShareLock", "t", "16600", "archive", nil, nil],
                    ["183", "advisory", "ExclusiveLock", "t", nil, "shop", nil, nil],
                    ["183", "advisory", "ExclusiveLock", "t", nil, "shop", nil, nil],
                    [nil, "transactionid", "ExclusiveLock", "t", nil, nil, nil, nil],
                    ["184", "relation", "AccessShareLock", "t", "1262", nil, "pg_catalog", "pg_database"],
                    ["185", "relation", "AccessShareLock", "t", "16999", "shop", nil, nil],
                ])]
            }
            if database == "warehouse" {
                return [.rows(["oid", "nspname", "relname"], [["16500", "stock", "Items"], ["16501", "stock", "bins"]])]
            }
            throw PGError(PGNotice(severity: "FATAL", code: "42501", message: "permission denied for database \"archive\""))
        })
        let locks = try await PGMonitoring.locks(session: session)
        #expect(locks == [
            PGLock(processID: 176, lockType: "relation", mode: "AccessShareLock", isGranted: false, relation: "public.\"Order Lines\"", database: "shop"),
            PGLock(processID: 169, lockType: "relation", mode: "AccessExclusiveLock", isGranted: true, relation: "public.\"Order Lines\"", database: "shop"),
            PGLock(processID: 169, lockType: "virtualxid", mode: "ExclusiveLock", isGranted: true),
            PGLock(processID: 169, lockType: "transactionid", mode: "ExclusiveLock", isGranted: true),
            PGLock(processID: 181, lockType: "relation", mode: "RowExclusiveLock", isGranted: true, relation: "stock.\"Items\"", database: "warehouse"),
            PGLock(processID: 181, lockType: "relation", mode: "AccessShareLock", isGranted: true, relation: "stock.bins", database: "warehouse"),
            PGLock(processID: 182, lockType: "relation", mode: "AccessShareLock", isGranted: true, relation: "16600", database: "archive"),
            PGLock(processID: 183, lockType: "advisory", mode: "ExclusiveLock", isGranted: true, database: "shop"),
            PGLock(processID: 0, lockType: "transactionid", mode: "ExclusiveLock", isGranted: true),
            PGLock(processID: 184, lockType: "relation", mode: "AccessShareLock", isGranted: true, relation: "pg_catalog.pg_database"),
            PGLock(processID: 185, lockType: "relation", mode: "AccessShareLock", isGranted: true, relation: "16999", database: "shop"),
        ])
        let lookups = session.executed.dropFirst()
        #expect(session.executed.first?.database == "shop")
        #expect(lookups.count == 2)
        #expect(Set(lookups.map(\.database)) == ["warehouse", "archive"])
        #expect(lookups.allSatisfy { $0.sql == PGServerActivity.relationNamesQuery })
        #expect(lookups.first { $0.database == "warehouse" }?.parameters == ["{16500,16501}"])
    }

    @Test("Locks all in the session's database need no other lookup")
    func locksAtHome() async throws {
        let session = FakePostgresSession(profile: Self.profile, respond: { _, _, _ in
            [.rows(Self.lockColumns, [["176", "relation", "AccessShareLock", "t", "16437", "shop", "public", "orders"]])]
        })
        #expect(try await PGMonitoring.locks(session: session).map(\.relation) == ["public.orders"])
        #expect(session.executed.count == 1)
    }

    @Test("Locks in databases whose names differ only in how an accent is written are named from each one's own catalog, the twin of the session's own database too: catches one's relations named from the other's, or taken for the session's own and left as OIDs")
    func locksInAccentTwins() async throws {
        let home = "caf\u{E9}", homeTwin = "cafe\u{301}", other = "bistr\u{F3}", otherTwin = "bistro\u{301}"
        // Pairs, not a dictionary: a String-keyed literal takes each pair of twins for one key.
        let catalogs = [(homeTwin, "twin"), (other, "one"), (otherTwin, "two")]
        let session = FakePostgresSession(profile: PostgresProfile(name: "Fake", database: home), respond: { sql, _, database in
            if sql == PGServerActivity.locksQuery {
                return [.rows(Self.lockColumns, [
                    ["181", "relation", "AccessShareLock", "t", "16500", homeTwin, nil, nil],
                    ["182", "relation", "AccessShareLock", "t", "16500", other, nil, nil],
                    ["183", "relation", "AccessShareLock", "t", "16500", otherTwin, nil, nil],
                ])]
            }
            let name = catalogs.first { ScalarName.same($0.0, database) }?.1
            return [.rows(["oid", "nspname", "relname"], name.map { [["16500", "s", $0]] } ?? [])]
        })
        #expect(try await PGMonitoring.locks(session: session).map(\.relation) == ["s.twin", "s.one", "s.two"])
        let lookups = session.executed.dropFirst()
        #expect(Set(EquivalentNames.bytes(lookups.map(\.database))) == Set(EquivalentNames.bytes([homeTwin, other, otherTwin])))
        #expect(lookups.count == 3)
    }

    // MARK: Samples and rates

    private static let totalsColumns = ["time", "commits", "rollbacks", "blocks_read", "blocks_hit", "rows_returned", "rows_fetched", "rows_inserted",
                                        "rows_updated", "rows_deleted", "deadlocks", "temp_bytes", "stats_reset", "max_connections"]

    @Test("A sample reads the summed counters, the server's clock, the latest reset and max_connections, then connections by state")
    func sample() async throws {
        let session = FakePostgresSession(profile: Self.profile, respond: { _, _, _ in [
            .rows(Self.totalsColumns, [["1795846778.590333", "968", "3", "1337", "108022", "90190", "34598", "18226", "796", "241", "1", "8192",
                                        "1795846533.846857", "100"]]),
            .rows(["state", "connections"], [["active", "2"], ["idle", "5"], ["idle in transaction", "1"], ["unknown", "3"]]),
        ] })
        let sample = try await PGMonitoring.sample(session: session)
        #expect(sample == PGServerSample(
            time: Date(timeIntervalSince1970: 1_795_846_778.590333), commits: 968, rollbacks: 3, blocksRead: 1_337, blocksHit: 108_022,
            rowsReturned: 90_190, rowsFetched: 34_598, rowsInserted: 18_226, rowsUpdated: 796, rowsDeleted: 241, deadlocks: 1, tempBytes: 8_192,
            connectionsByState: ["active": 2, "idle": 5, "idle in transaction": 1, "unknown": 3], maxConnections: 100,
            statsReset: Date(timeIntervalSince1970: 1_795_846_533.846857)
        ))
        #expect(session.executed.map(\.sql) == [PGServerStatistics.sampleQuery])
        #expect(session.executed.map(\.database) == ["shop"])
    }

    @Test("Statistics never reset have no reset date; without the connections' result there are none; without the totals the reply can't be read")
    func sampleEdges() async throws {
        let session = FakePostgresSession(respond: { _, _, _ in
            [.rows(Self.totalsColumns, [["1795846778.5", nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, "250"]])]
        })
        let sample = try await PGMonitoring.sample(session: session)
        #expect(sample == PGServerSample(time: Date(timeIntervalSince1970: 1_795_846_778.5), maxConnections: 250))
        let empty = FakePostgresSession(respond: { _, _, _ in [] })
        await #expect(throws: DatabaseError.invalidReply(InvalidReplyError(field: "pg_stat_database"))) { _ = try await PGMonitoring.sample(session: empty) }
    }

    private static let earlier = PGServerSample(time: Date(timeIntervalSince1970: 1_000), commits: 100, rollbacks: 10, blocksRead: 50, blocksHit: 950,
                                                rowsReturned: 1_000, rowsFetched: 500, rowsInserted: 10, rowsUpdated: 20, rowsDeleted: 30,
                                                statsReset: Date(timeIntervalSince1970: 500))

    @Test("Rates are changes per second: transactions committed or rolled back, rows read and written, temporary bytes, and the interval's cache hits")
    func rates() throws {
        var later = Self.earlier
        later.time = Date(timeIntervalSince1970: 1_002)
        later.commits = 140
        later.rollbacks = 20
        later.blocksRead = 60
        later.blocksHit = 1_040
        later.rowsReturned = 1_400
        later.rowsFetched = 700
        later.rowsInserted = 20
        later.rowsUpdated = 30
        later.rowsDeleted = 40
        later.tempBytes = 4_096
        later.connectionsByState = ["active": 9]
        #expect(PGMonitoring.rates(from: Self.earlier, to: later) == PGServerRates(transactions: 25, rollbacks: 5, cacheHitRatio: 0.9, rowsRead: 300,
                                                                                  rowsWritten: 15, tempBytes: 2_048))
        var quiet = Self.earlier
        quiet.time = Date(timeIntervalSince1970: 1_004)
        #expect(PGMonitoring.rates(from: Self.earlier, to: quiet) == PGServerRates())
    }

    @Test("No rates across a reset (a first one too), a counter that went backwards, or time that didn't move: catches negative spikes in the charts")
    func noRates() {
        var reset = Self.earlier
        reset.time = Date(timeIntervalSince1970: 1_005)
        reset.statsReset = Date(timeIntervalSince1970: 1_003)
        reset.commits = 500
        #expect(PGMonitoring.rates(from: Self.earlier, to: reset) == nil)
        var neverReset = Self.earlier
        neverReset.statsReset = nil
        var firstReset = neverReset
        firstReset.time = Date(timeIntervalSince1970: 1_005)
        firstReset.statsReset = Date(timeIntervalSince1970: 1_003)
        #expect(PGMonitoring.rates(from: neverReset, to: firstReset) == nil)
        for counter in [\PGServerSample.commits, \.rollbacks, \.blocksRead, \.blocksHit, \.rowsReturned, \.rowsFetched, \.rowsInserted, \.rowsUpdated,
                        \.rowsDeleted, \.deadlocks, \.tempBytes] {
            var dropped = Self.earlier
            dropped.time = Date(timeIntervalSince1970: 1_005)
            dropped[keyPath: counter] -= 1
            #expect(PGMonitoring.rates(from: Self.earlier, to: dropped) == nil)
        }
        #expect(PGMonitoring.rates(from: Self.earlier, to: Self.earlier) == nil)
        var backwards = Self.earlier
        backwards.time = Date(timeIntervalSince1970: 999)
        #expect(PGMonitoring.rates(from: Self.earlier, to: backwards) == nil)
    }

    // MARK: Tables and settings

    @Test("Table health reads each table's counters, dates and size, in the database asked about; a table without indexes has no index scans")
    func tableStatistics() async throws {
        let columns = ["schemaname", "relname", "n_live_tup", "n_dead_tup", "seq_scan", "idx_scan", "n_tup_ins", "n_tup_upd", "n_tup_del",
                       "last_vacuum", "last_autovacuum", "last_analyze", "last_autoanalyze", "total_size"]
        let session = FakePostgresSession(profile: Self.profile, respond: { _, _, _ in
            [.rows(columns, [
                ["public", "Order Lines", "2", "1", "4", nil, "3", "0", "1", "1795846799.227636", nil, "1795846799.227869", nil, "16384"],
                ["sales", "orders", "10", "0", "1", "7", "10", "2", "0", nil, "1795846000", nil, "1795846001", "49152"],
            ])]
        })
        let tables = try await PGMonitoring.tableStatistics(in: "warehouse", session: session)
        #expect(tables == [
            PGTableStatistics(table: PGRelationRef(database: "warehouse", schema: "public", name: "Order Lines"), liveRows: 2, deadRows: 1, sequentialScans: 4,
                              rowsInserted: 3, rowsDeleted: 1, lastVacuum: Date(timeIntervalSince1970: 1_795_846_799.227636),
                              lastAnalyze: Date(timeIntervalSince1970: 1_795_846_799.227869), totalSize: 16_384),
            PGTableStatistics(table: PGRelationRef(database: "warehouse", schema: "sales", name: "orders"), liveRows: 10, sequentialScans: 1, indexScans: 7,
                              rowsInserted: 10, rowsUpdated: 2, lastAutovacuum: Date(timeIntervalSince1970: 1_795_846_000),
                              lastAutoanalyze: Date(timeIntervalSince1970: 1_795_846_001), totalSize: 49_152),
        ])
        #expect(session.executed.map(\.sql) == [PGServerStatistics.tableStatisticsQuery])
        #expect(session.executed.map(\.database) == ["warehouse"])
    }

    @Test("Settings read as pg_settings has them, in byte order, from the session's first database")
    func settings() async throws {
        let columns = ["name", "setting", "unit", "category", "short_desc", "source", "pending_restart"]
        let session = FakePostgresSession(profile: Self.profile, respond: { _, _, _ in
            [.rows(columns, [
                ["max_connections", "100", nil, "Connections and Authentication / Connection Settings", "Sets the maximum number of concurrent connections.",
                 "configuration file", "f"],
                ["shared_buffers", "16384", "8kB", "Resource Usage / Memory", "Sets the number of shared memory buffers used by the server.",
                 "configuration file", "t"],
            ])]
        })
        #expect(try await PGMonitoring.settings(session: session) == [
            PGSetting(name: "max_connections", value: "100", category: "Connections and Authentication / Connection Settings",
                      description: "Sets the maximum number of concurrent connections.", source: "configuration file"),
            PGSetting(name: "shared_buffers", value: "16384", unit: "8kB", category: "Resource Usage / Memory",
                      description: "Sets the number of shared memory buffers used by the server.", source: "configuration file", pendingRestart: true),
        ])
        #expect(session.executed.map(\.sql) == [PGServerStatistics.settingsQuery])
        #expect(PGServerStatistics.settingsQuery.hasSuffix("ORDER BY name COLLATE \"C\""))
        #expect(session.executed.map(\.database) == ["shop"])
    }

    // MARK: The query profiler

    private static let statementColumns = ["queryid", "query", "datname", "rolname", "calls", "total_time", "mean_time", "max_time", "rows",
                                           "shared_blks_hit", "shared_blks_read"]

    /// A session whose `pg_stat_statements` view is in `schema` (nil when the extension isn't installed), with 1.8's
    /// timing columns or 1.7's, that answers everything else with `read`.
    private static func profilerSession(schema: String?, executionTimes: Bool = true, readOnly: Bool = false,
                                        read: @escaping @Sendable (String) throws -> PGResult = { _ in .rows(["?column?"], [["1"]]) }) -> FakePostgresSession {
        FakePostgresSession(profile: readOnly ? readOnlyProfile : profile, respond: { sql, _, _ in
            if sql == PGStatementStatisticsReading.viewQuery {
                return [.rows(["nspname", "has_exec_time"], schema.map { [[$0, executionTimes ? "t" : "f"]] } ?? [])]
            }
            return [try read(sql)]
        })
    }

    @Test("Statements are available when the extension is installed and its view reads; not when it isn't, its library wasn't loaded, or the user may not read it")
    func availability() async throws {
        #expect(try await PGMonitoring.hasStatementStatistics(in: "shop", session: Self.profilerSession(schema: nil)) == false)
        let readable = Self.profilerSession(schema: "public")
        #expect(try await PGMonitoring.hasStatementStatistics(in: "shop", session: readable))
        #expect(readable.executed.map(\.sql) == [PGStatementStatisticsReading.viewQuery, "SELECT 1 FROM public.pg_stat_statements LIMIT 1"])
        #expect(readable.executed.map(\.database) == ["shop", "shop"])
        for code in ["55000", "42501"] {
            let unreadable = Self.profilerSession(schema: "Monitoring") { _ in
                throw PGError(PGNotice(severity: "ERROR", code: code, message: "pg_stat_statements must be loaded via \"shared_preload_libraries\""))
            }
            #expect(try await PGMonitoring.hasStatementStatistics(in: "shop", session: unreadable) == false)
            #expect(unreadable.executed.last?.sql == "SELECT 1 FROM \"Monitoring\".pg_stat_statements LIMIT 1")
        }
        let timedOut = Self.profilerSession(schema: "public") { _ in
            throw PGError(PGNotice(severity: "ERROR", code: "57014", message: "canceling statement due to statement timeout"))
        }
        await #expect(throws: PGError.self) { _ = try await PGMonitoring.hasStatementStatistics(in: "shop", session: timedOut) }
    }

    @Test("The query adds up each query ID's rows and orders by the measure asked for, reading total_time before extension 1.8 and total_exec_time from it")
    func statementQueries() {
        let modern = PGStatementStatisticsReading.View(schema: "public", hasExecutionTimes: true)
        let older = PGStatementStatisticsReading.View(schema: "Ext", hasExecutionTimes: false)
        let total = PGStatementStatisticsReading.query(modern, orderedBy: .totalTime, limit: 50)
        #expect(total.contains("sum(s.total_exec_time) AS total_time"))
        #expect(total.contains("max(s.max_exec_time) AS max_time"))
        #expect(total.contains("FROM public.pg_stat_statements s"))
        #expect(total.contains("GROUP BY s.queryid"))
        #expect(total.contains("ORDER BY sum(s.total_exec_time) DESC NULLS LAST, s.queryid"))
        #expect(total.hasSuffix("LIMIT 50"))
        let twelve = PGStatementStatisticsReading.query(older, orderedBy: .meanTime, limit: -3)
        #expect(twelve.contains("sum(s.total_time) AS total_time") && twelve.contains("max(s.max_time) AS max_time"))
        #expect(!twelve.contains("exec_time"))
        #expect(twelve.contains("FROM \"Ext\".pg_stat_statements s"))
        #expect(twelve.contains("ORDER BY sum(s.total_time) / NULLIF(sum(s.calls), 0) DESC NULLS LAST"))
        #expect(twelve.hasSuffix("LIMIT 0"))
        #expect(PGStatementStatisticsReading.query(modern, orderedBy: .calls, limit: 5).contains("ORDER BY sum(s.calls) DESC"))
        #expect(PGStatementStatisticsReading.query(modern, orderedBy: .maxTime, limit: 5).contains("ORDER BY max(s.max_exec_time) DESC"))
        #expect(PGStatementStatisticsReading.query(older, orderedBy: .rows, limit: 5).contains("ORDER BY sum(s.rows) DESC"))
    }

    @Test("Statements read each row, those of others the server hides as query ID 0, from the view's database; without the extension it's a sentence")
    func statementStatistics() async throws {
        let session = Self.profilerSession(schema: "public", executionTimes: false) { _ in
            .rows(Self.statementColumns, [
                ["-3790038546857850628", "CREATE EXTENSION IF NOT EXISTS pg_stat_statements", "postgres", "postgres", "1", "7.8925", "7.8925", "7.8925",
                 "0", "3446", "121"],
                ["8945951940339870998", "SELECT $1 FROM orders WHERE id = $2", nil, nil, "12", "0.5", "0.041666666666666664", "0.25", "12", "8", "0"],
                ["0", "<insufficient privilege>", "shop", nil, "3", "1.5", "0.5", "0.9", "3", "4", "1"],
            ])
        }
        let statements = try await PGMonitoring.statementStatistics(in: "shop", orderedBy: .totalTime, limit: 3, session: session)
        #expect(statements == [
            PGStatementStatistics(queryID: -3_790_038_546_857_850_628, query: "CREATE EXTENSION IF NOT EXISTS pg_stat_statements", database: "postgres",
                                  user: "postgres", calls: 1, totalTime: 7.8925, meanTime: 7.8925, maxTime: 7.8925, sharedBlocksHit: 3_446, sharedBlocksRead: 121),
            PGStatementStatistics(queryID: 8_945_951_940_339_870_998, query: "SELECT $1 FROM orders WHERE id = $2", calls: 12, totalTime: 0.5,
                                  meanTime: 0.041666666666666664, maxTime: 0.25, rows: 12, sharedBlocksHit: 8),
            PGStatementStatistics(queryID: 0, query: "<insufficient privilege>", database: "shop", calls: 3, totalTime: 1.5, meanTime: 0.5, maxTime: 0.9,
                                  rows: 3, sharedBlocksHit: 4, sharedBlocksRead: 1),
        ])
        let older = PGStatementStatisticsReading.View(schema: "public", hasExecutionTimes: false)
        #expect(session.executed.last?.sql == PGStatementStatisticsReading.query(older, orderedBy: .totalTime, limit: 3))
        #expect(session.executed.map(\.database) == ["shop", "shop"])
        await #expect(throws: DatabaseError.configuration(message: "The pg_stat_statements extension isn’t installed in shop.")) {
            _ = try await PGMonitoring.statementStatistics(in: "shop", orderedBy: .calls, limit: 10, session: Self.profilerSession(schema: nil))
        }
    }

    @Test("Resetting calls the extension's reset in its schema; it needs the extension, and a read-only connection refuses it before sending anything")
    func resetting() async throws {
        let session = Self.profilerSession(schema: "Monitoring")
        try await PGMonitoring.resetStatementStatistics(in: "shop", session: session)
        #expect(session.executed.map(\.sql) == [PGStatementStatisticsReading.viewQuery, "SELECT \"Monitoring\".pg_stat_statements_reset()"])
        let readOnly = Self.profilerSession(schema: "public", readOnly: true)
        await #expect(throws: DatabaseError.readOnly) { try await PGMonitoring.resetStatementStatistics(in: "shop", session: readOnly) }
        #expect(readOnly.executed.isEmpty)
        await #expect(throws: DatabaseError.self) { try await PGMonitoring.resetStatementStatistics(in: "shop", session: Self.profilerSession(schema: nil)) }
    }
}

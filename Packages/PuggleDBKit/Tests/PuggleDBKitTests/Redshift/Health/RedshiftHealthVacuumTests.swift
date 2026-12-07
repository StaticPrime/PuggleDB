import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift health VACUUM")
struct RedshiftHealthVacuumTests {
    typealias Rows = RedshiftHealthTestRows
    static let sales = RelationalObjectRef(database: "dev", schema: "public", name: "sales")

    @Test("Statements name the kind, then the table, then TO n PERCENT, BOOST and FORCE in Redshift's order: catches BOOST written before the threshold")
    func statements() {
        let sales = Rows.name("public", "sales")
        #expect(RedshiftHealthVacuum.statement(RedshiftHealthVacuumOptions()) == "VACUUM FULL")
        #expect(RedshiftHealthVacuum.statement(RedshiftHealthVacuumOptions(kind: .sortOnly, table: Self.sales, thresholdPercent: 99, boost: true))
                == "VACUUM SORT ONLY \(sales) TO 99 PERCENT BOOST")
        #expect(RedshiftHealthVacuum.statement(RedshiftHealthVacuumOptions(kind: .deleteOnly, table: Self.sales, thresholdPercent: 100, force: true))
                == "VACUUM DELETE ONLY \(sales) TO 100 PERCENT FORCE")
        #expect(RedshiftHealthVacuum.statement(RedshiftHealthVacuumOptions(kind: .reindex, table: Self.sales)) == "VACUUM REINDEX \(sales)")
        #expect(RedshiftHealthVacuum.statement(RedshiftHealthVacuumOptions(kind: .recluster, table: Self.sales)) == "VACUUM RECLUSTER \(sales)")
    }

    @Test("A table's name is quoted as Redshift's dialect quotes it, without its database: catches a name with a quote ending the identifier")
    func quoting() {
        let odd = RelationalObjectRef(database: "dev", schema: "Odd \"Schema\"", name: "t;drop")
        let statement = RedshiftHealthVacuum.statement(RedshiftHealthVacuumOptions(table: odd))
        #expect(statement == "VACUUM FULL " + RedshiftDialect().quoteIdentifier("Odd \"Schema\"") + "." + RedshiftDialect().quoteIdentifier("t;drop"))
        #expect(!statement.contains("dev"))
    }

    @Test("Each kind takes only the options Redshift takes with it: catches REINDEX with a threshold, BOOST on a whole database and FORCE with SORT ONLY")
    func problems() {
        func problems(_ options: RedshiftHealthVacuumOptions, table: RedshiftHealthTable? = nil, readOnly: Bool = false) -> [String] {
            RedshiftHealthVacuum.problems(options, table: table, isReadOnly: readOnly)
        }
        #expect(problems(RedshiftHealthVacuumOptions()).isEmpty)
        #expect(problems(RedshiftHealthVacuumOptions(kind: .sortOnly, table: Self.sales, thresholdPercent: 0, boost: true)).isEmpty)
        #expect(problems(RedshiftHealthVacuumOptions(kind: .deleteOnly, table: Self.sales, thresholdPercent: 100, force: true)).isEmpty)
        #expect(problems(RedshiftHealthVacuumOptions(kind: .reindex)) == ["VACUUM REINDEX works on one table: choose it."])
        #expect(problems(RedshiftHealthVacuumOptions(kind: .recluster)) == ["VACUUM RECLUSTER works on one table: choose it."])
        #expect(problems(RedshiftHealthVacuumOptions(kind: .reindex, table: Self.sales, thresholdPercent: 90)) == ["VACUUM REINDEX doesn’t take a threshold."])
        #expect(problems(RedshiftHealthVacuumOptions(thresholdPercent: 90)) == ["A threshold needs a table: Redshift keeps its default for a whole database."])
        #expect(problems(RedshiftHealthVacuumOptions(table: Self.sales, thresholdPercent: 101)) == ["The threshold is a whole number from 0 to 100."])
        #expect(problems(RedshiftHealthVacuumOptions(boost: true)) == ["BOOST needs a table."])
        #expect(problems(RedshiftHealthVacuumOptions(kind: .reindex, table: Self.sales, boost: true)) == ["BOOST doesn’t work with REINDEX."])
        #expect(problems(RedshiftHealthVacuumOptions(kind: .deleteOnly, table: Self.sales, boost: true)) == ["Redshift ignores BOOST with DELETE ONLY."])
        #expect(problems(RedshiftHealthVacuumOptions(kind: .sortOnly, table: Self.sales, force: true)) == ["FORCE doesn’t work with SORT ONLY."])
        #expect(problems(RedshiftHealthVacuumOptions(kind: .recluster, table: Self.sales, force: true)) == ["FORCE doesn’t work with RECLUSTER."])
        #expect(problems(RedshiftHealthVacuumOptions(force: true)) == ["FORCE needs a table: a whole database can’t be vacuumed with it."])
        #expect(problems(RedshiftHealthVacuumOptions(), readOnly: true) == [DatabaseError.readOnly.errorDescription ?? ""])
    }

    @Test("RECLUSTER is refused on tables with ALL distribution or an interleaved sort key: catches Redshift's error found only after the review")
    func reclusterTables() {
        let all = RedshiftHealthTable(database: "dev", schema: "public", name: "dates", tableID: 1, distribution: RedshiftHealthDistribution("AUTO(ALL)"))
        let interleaved = RedshiftHealthTable(database: "dev", schema: "public", name: "events", tableID: 2, sortKey: RedshiftHealthSortKey("INTERLEAVED"))
        let options = RedshiftHealthVacuumOptions(kind: .recluster, table: Self.sales)
        #expect(RedshiftHealthVacuum.problems(options, table: all) == ["RECLUSTER doesn’t work on tables with ALL distribution, as dates has."])
        #expect(RedshiftHealthVacuum.problems(options, table: interleaved) == ["RECLUSTER doesn’t work on tables with an interleaved sort key, as events has."])
        #expect(RedshiftHealthVacuum.problems(RedshiftHealthVacuumOptions(kind: .full, table: Self.sales), table: all).isEmpty)
    }

    @Test("A materialized view takes FULL, SORT ONLY and DELETE ONLY, not REINDEX or RECLUSTER: catches Redshift's error found only after the review")
    func materializedViews() {
        let view = RelationalObjectRef(database: "dev", schema: "public", name: "daily_sales")
        for kind in [RedshiftHealthVacuumKind.full, .sortOnly, .deleteOnly] {
            #expect(RedshiftHealthVacuum.problems(RedshiftHealthVacuumOptions(kind: kind, table: view, isMaterializedView: true)).isEmpty)
        }
        #expect(RedshiftHealthVacuum.problems(RedshiftHealthVacuumOptions(kind: .reindex, table: view, isMaterializedView: true))
            == ["VACUUM REINDEX doesn’t work on materialized views: Redshift vacuums one with FULL, SORT ONLY or DELETE ONLY."])
        #expect(RedshiftHealthVacuum.problems(RedshiftHealthVacuumOptions(kind: .recluster, table: view, isMaterializedView: true))
            == ["VACUUM RECLUSTER doesn’t work on materialized views: Redshift vacuums one with FULL, SORT ONLY or DELETE ONLY."])
        #expect(RedshiftHealthVacuum.statement(RedshiftHealthVacuumOptions(kind: .sortOnly, table: view, isMaterializedView: true))
            == "VACUUM SORT ONLY \(Rows.name("public", "daily_sales"))")
    }

    @Test("The review says what VACUUM locks, how long it takes and that it commits as it goes, and names a VACUUM already running: catches a review silent about another VACUUM")
    func review() {
        let table = RedshiftHealthTable(database: "dev", schema: "public", name: "sales", tableID: 1, rows: 1_000, visibleRows: 900, sizeMB: 512,
                                        unsortedPercent: 38)
        let running = [RedshiftHealthRunningVacuum(table: "public.events", status: "Sort", timeRemaining: "5m 10s")]
        let change = RedshiftHealthVacuum.change(RedshiftHealthVacuumOptions(kind: .full, table: Self.sales, boost: true), table: table, running: running)
        #expect(change.statements == ["VACUUM FULL \(Rows.name("public", "sales")) BOOST"])
        #expect(change.locks.contains("with BOOST it blocks updates and deletes on the table until it ends"))
        #expect(change.duration?.contains("sales takes 512 MB, 38% unsorted, with about 100 deleted rows") == true)
        #expect(change.duration?.contains("Its progress shows while it runs") == true)
        #expect(change.notes.contains { $0.contains("commits as it goes") })
        #expect(change.notes.contains { $0.contains("Another VACUUM is running now on public.events") })
        #expect(change.notes.contains("At Redshift’s default threshold, 95%, it skips sorting when at least 95% of the rows are sorted, and reclaims space "
            + "until at least 95% of the rows aren’t deleted."))
        #expect(change.notes.contains { $0.contains("does nothing") })

        let serverless = RedshiftHealthVacuum.change(RedshiftHealthVacuumOptions(kind: .sortOnly, table: Self.sales, thresholdPercent: 80),
                                                    deployment: .serverless)
        #expect(serverless.duration?.contains("Serverless bills the compute it uses") == true)
        #expect(serverless.notes.contains("At 80%, it skips sorting when at least 80% of the rows are sorted."))
        #expect(!serverless.notes.contains { $0.contains("Another VACUUM") })
        #expect(serverless.locks.hasSuffix("hold it up."))

        let database = RedshiftHealthVacuum.change(RedshiftHealthVacuumOptions())
        #expect(database.locks.contains("every table in the database, one after another"))
        #expect(database.duration?.contains("can take hours") == true)
    }

    @Test("SVV_VACUUM_PROGRESS's rows say whether a VACUUM is running and how long it has left: catches the last finished VACUUM taken for a running one")
    func progress() {
        let result = Rows.result(["table_name", "status", "time_remaining_estimate"], [["sales", "Sort", "5m 10s"], ["events", "Completed", nil],
                                                                                     ["dates", "Skipped", nil], ["users", "Merge", nil]])
        let progress = RedshiftHealthVacuum.progress(from: result)
        #expect(progress.map(\.isRunning) == [true, false, false, true])
        #expect(progress[0].sentence == "Sort: about 5m 10s left" && progress[1].sentence == "Completed" && progress[3].sentence == "Merge")
        #expect(RedshiftHealthVacuum.progressSQL == "SELECT * FROM svv_vacuum_progress")
    }

    @Test("SYS_VACUUM_HISTORY's rows are read with their duration in seconds and say what each did: catches microseconds shown as seconds")
    func history() {
        let columns = ["query_id", "transaction_id", "user_id", "database_name", "schema_name", "table_name", "table_id", "vacuum_type", "is_automatic",
                       "status", "start_time", "end_time", "duration", "rows_before_vacuum", "size_before_vacuum", "reclaimable_rows", "reclaimed_rows",
                       "reclaimed_blocks", "sortedrows_before_vacuum", "sortedrows_after_vacuum"]
        let result = Rows.result(columns, [
            ["12", "345", "100", "dev", "public", "sales", "108313", "Full", "f", "Complete", "2026-12-07 01:00:00", "2026-12-07 01:03:02", "182000000",
             "1000", "40", "120", "120", "5", "500", "380"],
            [nil, "346", "1", "dev", "public", "events", "108400", "Delete", "t", "Skipped", "2026-12-07 01:10:00", "2026-12-07 01:10:01", "1000000",
             "10", "1", "0", "0", "0", "10", "0"],
            ["13", "347", "100", "dev", "public", "users", "108500", "Sort", "false", "Sort", "2026-12-07 01:20:00", nil, nil, nil, nil, nil, nil, nil,
             nil, nil],
            ["14", "348", "100", "dev", "public", "venue", "108600", "Recluster", "f", "Failed", "2026-12-07 01:30:00", "2026-12-07 01:30:05", "5000000",
             nil, nil, nil, nil, nil, nil, nil],
            ["15", "349", "100", "dev", "public", "date", "108700", "Full", "f", "Complete", "2026-12-07 01:40:00", "2026-12-07 01:40:02", "2000000",
             "10", "1", "0", "0", "0", "10", "0"]
        ])
        let records = RedshiftHealthVacuum.records(from: result)
        #expect(records.map(\.id) == [0, 1, 2, 3, 4])
        #expect(records[0].kind == .full && records[0].duration == 182 && !records[0].isAutomatic && records[0].tableTitle == "public.sales")
        #expect(records[0].sentence == "Reclaimed 120 deleted rows and 5 MB, and sorted 380 rows, in 3 min 2 s.")
        #expect(records[1].isAutomatic && records[1].kind == .deleteOnly && records[1].sentence == "Skipped: there was nothing to do.")
        #expect(records[2].isRunning && records[2].sentence == "Running: Sort.")
        #expect(records[3].kind == .recluster && records[3].sentence == "Failed.")
        #expect(records[4].sentence == "Finished in 2 s: nothing needed reclaiming or sorting.")
    }

    @Test("Running vacuums from the history leave out ended rows and those that started more than a day ago: catches a VACUUM cut off by a restart reported forever")
    func runningFromHistory() {
        let now = Rows.date(2026, 12, 7, 12)
        let records = [
            RedshiftHealthVacuumRecord(id: 0, schema: "public", table: "sales", type: "Full", status: "Merge", start: Rows.date(2026, 12, 7, 11)),
            RedshiftHealthVacuumRecord(id: 1, schema: "public", table: "old", type: "Full", status: "Sort", start: Rows.date(2026, 12, 5)),
            RedshiftHealthVacuumRecord(id: 2, schema: "public", table: "done", type: "Full", status: "Complete", start: Rows.date(2026, 12, 7, 11),
                                       end: Rows.date(2026, 12, 7, 11, 5), duration: 300)
        ]
        #expect(RedshiftHealthVacuum.running(in: records, now: now) == [RedshiftHealthRunningVacuum(table: "public.sales", status: "Merge")])
    }

    @Test("A superuser on a provisioned cluster asks SVV_VACUUM_PROGRESS what's running; on Serverless it asks the history: catches a provisioned-only view queried on Serverless")
    func runningQueries() async throws {
        let session = Rows.session { sql, _, _ in
            if sql == RedshiftHealthVacuum.progressSQL { return Rows.events(["table_name", "status", "time_remaining_estimate"], [["sales", "Sort", "1m 0s"]]) }
            return Rows.events(["table_name", "schema_name", "status", "start_time", "end_time"], [["events", "public", "Delete", nil, nil]])
        }
        let provisioned = try await RedshiftHealthVacuum.running(deployment: .provisioned, isSuperuser: true, in: "dev", on: session)
        #expect(provisioned == [RedshiftHealthRunningVacuum(table: "sales", status: "Sort", timeRemaining: "1m 0s")])
        let serverless = try await RedshiftHealthVacuum.running(deployment: .serverless, isSuperuser: true, in: "dev", on: session)
        #expect(serverless == [RedshiftHealthRunningVacuum(table: "public.events", status: "Delete")])
        let user = try await RedshiftHealthVacuum.running(deployment: .provisioned, isSuperuser: false, in: "dev", on: session)
        #expect(user.map(\.table) == ["public.events"])
        #expect(session.sentSQL == [RedshiftHealthVacuum.progressSQL, RedshiftHealthVacuum.historySQL(limit: 50), RedshiftHealthVacuum.historySQL(limit: 50)])
    }

    @Test("The outcome is the person's own latest VACUUM of the table since it started, or says Redshift recorded none: catches Redshift's background vacuum reported as theirs")
    func outcome() {
        let started = Rows.date(2026, 12, 7, 12)
        let options = RedshiftHealthVacuumOptions(kind: .deleteOnly, table: Self.sales)
        let records = [
            RedshiftHealthVacuumRecord(id: 0, table: "sales", type: "Delete", isAutomatic: true, status: "Complete", start: started.addingTimeInterval(5),
                                       end: started.addingTimeInterval(6), duration: 1, reclaimedRows: 999),
            RedshiftHealthVacuumRecord(id: 1, table: "sales", type: "Delete", status: "Complete", start: started.addingTimeInterval(-30),
                                       end: started.addingTimeInterval(40), duration: 70, reclaimedRows: 7),
            RedshiftHealthVacuumRecord(id: 2, table: "sales", type: "Delete", status: "Complete", start: started.addingTimeInterval(-3_600),
                                       end: started.addingTimeInterval(-3_500), duration: 100, reclaimedRows: 3)
        ]
        #expect(RedshiftHealthVacuum.outcome(of: options, records: records, startedAt: started) == "Reclaimed 7 deleted rows, in 1 min 10 s.")
        #expect(RedshiftHealthVacuum.outcome(of: options, records: [records[0], records[2]], startedAt: started).contains("no record of it yet"))
        #expect(RedshiftHealthVacuum.outcome(of: RedshiftHealthVacuumOptions(), records: records, startedAt: started)
                == "VACUUM finished. The history shows what it did to each table.")
    }

    @Test("History, summary and event reads limit their rows and write names as literals: catches a table name ending the summary's literal")
    func sql() {
        #expect(RedshiftHealthVacuum.historySQL() == "SELECT * FROM sys_vacuum_history ORDER BY start_time DESC LIMIT 200")
        #expect(RedshiftHealthVacuum.historySQL(tableID: 108_313, limit: 0) == "SELECT * FROM sys_vacuum_history WHERE table_id = 108313 ORDER BY start_time DESC LIMIT 1")
        #expect(RedshiftHealthVacuum.summarySQL(table: #"it's\"#) == #"SELECT * FROM svv_vacuum_summary WHERE table_name = 'it''s\\' ORDER BY xid DESC LIMIT 100"#)
        #expect(RedshiftHealthVacuum.eventsSQL(tableID: 7).contains("FROM stl_vacuum WHERE table_id = 7 ORDER BY eventtime DESC LIMIT 100"))
    }

    @Test("SVV_VACUUM_SUMMARY and STL_VACUUM rows are read by name, background vacuums marked: catches elapsed microseconds read as seconds")
    func summaryAndEvents() {
        let summaries = RedshiftHealthVacuum.summaries(from: Rows.result(
            ["table_name", "xid", "sort_partitions", "merge_increments", "elapsed_time", "row_delta", "sortedrow_delta", "block_delta", "max_merge_partitions"],
            [["sales", "2341", "4", "2", "2500000", "-120", "380", "-5", "16"]]))
        #expect(summaries == [RedshiftHealthVacuumSummary(id: 0, table: "sales", transactionID: 2_341, sortPartitions: 4, mergeIncrements: 2, elapsed: 2.5,
                                                          rowDelta: -120, sortedRowDelta: 380, blockDelta: -5)])
        let events = RedshiftHealthVacuum.events(from: Rows.result(
            ["xid", "table_id", "status", "rows", "sortedrows", "blocks", "eventtime", "reclaimable_rows", "reclaimable_space_mb"],
            [["2341", "108313", "[VacuumBG] Started Delete Only", "1000", "900", "40", "2026-12-07 01:00:00", "120", "5"],
             ["2342", "108313", "Skipped (sort only, sorted>=95%)", "1000", "990", "40", "2026-12-07 02:00:00", "0", "0"]]))
        #expect(events.map(\.isAutomatic) == [true, false] && events[1].status == "Skipped (sort only, sorted>=95%)" && events[0].reclaimableMB == 5)
    }

    @Test("Kinds come from SYS_VACUUM_HISTORY's words and say which options they take: catches DELETE ONLY offered BOOST")
    func kinds() {
        #expect(RedshiftHealthVacuumKind(historyType: "Sort") == .sortOnly && RedshiftHealthVacuumKind(historyType: " delete ") == .deleteOnly)
        #expect(RedshiftHealthVacuumKind(historyType: "Something") == nil)
        #expect(RedshiftHealthVacuumKind.allCases.filter(\.takesBoost) == [.full, .sortOnly, .recluster])
        #expect(RedshiftHealthVacuumKind.allCases.filter(\.takesForce) == [.full, .deleteOnly, .reindex])
        #expect(RedshiftHealthVacuumKind.allCases.filter(\.needsTable) == [.reindex, .recluster])
    }
}

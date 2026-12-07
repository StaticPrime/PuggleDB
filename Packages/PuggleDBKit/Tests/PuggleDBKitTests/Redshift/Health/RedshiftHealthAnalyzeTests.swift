import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift health ANALYZE")
struct RedshiftHealthAnalyzeTests {
    typealias Rows = RedshiftHealthTestRows
    static let sales = RelationalObjectRef(database: "dev", schema: "public", name: "sales")

    @Test("Statements set the threshold first when asked, then ANALYZE with its columns: catches the threshold set after ANALYZE has run")
    func statements() {
        let sales = Rows.name("public", "sales")
        #expect(RedshiftHealthAnalyze.statements(RedshiftHealthAnalyzeOptions()) == ["ANALYZE VERBOSE ALL COLUMNS"])
        #expect(RedshiftHealthAnalyze.statements(RedshiftHealthAnalyzeOptions(table: Self.sales, columns: .predicate))
                == ["ANALYZE VERBOSE \(sales) PREDICATE COLUMNS"])
        let quoted = RedshiftDialect().quoteIdentifier("Price Paid")
        #expect(quoted.hasPrefix("\""))
        #expect(RedshiftHealthAnalyze.statements(RedshiftHealthAnalyzeOptions(table: Self.sales, columns: .chosen(["qtysold", "Price Paid"]), verbose: false))
                == ["ANALYZE \(sales) (\(RedshiftDialect().quoteIdentifier("qtysold")), \(quoted))"])
        #expect(RedshiftHealthAnalyze.statements(RedshiftHealthAnalyzeOptions(table: Self.sales, thresholdPercent: 0))
                == ["SET analyze_threshold_percent TO 0", "ANALYZE VERBOSE \(sales) ALL COLUMNS"])
        #expect(RedshiftHealthAnalyze.statements(RedshiftHealthAnalyzeOptions(thresholdPercent: 0.01)).first == "SET analyze_threshold_percent TO 0.01")
    }

    @Test("Columns need a table, a materialized view takes none, and the threshold is a percentage: catches a column list sent for a materialized view")
    func problems() {
        #expect(RedshiftHealthAnalyze.problems(RedshiftHealthAnalyzeOptions()).isEmpty)
        #expect(RedshiftHealthAnalyze.problems(RedshiftHealthAnalyzeOptions(columns: .chosen(["a"]))) == ["Choose the table whose columns to analyze."])
        #expect(RedshiftHealthAnalyze.problems(RedshiftHealthAnalyzeOptions(table: Self.sales, columns: .chosen(["a"]), isMaterializedView: true))
                == ["Redshift analyzes a materialized view whole: it takes no list of columns for one."])
        #expect(RedshiftHealthAnalyze.problems(RedshiftHealthAnalyzeOptions(table: Self.sales, columns: .chosen([]))) == ["Choose at least one column."])
        #expect(RedshiftHealthAnalyze.problems(RedshiftHealthAnalyzeOptions(thresholdPercent: 101)) == ["The threshold is a percentage from 0 to 100."])
        #expect(RedshiftHealthAnalyze.problems(RedshiftHealthAnalyzeOptions(thresholdPercent: -1)) == ["The threshold is a percentage from 0 to 100."])
        #expect(RedshiftHealthAnalyze.problems(RedshiftHealthAnalyzeOptions(), isReadOnly: true) == [DatabaseError.readOnly.errorDescription ?? ""])
    }

    @Test("The review says ANALYZE skips tables that hardly changed, unless the threshold is 0: catches a skipped table reported as analyzed")
    func review() {
        let table = RedshiftHealthTable(database: "dev", schema: "public", name: "sales", tableID: 1, sizeMB: 40, statsOff: 12)
        let change = RedshiftHealthAnalyze.change(RedshiftHealthAnalyzeOptions(table: Self.sales, columns: .predicate), table: table, deployment: .serverless)
        #expect(change.locks.contains("doesn’t change the data"))
        #expect(change.duration?.contains("sales takes 40 MB") == true && change.duration?.contains("Serverless bills") == true)
        #expect(change.notes.contains { $0.contains("fewer than 10% of whose rows changed") && $0.contains("ANALYZE SKIP") })
        #expect(change.notes.contains { $0.contains("filtered, joined or grouped on") })
        #expect(change.notes.contains("sales’s statistics are 12% stale now."))
        let forced = RedshiftHealthAnalyze.change(RedshiftHealthAnalyzeOptions(thresholdPercent: 0))
        #expect(forced.statements.count == 2 && forced.notes.contains { $0.contains("With the threshold at 0") })
        #expect(forced.notes.contains("With no table named, it also analyzes the system catalog’s tables."))
    }

    @Test("The outcome reads ANALYZE SKIP and the missing predicate columns from what Redshift sent: catches ANALYZE SKIP reported as done")
    func outcome() {
        let options = RedshiftHealthAnalyzeOptions(table: Self.sales, columns: .predicate)
        let skipped = [RedshiftHealthStatementRun(statement: "ANALYZE", summaries: ["ANALYZE SKIP"])]
        #expect(RedshiftHealthAnalyze.outcome(skipped, options: options).hasPrefix("Redshift skipped public.sales"))
        let noPredicates = [RedshiftHealthStatementRun(statement: "ANALYZE",
                                                       messages: [Rows.info(#"No predicate columns found for "sales". Analyzing all columns."#)],
                                                       summaries: ["ANALYZE"])]
        #expect(RedshiftHealthAnalyze.outcome(noPredicates, options: options) == "Analyzed every column of public.sales: Redshift had no predicate columns for it yet.")
        #expect(RedshiftHealthAnalyze.outcome([RedshiftHealthStatementRun(statement: "ANALYZE", summaries: ["ANALYZE"])], options: options)
                == "Analyzed public.sales.")
        #expect(RedshiftHealthAnalyze.outcome([], options: RedshiftHealthAnalyzeOptions()) == "Analyzed the database.")
    }

    @Test("SYS_ANALYZE_HISTORY's rows are read with or without schema_name, statuses in words: catches the sample's extra column breaking the read")
    func history() {
        let result = Rows.result(["user_id", "transaction_id", "database_name", "schema_name", "table_name", "table_id", "is_automatic", "Status",
                                  "start_time", "end_time", "rows", "modified_rows", "analyze_threshold_percent", "last_analyze_time"], [
            ["100", "5", "dev", "public", "sales", "108313", "f", "Full", "2026-12-07 01:00:00", "2026-12-07 01:00:04", "1000.0", "250.0", "10",
             "2026-12-01 00:00:00"],
            ["1", "6", "dev", nil, "events", "108400", "t", "PredicateColumn", "2026-12-07 02:00:00", nil, "10", "0", "10", nil],
            ["1", "7", "dev", "public", "users", "108500", "t", "Skipped", nil, nil, "0", nil, nil, nil]
        ])
        let records = RedshiftHealthAnalyze.records(from: result)
        #expect(records.map(\.statusTitle) == ["All columns", "Predicate columns", "Skipped"])
        #expect(records[0].tableTitle == "public.sales" && records[0].duration == 4 && records[0].modifiedPercent == 25 && !records[0].isAutomatic)
        #expect(records[0].lastAnalyzed == Rows.date(2026, 12, 1) && records[0].thresholdPercent == 10)
        #expect(records[1].tableTitle == "events" && records[1].isAutomatic && records[1].duration == nil)
        #expect(records[2].modifiedPercent == nil)
        #expect(RedshiftHealthAnalyze.historySQL(tableID: 9, limit: 5) == "SELECT * FROM sys_analyze_history WHERE table_id = 9 ORDER BY start_time DESC LIMIT 5")
    }
}

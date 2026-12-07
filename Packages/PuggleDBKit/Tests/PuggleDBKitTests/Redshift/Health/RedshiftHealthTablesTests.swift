import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift table health")
struct RedshiftHealthTablesTests {
    typealias Rows = RedshiftHealthTestRows

    @Test("Distribution reads every form SVV_TABLE_INFO writes, AUTO's included: catches AUTO(KEY(c)) read as no key")
    func distribution() {
        let even = RedshiftHealthDistribution("EVEN")
        #expect(even.style == .even && !even.isAutomatic && even.title == "Even")
        let key = RedshiftHealthDistribution("KEY(customer_id)")
        #expect(key.style == .key && key.key == "customer_id" && key.title == "Key (customer_id)")
        #expect(RedshiftHealthDistribution("ALL").style == .all)
        let autoAll = RedshiftHealthDistribution("AUTO(ALL)")
        #expect(autoAll.style == .all && autoAll.isAutomatic && autoAll.title == "Auto: All")
        let autoKey = RedshiftHealthDistribution(" AUTO(KEY(listid)) ")
        #expect(autoKey.style == .key && autoKey.key == "listid" && autoKey.isAutomatic)
        let bareAuto = RedshiftHealthDistribution("AUTO")
        #expect(bareAuto.style == nil && bareAuto.isAutomatic && bareAuto.title == "Auto")
        let other = RedshiftHealthDistribution("SOMETHING NEW")
        #expect(other.style == nil && !other.isAutomatic && other.title == "SOMETHING NEW")
    }

    @Test("Sort keys read a column, AUTO before and after Redshift chose, and INTERLEAVED: catches an interleaved key taken for a column named INTERLEAVED")
    func sortKeys() {
        let plain = RedshiftHealthSortKey("dateid", columnCount: 3, firstColumnEncoding: "az64")
        #expect(plain.firstColumn == "dateid" && plain.exists && !plain.isAutomatic && plain.title == "dateid + 2 more" && !plain.isFirstColumnRaw)
        let unchosen = RedshiftHealthSortKey("AUTO(SORTKEY)")
        #expect(unchosen.isAutomatic && unchosen.firstColumn == nil && unchosen.title == "Auto")
        let chosen = RedshiftHealthSortKey("AUTO(SORTKEY(saletime))", columnCount: 1, firstColumnEncoding: "none")
        #expect(chosen.isAutomatic && chosen.firstColumn == "saletime" && chosen.title == "Auto: saletime" && chosen.isFirstColumnRaw)
        let interleaved = RedshiftHealthSortKey("INTERLEAVED", columnCount: 2)
        #expect(interleaved.isInterleaved && interleaved.firstColumn == nil && interleaved.exists && interleaved.title == "Interleaved (2)")
        let none = RedshiftHealthSortKey(nil)
        #expect(!none.exists && none.title == "None")
    }

    @Test("The list's SQL quotes the view's reserved column names and writes names as Redshift literals: catches a backslash ending the literal early")
    func listSQL() {
        let all = RedshiftHealthTables.listSQL()
        #expect(all.contains(#"SELECT "database", "schema", "table", table_id"#))
        #expect(all.contains("FROM svv_table_info") && !all.contains("WHERE") && all.hasSuffix(#"ORDER BY size DESC, "schema", "table""#))
        let one = RedshiftHealthTables.listSQL(schema: #"it's\"#, table: "sales")
        #expect(one.contains(#"WHERE "schema" = 'it''s\\' AND "table" = 'sales'"#))
    }

    @Test("Rows are read by column name whatever their case, with CHAR padding trimmed and numbers read from decimals: catches a column moved in a newer release")
    func readsRows() {
        let result = Rows.result(
            ["Table_ID", "schema", "table", "database", "diststyle", "sortkey1", "sortkey_num", "sortkey1_enc", "encoded", "tbl_rows",
             "estimated_visible_rows", "size", "pct_used", "unsorted", "vacuum_sort_benefit", "stats_off", "skew_rows", "skew_sortkey1",
             "max_varchar", "create_time", "risk_event", "a_new_column"],
            [["108313", "public  ", "sales", "dev", "KEY(listid)", "dateid", "2", "none                            ", "Y, AUTO(ENCODE)", "172456",
              "170000", "37", "0.0012", "12.50", "20.00", "8.30", "1.05", "4.00", "256", "2026-12-01 10:00:00.123456", nil, "x"],
             [nil, "public", "no_id", "dev", "EVEN", nil, "0", nil, "N", "1", "1", "1", "0", nil, nil, "0", "1", nil, nil, nil, nil, nil]])
        let tables = RedshiftHealthTables.tables(from: result)
        #expect(tables.count == 1)
        let sales = tables[0]
        #expect(sales.tableID == 108_313 && sales.schema == "public" && sales.name == "sales" && sales.database == "dev")
        #expect(sales.distribution.key == "listid" && sales.sortKey.firstColumn == "dateid" && sales.sortKey.columnCount == 2)
        #expect(sales.sortKey.isFirstColumnRaw)
        #expect(sales.isEncoded == true && sales.isAutoEncoded && sales.encodingTitle == "Auto")
        #expect(sales.rows == 172_456 && sales.visibleRows == 170_000 && sales.deletedRows == 2_456 && sales.sizeMB == 37)
        #expect(sales.unsortedPercent == 12.5 && sales.vacuumSortBenefit == 20 && sales.statsOff == 8.3 && sales.sortKeySkew == 4)
        #expect(sales.maxVarchar == 256 && sales.createTime == Rows.date(2026, 12, 1, 10).addingTimeInterval(0.123456) && sales.riskEvent == nil)
        #expect(sales.object == RelationalObjectRef(database: "dev", schema: "public", name: "sales"))
    }

    @Test("Problems follow Redshift's thresholds: more than 5% unsorted with a sort benefit, statistics more than 5 off, deleted rows past 5%: catches a table flagged at exactly the threshold")
    func thresholds() {
        func table(rows: Int64 = 1_000_000, visible: Int64? = nil, unsorted: Double? = nil, benefit: Double? = nil, stale: Double? = nil) -> RedshiftHealthTable {
            RedshiftHealthTable(database: "dev", schema: "public", name: "t", tableID: 1, rows: rows, visibleRows: visible ?? rows, unsortedPercent: unsorted,
                                vacuumSortBenefit: benefit, statsOff: stale)
        }
        #expect(table(unsorted: 5, benefit: 50).problems.isEmpty)
        #expect(table(unsorted: 6, benefit: 9).problems.isEmpty)
        let unsorted = table(unsorted: 6, benefit: 20).problems
        #expect(unsorted.map(\.kind) == [.unsorted] && unsorted[0].fix == .vacuum(.sortOnly) && unsorted[0].severity == .advice)
        #expect(table(unsorted: 60, benefit: 20).problems.first?.severity == .warning)
        #expect(table(unsorted: 19).problems.isEmpty)
        #expect(table(unsorted: 20).problems.map(\.kind) == [.unsorted])

        #expect(table(stale: 5).problems.isEmpty)
        let stale = table(stale: 5.5).problems
        #expect(stale.map(\.kind) == [.staleStatistics] && stale[0].fix == .analyze)
        #expect(table(stale: 100).problems.first?.finding == "It has no statistics, or they’re entirely out of date.")

        #expect(table(rows: 100_000, visible: 95_000).problems.isEmpty)
        let deleted = table(rows: 100_000, visible: 90_000).problems
        #expect(deleted.map(\.kind) == [.deletedRows] && deleted[0].fix == .vacuum(.deleteOnly))
        #expect(table(rows: 1_000, visible: 500).problems.isEmpty, "Too few deleted rows to be worth a vacuum.")
    }

    @Test("Skew and encodings count only on big tables, with advice that fits the distribution: catches a 10-row table flagged for skew")
    func skewAndEncoding() {
        var table = RedshiftHealthTable(database: "dev", schema: "public", name: "events", tableID: 2, distribution: RedshiftHealthDistribution("KEY(user_id)"),
                                        sortKey: RedshiftHealthSortKey("eventtime", columnCount: 1, firstColumnEncoding: "az64"), isEncoded: false,
                                        rows: 10, visibleRows: 10, rowSkew: 9, sortKeySkew: 12)
        #expect(table.problems.isEmpty)
        table.rows = 5_000_000
        table.visibleRows = 5_000_000
        let problems = table.problems
        #expect(problems.map(\.kind) == [.rowSkew, .notEncoded, .sortKeySkew])
        #expect(problems[0].severity == .warning && problems[0].advice.contains("user_id"))
        #expect(problems[1].fix == .analyzeCompression)
        #expect(problems[2].advice.contains("ENCODE RAW on eventtime"))
        #expect(table.worstSeverity == .warning)

        table.distribution = RedshiftHealthDistribution("AUTO(KEY(user_id))")
        #expect(table.problems[0].advice.contains("Redshift chose user_id itself"))
        table.isAutoEncoded = true
        #expect(!table.problems.map(\.kind).contains(.notEncoded), "ENCODE AUTO tables have their encodings chosen for them.")
    }

    @Test("A COPY with EXPLICIT_IDS is reported with its time: catches the risk_event's parts read in the wrong order")
    func identityRisk() {
        let table = RedshiftHealthTable(database: "dev", schema: "public", name: "t", tableID: 3, riskEvent: "1|1107|2019-06-22 07:16:11.292952")
        #expect(table.problems.map(\.kind) == [.identityRisk])
        #expect(table.problems[0].finding.contains("(2019-06-22 07:16:11)"))
        #expect(RedshiftHealthTable(database: "dev", schema: "public", name: "t", tableID: 3, riskEvent: "0|1|x").problems.isEmpty)
    }

    @Test("Timestamps are read as UTC with or without fractions, a T or a zone; anything else is nil: catches a local-time reading")
    func dates() {
        #expect(RedshiftHealthRows.date(from: "2026-12-07 01:02:03") == Rows.date(2026, 12, 7, 1, 2, 3))
        #expect(RedshiftHealthRows.date(from: "2026-12-07T01:02:03.5Z") == Rows.date(2026, 12, 7, 1, 2, 3).addingTimeInterval(0.5))
        #expect(RedshiftHealthRows.date(from: "2026-12-07 01:02:03+00") == Rows.date(2026, 12, 7, 1, 2, 3))
        #expect(RedshiftHealthRows.date(from: "2026-12-07") == Rows.date(2026, 12, 7))
        #expect(RedshiftHealthRows.date(from: "2026-13-07") == nil)
        #expect(RedshiftHealthRows.date(from: "yesterday") == nil)
        #expect(RedshiftHealthRows.date(from: "2026-12-07 1:2") == nil)
    }

    @Test("Booleans read t, true, y and 1, and their opposites; whole numbers read decimals: catches usesuper 't' read as false")
    func values() {
        let result = Rows.result(["a", "b", "c", "d", "e"], [["t", "FALSE", "Y", "12.6", " "]])
        let row = RedshiftHealthRows(result).rows[0]
        #expect(row.flag("a") == true && row.flag("b") == false && row.flag("c") == true && row.flag("e") == nil && row.flag("missing") == nil)
        #expect(row.int64("d") == 13 && row.double("d") == 12.6 && row.text("e") == nil && row.has("A") && !row.has("z"))
    }

    @Test("Access says what a user who isn't a superuser may not see, and nothing for a superuser: catches a partial list shown as complete")
    func access() throws {
        let admin = try #require(RedshiftHealthAccess.access(from: Rows.result(["usename", "usesuper"], [["puggle_admin", "t"]])))
        #expect(admin.isSuperuser && admin.tablesNote == nil && admin.superuserViewsNote == nil && admin.vacuumHistoryNote == nil)
        let user = try #require(RedshiftHealthAccess.access(from: Rows.result(["usename", "usesuper"], [["puggle", "f"]])))
        #expect(!user.isSuperuser && user.tablesNote?.contains("SVV_TABLE_INFO") == true && user.vacuumHistoryNote?.contains("puggle") == true)
        #expect(RedshiftHealthAccess.access(from: Rows.result(["usename", "usesuper"], [])) == nil)
    }

    @Test("Reading the list asks the connected database once, with the schema and table literals: catches a second query on Serverless")
    func list() async throws {
        let session = Rows.session { sql, _, database in
            #expect(database == "dev")
            return Rows.events(["table_id", "schema", "table"], [["7", "public", "sales"]])
        }
        let tables = try await RedshiftHealthTables.list(schema: "public", table: "sales", in: "dev", on: session)
        #expect(tables.map(\.name) == ["sales"])
        #expect(session.sentSQL == [RedshiftHealthTables.listSQL(schema: "public", table: "sales")])
    }

    @Test("Numbers are written plainly: catches a duration written in seconds past a minute")
    func text() {
        #expect(RedshiftHealthText.megabytes(512) == "512 MB")
        #expect(RedshiftHealthText.duration(45) == "45 s")
        #expect(RedshiftHealthText.duration(182) == "3 min 2 s")
        #expect(RedshiftHealthText.duration(7_200) == "2 h")
        #expect(RedshiftHealthText.duration(7_500) == "2 h 5 min")
        #expect(RedshiftHealthText.percent(38) == "38%")
        #expect(RedshiftHealthText.count(1, "table") == "1 table")
    }
}

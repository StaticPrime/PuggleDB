import Foundation
import Testing
@testable import PuggleDBKit

/// Query history through INFORMATION_SCHEMA's table functions: the SQL each filter writes, the rows read back, running
/// queries without the one reading them, and SYSTEM$CANCEL_QUERY.
@Suite("Snowflake query history")
struct SnowflakeQueryHistoryTests {
    static let pacific = TimeZone(secondsFromGMT: -8 * 3600)!

    static func row(_ values: [String: String]) -> RelationalRow {
        SnowflakeQueryHistory.columns.map { values[$0] }
    }

    @Test("The last 24 hours' queries, newest first, through the database's INFORMATION_SCHEMA")
    func defaultFilter() {
        #expect(SnowflakeQueryHistory.sql(SnowflakeQueryHistoryFilter(), database: "SHOP") == """
            SELECT \(SnowflakeQueryHistory.columns.joined(separator: ", "))
            FROM TABLE(SHOP.INFORMATION_SCHEMA.QUERY_HISTORY(END_TIME_RANGE_START => DATEADD('HOUR', -24, CURRENT_TIMESTAMP()), RESULT_LIMIT => 100))
            ORDER BY START_TIME DESC
            LIMIT 100
            """)
        #expect(SnowflakeQueryHistory.sql(SnowflakeQueryHistoryFilter(), database: "my db").contains("FROM TABLE(\"my db\".INFORMATION_SCHEMA.QUERY_HISTORY("))
    }

    @Test("A user, a warehouse or a session picks the table function; status and text are conditions, read from the most the function gives")
    func filters() {
        var filter = SnowflakeQueryHistoryFilter()
        filter.user = "PUGGLE"
        filter.warehouse = "COMPUTE_WH"
        filter.status = .failed
        filter.text = "o'brien"
        filter.limit = 50
        filter.range = .lastHour
        #expect(SnowflakeQueryHistory.sql(filter, database: "SHOP") == """
            SELECT \(SnowflakeQueryHistory.columns.joined(separator: ", "))
            FROM TABLE(SHOP.INFORMATION_SCHEMA.QUERY_HISTORY_BY_USER(USER_NAME => 'PUGGLE', END_TIME_RANGE_START => DATEADD('HOUR', -1, CURRENT_TIMESTAMP()), RESULT_LIMIT => 10000))
            WHERE WAREHOUSE_NAME = 'COMPUTE_WH'
              AND UPPER(EXECUTION_STATUS) IN ('FAILED_WITH_ERROR', 'FAILED_WITH_INCIDENT')
              AND CONTAINS(LOWER(QUERY_TEXT), LOWER('o''brien'))
            ORDER BY START_TIME DESC
            LIMIT 50
            """)
        filter = SnowflakeQueryHistoryFilter()
        filter.warehouse = "COMPUTE_WH"
        filter.range = .last7Days
        #expect(SnowflakeQueryHistory.sql(filter, database: "SHOP").contains(
            "QUERY_HISTORY_BY_WAREHOUSE(WAREHOUSE_NAME => 'COMPUTE_WH', END_TIME_RANGE_START => DATEADD('DAY', -7, CURRENT_TIMESTAMP()), RESULT_LIMIT => 100))"))
        filter.session = " 4711 "
        filter.user = "LOADER"
        filter.status = .running
        let session = SnowflakeQueryHistory.sql(filter, database: "SHOP")
        #expect(session.contains("QUERY_HISTORY_BY_SESSION(SESSION_ID => 4711, "))
        #expect(session.contains("WHERE USER_NAME = 'LOADER'\n  AND WAREHOUSE_NAME = 'COMPUTE_WH'\n  AND UPPER(EXECUTION_STATUS) IN ('RUNNING', 'QUEUED', 'BLOCKED', 'RESUMING_WAREHOUSE')"))
    }

    @Test("A range between two times is written with its offset, read the same whatever the session's formats")
    func between() throws {
        var filter = SnowflakeQueryHistoryFilter()
        let start = Date(timeIntervalSince1970: 1_796_000_000)
        filter.range = .between(start, start.addingTimeInterval(5400.25))
        let sql = SnowflakeQueryHistory.sql(filter, database: "SHOP", timeZone: Self.pacific)
        #expect(sql.contains("END_TIME_RANGE_START => TO_TIMESTAMP_LTZ('2026-11-29 16:53:20.000 -08:00', 'YYYY-MM-DD HH24:MI:SS.FF3 TZH:TZM'), "
            + "END_TIME_RANGE_END => TO_TIMESTAMP_LTZ('2026-11-29 18:23:20.250 -08:00', 'YYYY-MM-DD HH24:MI:SS.FF3 TZH:TZM')"))
        #expect(SnowflakeQueryHistoryFilter().problem == nil)
        filter.range = .between(start, start)
        #expect(filter.problem == "The range ends before it starts.")
        filter.range = .between(Date().addingTimeInterval(-8 * 86_400), Date())
        #expect(filter.problem?.contains("7 days") == true)
        filter = SnowflakeQueryHistoryFilter()
        filter.session = "abc"
        #expect(filter.problem == "A session is a number, as Query History lists it.")
        filter.session = ""
        filter.limit = 20_000
        #expect(filter.problem == "Show from 1 to 10,000 queries.")
    }

    @Test("Rows read back: status, times with their offsets, elapsed and queued milliseconds, bytes and rows")
    func records() throws {
        let result = Scripted.result(SnowflakeQueryHistory.columns, [
            Self.row(["QUERY_ID": "01b1", "QUERY_TEXT": "select *\n  from orders", "DATABASE_NAME": "SHOP", "SCHEMA_NAME": "PUBLIC", "QUERY_TYPE": "SELECT",
                      "SESSION_ID": "4711", "USER_NAME": "PUGGLE", "ROLE_NAME": "SYSADMIN", "WAREHOUSE_NAME": "COMPUTE_WH", "WAREHOUSE_SIZE": "X-Small",
                      "EXECUTION_STATUS": "SUCCESS", "START_TIME": "2026-12-06 09:30:00.5 -08:00", "END_TIME": "2026-12-06 09:30:02 -08:00",
                      "TOTAL_ELAPSED_TIME": "1500", "COMPILATION_TIME": "100", "EXECUTION_TIME": "1300", "QUEUED_PROVISIONING_TIME": "50",
                      "QUEUED_REPAIR_TIME": "0", "QUEUED_OVERLOAD_TIME": "25", "BYTES_SCANNED": "2048", "ROWS_PRODUCED": "3"]),
            Self.row(["QUERY_ID": "01b2", "QUERY_TEXT": "insert into t values (1)", "EXECUTION_STATUS": "failed_with_error", "ERROR_CODE": "100038",
                      "ERROR_MESSAGE": "Numeric value 'x' is not recognized", "START_TIME": "2026-12-06 17:31:00 +00:00"]),
            Self.row(["QUERY_ID": "01b3", "EXECUTION_STATUS": "RESUMING_WAREHOUSE", "START_TIME": "2026-12-06 17:32:00 +00:00", "TOTAL_ELAPSED_TIME": "0"]),
            Self.row(["QUERY_TEXT": "no id"]),
        ])
        let records = SnowflakeQueryHistory.records(from: result)
        #expect(records.map(\.queryID) == ["01b1", "01b2", "01b3"])
        let first = records[0]
        #expect(first.statusTitle == "Succeeded" && !first.isRunning && !first.hasFailed && first.oneLineText == "select * from orders")
        #expect(first.startTime == Date(timeIntervalSince1970: 1_796_578_200.5) && first.endTime == Date(timeIntervalSince1970: 1_796_578_202))
        #expect(first.elapsedSeconds() == 1.5 && first.queuedMs == 75 && first.bytesScanned == 2048 && first.rowsProduced == 3 && first.sessionID == "4711")
        #expect(records[1].status == "FAILED_WITH_ERROR" && records[1].statusTitle == "Failed" && records[1].hasFailed && records[1].errorCode == "100038")
        let waiting = records[2]
        #expect(waiting.isRunning && waiting.statusTitle == "Starting warehouse")
        #expect(waiting.elapsedSeconds(now: Date(timeIntervalSince1970: 1_796_578_320 + 12)) == 12)
        #expect(SnowflakeQueryHistory.date("2026-12-06") == Date(timeIntervalSince1970: 1_796_515_200) && SnowflakeQueryHistory.date("soon") == nil)
    }

    @Test("Running queries leave out the one reading them; SYSTEM$CANCEL_QUERY stops one and says what it did")
    func runningAndCancel() async throws {
        let sql = SnowflakeQueryHistory.runningSQL(database: "SHOP")
        #expect(sql == """
            SELECT \(SnowflakeQueryHistory.columns.joined(separator: ", "))
            FROM TABLE(SHOP.INFORMATION_SCHEMA.QUERY_HISTORY(RESULT_LIMIT => 10000))
            WHERE UPPER(EXECUTION_STATUS) IN ('RUNNING', 'QUEUED', 'BLOCKED', 'RESUMING_WAREHOUSE')
            ORDER BY START_TIME
            """)
        let cancel = SnowflakeQueryHistory.cancelSQL(queryID: "01b-long")
        #expect(cancel == "SELECT SYSTEM$CANCEL_QUERY('01b-long')")
        let session = SnowflakeCanned.session([
            sql: Scripted.resultSet(SnowflakeQueryHistory.columns, [
                Self.row(["QUERY_ID": "01b-long", "QUERY_TEXT": "call nightly()", "EXECUTION_STATUS": "RUNNING"]),
                Self.row(["QUERY_ID": "01b-self", "QUERY_TEXT": sql, "EXECUTION_STATUS": "RUNNING"]),
            ]),
            cancel: Scripted.resultSet(["SYSTEM$CANCEL_QUERY('01B-LONG')"], [["query [01b-long] terminated."]]),
        ])
        let running = try await SnowflakeQueryHistory.running(database: "SHOP", on: session)
        #expect(running.map(\.queryID) == ["01b-long"])
        #expect(try await SnowflakeQueryHistory.cancel(queryID: "01b-long", on: session) == "query [01b-long] terminated.")
        #expect(session.sentSQL == [sql, cancel])
    }
}

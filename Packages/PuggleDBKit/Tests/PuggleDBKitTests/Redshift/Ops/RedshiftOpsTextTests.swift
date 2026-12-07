import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift operations: viewer, rows and statement text")
struct RedshiftOpsTextTests {
    @Test("The viewer is the row PG_USER marks as the signed-in user, and names everyone else by number: catches another user's superuser flag taken as the viewer's")
    func viewer() {
        let result = Scripted.result(RedshiftOpsViewer.columns, [["1", "rdsdb", "t", "0"], ["100", "alice", "f", "1"], ["101", "Bob", "t", "0"]])
        let viewer = RedshiftOpsViewer.viewer(from: result)
        #expect(viewer.userID == 100 && viewer.userName == "alice" && !viewer.isSuperuser)
        #expect(viewer.userName(of: 101) == "Bob" && viewer.userName(of: 7) == "user 7" && viewer.userName(of: nil).isEmpty)
        #expect(viewer.userID(named: "bob") == 101 && viewer.userID(named: " Bob ") == 101 && viewer.userID(named: "carol") == nil)
        #expect(RedshiftOpsViewer.sql.contains("CURRENT_USER") && RedshiftOpsViewer.sql.contains("FROM pg_user"))
        #expect(RedshiftOpsViewer.isSystemUser(id: 1, name: "") && RedshiftOpsViewer.isSystemUser(id: nil, name: "rdsdb"))
        #expect(!RedshiftOpsViewer.isSystemUser(id: 100, name: "alice"))
    }

    @Test("A regular user's list is said to be possibly their own only until it shows another user's row; a superuser's never is: catches an empty list read as nothing running")
    func ownRows() {
        let alice = OpsScript.alice
        #expect(alice.seesOnlyOwnRows(userIDs: []))
        #expect(alice.seesOnlyOwnRows(userIDs: [100, nil, 100]))
        #expect(!alice.seesOnlyOwnRows(userIDs: [100, 101]))
        #expect(!alice.seesOnlyOwnRows(userIDs: [], userNames: ["alice", "bob"]))
        #expect(!OpsScript.superAlice.seesOnlyOwnRows(userIDs: []))
        #expect(RedshiftOpsViewer.ownRowsNote(.queries).contains("sys:monitor"))
        #expect(RedshiftOpsViewer.ownRowsNote(.transactions).contains("may show you only your own"))
    }

    @Test("Rows are read by name in any case, CHAR padding trimmed, numbers with fractions and flags in every spelling, and zero times as none")
    func rows() {
        let result = Scripted.result(["NAME", "count", "flag", "other", "start_epoch", "none"], [["dev   ", "12.0", "t", "yes", "1796635800.25", "0"]])
        let row = RedshiftOpsRows(result).all[0]
        #expect(row.name("name") == "dev" && row.int("count") == 12 && row.flag("flag") == true && row.flag("other") == true)
        #expect(row.date("start_epoch") == Date(timeIntervalSince1970: 1_796_635_800.25) && row.date("none") == nil && row.raw("missing") == nil)
    }

    @Test("Times are written as UTC timestamp literals that no DateStyle reads differently, with microseconds when there are any")
    func timestamps() {
        #expect(RedshiftOpsSQL.timestamp(OpsScript.now) == "'2026-12-07 09:30:00'::timestamp")
        #expect(RedshiftOpsSQL.timestamp(OpsScript.now.addingTimeInterval(0.25)) == "'2026-12-07 09:30:00.250000'::timestamp")
        #expect(RedshiftOpsSQL.timestamp(Date(timeIntervalSince1970: -0.5)) == "'1969-12-31 23:59:59.500000'::timestamp")
    }

    @Test("A missing column is told by its SQLSTATE or its words; a refusal by 42501 or its words")
    func errors() {
        let missing = RelationalStatementError(RelationalMessage(severity: .error, code: "42703", message: "column \"compile_time\" does not exist"))
        let worded = RelationalStatementError(RelationalMessage(severity: .error, code: "XX000", message: "column usage_limit does not exist in view"))
        let denied = RelationalStatementError(RelationalMessage(severity: .error, code: "42501", message: "permission denied for relation stv_locks"))
        #expect(RedshiftOpsSQL.isMissingColumn(missing) && RedshiftOpsSQL.isMissingColumn(worded) && !RedshiftOpsSQL.isMissingColumn(denied))
        #expect(RedshiftOpsSQL.isPermissionDenied(denied) && !RedshiftOpsSQL.isPermissionDenied(missing))
        #expect(RedshiftOpsSQL.sentence(denied) == "permission denied for relation stv_locks")
    }

    @Test("Text loses only the trailing blanks CHAR pads it with, not a last line break")
    func trimming() {
        #expect(RedshiftOpsQueryText.trimmingTrailingBlanks("select 1   ") == "select 1")
        #expect(RedshiftOpsQueryText.trimmingTrailingBlanks("select 1\n  ") == "select 1\n")
        #expect(RedshiftOpsQueryText.trimmingTrailingBlanks("    ").isEmpty)
    }

    @Test("The logs' \\n and \\\\ come back as a newline and a backslash, anything else after a backslash as it was: catches 'a\\\\nb' read as a line break")
    func escapes() {
        #expect(RedshiftOpsQueryText.decoded(#"select 1;\nselect 2"#) == "select 1;\nselect 2")
        #expect(RedshiftOpsQueryText.decoded(#"select 'a\\nb'"#) == #"select 'a\nb'"#)
        #expect(RedshiftOpsQueryText.decoded(#"select '\x' \"#) == #"select '\x' \"#)
        #expect(RedshiftOpsQueryText.decoded("plain") == "plain")
    }

    @Test("Pieces join in sequence order, a blank at the end of a full piece kept, the last piece's padding trimmed, and an escape split between pieces undone: catches two words glued together")
    func pieces() {
        let first = String(repeating: "x", count: 3_999) + " "
        let pieces = [(sequence: 2, text: "n" + "where y = 1" + String(repeating: " ", count: 20)), (sequence: 0, text: first), (sequence: 1, text: "from t\\")]
        #expect(RedshiftOpsQueryText.assembled(pieces) == first + "from t\nwhere y = 1")
        #expect(RedshiftOpsQueryText.assembled([]).isEmpty)
        #expect(RedshiftOpsQueryText.piecesSQL(queryID: 4711) == "SELECT sequence, text FROM sys_query_text WHERE query_id = 4711 ORDER BY sequence")
    }

    @Test("The whole text is read from SYS_QUERY_TEXT's pieces")
    func readsPieces() async throws {
        let session = OpsScript.session([
            "sys_query_text": Scripted.resultSet(["sequence", "text"], [["1", "from t   "], ["0", "select * "]]),
        ])
        #expect(try await RedshiftOpsQueryText.read(queryID: 9, on: session) == "select * from t")
        #expect(session.sentSQL == [RedshiftOpsQueryText.piecesSQL(queryID: 9)])
    }
}

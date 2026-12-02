import Foundation
import Testing
@testable import PuggleDBKit

/// What every administration area shares: quoting, literals in either backslash mode, reading rows, and changes that
/// show their statements, hide passwords, refuse before sending, and stop at the first statement the server refuses.
@Suite("MySQL administration changes", .timeLimit(.minutes(1)))
struct MySQLAdminChangeTests {
    // MARK: Writing SQL

    @Test("Names are quoted in backticks with backticks doubled: catches a table name that ends its quote early")
    func quoting() {
        #expect(MySQLAdmin.quote("order items") == "`order items`")
        #expect(MySQLAdmin.quote("a`b") == "`a``b`")
        #expect(MySQLAdmin.quote(RelationalObjectRef(database: "shop", schema: "", name: "orders")) == "`shop`.`orders`")
        #expect(MySQLAdmin.quote(database: "", name: "orders") == "`orders`")
    }

    @Test("Literals double quotes and, unless NO_BACKSLASH_ESCAPES is on, backslashes: catches a password with a backslash stored differently from what was typed")
    func literals() {
        #expect(MySQLAdmin.literal("O'Brien", server: MySQLAdminTest.mysql80) == "'O''Brien'")
        #expect(MySQLAdmin.literal("a\\b", server: MySQLAdminTest.mysql80) == "'a\\\\b'")
        #expect(MySQLAdmin.literal("a\\b", server: MySQLAdminTest.noBackslashEscapes) == "'a\\b'")
        #expect(MySQLAdmin.literal("nul\0", noBackslashEscapes: false) == "'nul\\0'")
        #expect(MySQLAdmin.noBackslashEscapes(MySQLAdminTest.noBackslashEscapes))
        #expect(!MySQLAdmin.noBackslashEscapes(MySQLAdminTest.mysql80))
    }

    @Test("Flags read Y, ON, 1, YES and true as on, and their opposites as off: catches mysql.user’s Y/N columns read as all off")
    func flags() {
        for text in ["Y", "on", "1", "YES", "true"] { #expect(MySQLAdmin.flag(text) == true) }
        for text in ["N", "OFF", "0", "no", "false"] { #expect(MySQLAdmin.flag(text) == false) }
        #expect(MySQLAdmin.flag("maybe") == nil)
        #expect(MySQLAdmin.flag(nil) == nil)
    }

    @Test("Rows read by column name in any case, unsigned 64-bit numbers exactly and times from seconds since 1970: catches a BIGINT UNSIGNED counter read as nil past Int64")
    func rowReading() {
        let result = Scripted.result(["Name", "big", "when", "empty"], [["x", "18446744073709551615", "1764590400.250000", nil]])
        let row = MySQLAdmin.Rows(result).all[0]
        #expect(row.text("name") == "x")
        #expect(row.uint64("big") == UInt64.max)
        #expect(row.int64("big") == nil)
        #expect(row.date("when") == Date(timeIntervalSince1970: 1_764_590_400.25))
        #expect(row.text("empty") == nil && row.string("empty") == "")
        #expect(row.dictionary == ["Name": "x", "big": "18446744073709551615", "when": "1764590400.250000"])
    }

    // MARK: Changes

    @Test("A change’s script ends each statement with a semicolon, and the redacted one hides its passwords: catches a password shown on screen")
    func scriptAndRedaction() {
        let change = MySQLAdminChange(statements: ["CREATE USER `a`@`%` IDENTIFIED BY 'Secret1!'", "GRANT SELECT ON *.* TO `a`@`%`"], secrets: ["'Secret1!'"])
        #expect(change.script == "CREATE USER `a`@`%` IDENTIFIED BY 'Secret1!';\nGRANT SELECT ON *.* TO `a`@`%`;")
        #expect(change.redactedScript == "CREATE USER `a`@`%` IDENTIFIED BY '••••••••';\nGRANT SELECT ON *.* TO `a`@`%`;")
        let combined = change.appending(MySQLAdminChange(statements: ["SET DEFAULT ROLE NONE TO `a`@`%`"], notes: ["n"], refusal: "no"))
        #expect(combined.statements.count == 3 && combined.notes == ["n"] && combined.refusal == "no" && combined.secrets == ["'Secret1!'"])
    }

    @Test("Applying runs each statement in order on one pooled connection with no database: catches account statements sent to the profile’s database")
    func applyRunsInOrder() async throws {
        let session = MySQLAdminTestSession { _, _ in MySQLAdminTest.ok }
        try await MySQLAdminChange(statements: ["A", "B"]).apply(session: session)
        #expect(session.sentSQL == ["A", "B"])
        #expect(session.calls.allSatisfy { $0.database == "" && !$0.isDedicated })
        #expect(session.connections.count == 1)
    }

    @Test("Applying stops at the refused statement and says how many ran before it: catches a half-applied change reported as nothing applied")
    func applyStops() async {
        let session = MySQLAdminTestSession { sql, _ in sql == "B" ? MySQLAdminTest.refused("Unknown table", number: 1051) : MySQLAdminTest.ok }
        do {
            try await MySQLAdminChange(statements: ["A", "B", "C"]).apply(session: session)
            Issue.record("The change should have failed.")
        } catch let error as MySQLAdminChangeError {
            #expect(error.failedStatement == 1 && error.statementCount == 3)
            #expect(error.errorDescription == "Unknown table The first of 3 steps was applied before it.")
            #expect(!error.isPrivilegeError)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(session.sentSQL == ["A", "B"])
    }

    @Test("A refused privilege (1227) is told with the change’s advice, and other errors with their own advice: catches Aurora’s raw “Access denied” shown for SET GLOBAL")
    func applyAdvice() async {
        let session = MySQLAdminTestSession(replies: [("X", MySQLAdminTest.setGlobalRefusal), ("Y", MySQLAdminTest.refused("read only", number: 1238))])
        do {
            try await MySQLAdminChange(statements: ["X"], privilegeAdvice: "Use the parameter group.").apply(session: session)
            Issue.record("The change should have failed.")
        } catch let error as MySQLAdminChangeError {
            #expect(error.isPrivilegeError && error.errorDescription == "Use the parameter group.")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        do {
            try await MySQLAdminChange(statements: ["Y"], errorAdvice: [1238: "Restart to change it."]).apply(session: session)
            Issue.record("The change should have failed.")
        } catch let error as MySQLAdminChangeError {
            #expect(error.errorDescription == "Restart to change it.")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("A change with a refusal, or on a read-only connection, sends nothing: catches SET GLOBAL sent to Aurora only to fail")
    func applyRefusesFirst() async {
        let session = MySQLAdminTestSession { _, _ in MySQLAdminTest.ok }
        await #expect(throws: DatabaseError.configuration(message: "Not here.")) {
            try await MySQLAdminChange(statements: ["X"], refusal: "Not here.").apply(session: session)
        }
        let readOnly = MySQLAdminTestSession(isReadOnly: true) { _, _ in MySQLAdminTest.ok }
        await #expect(throws: DatabaseError.readOnly) {
            try await MySQLAdminChange(statements: ["X"]).apply(session: readOnly)
        }
        #expect(session.sentSQL.isEmpty && readOnly.sentSQL.isEmpty)
    }

    @Test("Reads turn a missing privilege into the sentence given, and pass other errors on: catches a refusal reported as “SELECT command denied” instead of naming what’s needed")
    func readRefusals() async throws {
        let session = MySQLAdminTestSession(replies: [("mysql.user", MySQLAdminTest.refused("SELECT command denied", number: 1142, sqlState: "42000")),
                                                      ("missing", MySQLAdminTest.refused("Table doesn't exist", number: 1146, sqlState: "42S02"))])
        await #expect(throws: DatabaseError.configuration(message: "Reading accounts needs SELECT on the mysql system schema, which this account doesn’t have.")) {
            _ = try await MySQLAccounts.accounts(session: session)
        }
        do {
            _ = try await MySQLAdmin.rows("SELECT * FROM missing", session: session, refusal: "x")
            Issue.record("The read should have failed.")
        } catch {
            #expect(MySQLAdmin.number(of: error) == 1146)
        }
    }

    @Test("A CALL’s rows are read from its result set, not the count after it: catches mysql.rds_show_configuration read as empty")
    func callResultSets() async throws {
        let session = MySQLAdminTestSession(server: MySQLAdminTest.aurora3) { sql, _ in
            MySQLAdminTest.rows(["name", "value", "description"], [["binlog retention hours", "24", "hours"]]) + [Scripted.affected(0)]
        }
        let settings = try await MySQLReplication.auroraConfiguration(session: session)
        #expect(settings == [AuroraConfigurationSetting(name: "binlog retention hours", value: "24", summary: "hours")])
        #expect(MySQLReplication.binlogRetentionHours(in: settings) == 24)
    }
}

import Foundation
import Testing
@testable import PuggleDBKit

/// What the server administration shares: quoting, server times, reading rows by name, and applying a change.
@Suite("SQL Server administration basics", .timeLimit(.minutes(1)))
struct SQLServerServerAdminTests {
    @Test("Names are bracketed with ] doubled and text is N'…' with ' doubled: catches a login named with a bracket breaking out of its statement")
    func quoting() {
        #expect(SQLServerServerAdmin.quote("Order Details") == "[Order Details]")
        #expect(SQLServerServerAdmin.quote("a]b") == "[a]]b]")
        #expect(SQLServerServerAdmin.quote(schema: "dbo", name: "t") == "[dbo].[t]" && SQLServerServerAdmin.quote(schema: "", name: "t") == "[t]")
        #expect(SQLServerServerAdmin.literal("O'Brien") == "N'O''Brien'" && SQLServerServerAdmin.literal(nil as String?) == "NULL")
        #expect(SQLServerServerAdmin.decimal(30) == "30" && SQLServerServerAdmin.decimal(12.5) == "12.5" && SQLServerServerAdmin.decimal(.nan) == "0")
    }

    @Test("Server times read in every form SQL Server writes them, offsets included, and nothing else does: catches a login time off by the server’s time zone",
          arguments: [("2026-11-29T13:45:12.123", 1_795_959_912.123), ("2026-11-29 13:45:12.1234567", 1_795_959_912.1234567),
                      ("2026-11-29T13:45:12", 1_795_959_912.0), ("2026-11-29T14:45:12.000+01:00", 1_795_959_912.0),
                      ("2026-11-29 08:45:12 -05:00", 1_795_959_912.0), ("2026-11-29T13:45:12Z", 1_795_959_912.0), ("2026-11-29", 1_795_910_400.0),
                      ("1900-01-01T00:00:00.000", -2_208_988_800.0)])
    func serverTimes(_ text: String, _ seconds: Double) throws {
        let date = try #require(SQLServerServerAdmin.date(text))
        #expect(abs(date.timeIntervalSince1970 - seconds) < 0.000_01)
    }

    @Test("Malformed times read as nil, and local times move by the offset given: catches garbage parsed as a date")
    func malformedTimes() {
        for text in ["", "yesterday", "2026-13-01", "2026-11-29T25:00:00", "2026-11-29T13:45:12+0100x", "2026/11/29"] {
            #expect(SQLServerServerAdmin.date(text) == nil, "\(text)")
        }
        #expect(SQLServerServerAdmin.date("2026-11-29T14:45:12", offsetSeconds: 3_600) == SQLServerServerAdmin.date("2026-11-29T13:45:12"))
        let date = ServerAdminTest.utc("2026-11-29T13:45:12.123")
        #expect(SQLServerServerAdmin.isoText(date) == "2026-11-29T13:45:12.123")
        #expect(SQLServerServerAdmin.utcLiteral(date) == "CONVERT(datetime2, '2026-11-29T13:45:12.123', 126)")
    }

    @Test("Rows read by name without regard to case, flags from 1, 0, true or false, and hex in one form: catches a flag read as false because the codec wrote “True”")
    func rowReading() throws {
        let result = Scripted.result(["Name", "is_on", "count", "ratio", "handle"], [["shop", "True", "12", "1.5E+2", "0x0a1b"], ["x", "0", nil, "oops", "zz"]])
        let rows = SQLServerServerAdmin.Rows(result).all
        #expect(rows[0].text("name") == "shop" && rows[0].flag("is_on") && rows[0].int("count") == 12 && rows[0].double("ratio") == 150)
        #expect(SQLServerServerAdmin.hex(rows[0].text("handle")) == "0x0A1B" && SQLServerServerAdmin.hex(rows[1].text("handle")) == nil)
        #expect(!rows[1].flag("is_on") && rows[1].int("count") == nil && rows[1].double("ratio") == nil && rows[1].optionalFlag("missing") == nil)
        #expect(throws: DatabaseError.self) { try rows[1].required("count") }
    }

    @Test("A change runs its batches in order and stops at the first the server refuses, saying what was applied: catches half a change applied silently")
    func applyingChanges() async throws {
        let change = SQLServerAdminChange(batches: ["CREATE LOGIN [a] WITH PASSWORD = N'x'", "ALTER SERVER ROLE [sysadmin] ADD MEMBER [a]", "ALTER LOGIN [a] DISABLE"],
                                          database: "master", notes: ["Note."])
        #expect(change.script == "CREATE LOGIN [a] WITH PASSWORD = N'x'\nGO\nALTER SERVER ROLE [sysadmin] ADD MEMBER [a]\nGO\nALTER LOGIN [a] DISABLE")
        let session = ServerAdminSession(replies: [
            ("CREATE LOGIN", [.message(Scripted.info("Login made."))]),
            ("ALTER SERVER ROLE", ServerAdminTest.error("Cannot alter the role 'sysadmin', because it does not exist or you do not have permission.", number: 15151)),
            ("ALTER LOGIN", []),
        ])
        do {
            try await change.apply(session: session)
            Issue.record("A refused change went through.")
        } catch let error as SQLServerAdminChangeError {
            #expect(error.failedBatch == 1 && error.batchCount == 3)
            #expect(error.errorDescription?.hasSuffix("The first of 3 steps was applied before it.") == true)
        }
        #expect(session.sentSQL.count == 2 && session.calls.allSatisfy { $0.database == "master" })

        let fine = ServerAdminSession(replies: [("CREATE LOGIN", [.message(Scripted.info("Login made."))]), ("ALTER", [])])
        let messages = try await change.apply(session: fine)
        #expect(messages.map(\.message) == ["Login made."] && fine.sentSQL.count == 3)

        let readOnly = ServerAdminSession(isReadOnly: true, replies: [])
        await #expect(throws: DatabaseError.self) { try await change.apply(session: readOnly) }
        #expect(readOnly.calls.isEmpty)
        #expect(try await SQLServerAdminChange().apply(session: fine).isEmpty)
    }

    @Test("A change that’s stopped sends nothing after the step it stopped at, and isn’t reported as applied: catches the rest counted as made though nothing was sent")
    func applyIsStopped() async {
        let session = ServerAdminSession { sql, _ in
            // Stopped just as the answer arrives.
            if sql == "B" { withUnsafeCurrentTask { $0?.cancel() } }
            return []
        }
        let applying = Task { try await SQLServerAdminChange(batches: ["A", "B", "C"]).apply(session: session) }
        await #expect(throws: CancellationError.self) { try await applying.value }
        #expect(session.sentSQL == ["A", "B"])
    }

    @Test("A change refused at its first or later step says so in words: catches “the first 0 of 1 steps”")
    func changeErrorWording() {
        let message = Scripted.error("No.")
        #expect(SQLServerAdminChangeError(serverMessage: message, failedBatch: 0, batchCount: 1).errorDescription == "No.")
        #expect(SQLServerAdminChangeError(serverMessage: message, failedBatch: 0, batchCount: 2).errorDescription
            == "No. Nothing was applied: it was the first of 2 steps.")
        #expect(SQLServerAdminChangeError(serverMessage: message, failedBatch: 2, batchCount: 4).errorDescription == "No. The first 2 of 4 steps were applied before it.")
        let joined = SQLServerAdminChange(batches: ["A"], database: "master", notes: ["x"]).appending(SQLServerAdminChange(batches: ["B"], notes: ["x", "y"]))
        #expect(joined.batches == ["A", "B"] && joined.notes == ["x", "y"] && joined.database == "master")
    }
}

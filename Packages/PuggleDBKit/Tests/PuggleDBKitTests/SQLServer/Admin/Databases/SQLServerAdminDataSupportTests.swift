import Foundation
import Testing
@testable import PuggleDBKit

/// What the server tools share: reading the server’s local times and SQL Server Agent’s numbers, LSNs, T-SQL quoting,
/// rows by name, and the server’s refusals as sentences.
@Suite("SQL Server tools support", .timeLimit(.minutes(1)))
struct SQLServerAdminDataSupportTests {
    @Test("Local times read in every form the server writes, at the server’s offset: catches backups shown an hour or a day off",
          arguments: [("2026-11-29T09:45:00", "2026-11-29T14:45:00Z"), ("2026-11-29T09:45:00.123", "2026-11-29T14:45:00.123Z"),
                      ("2026-11-29 09:45:00.1230000", "2026-11-29T14:45:00.123Z"), ("2026-11-29", "2026-11-29T05:00:00Z"),
                      ("2026-11-29 09:45:00.000 -05:00", "2026-11-29T14:45:00Z"), ("1999-12-31T23:59:59", "2000-01-01T04:59:59Z")])
    func localTimes(_ text: String, _ expected: String) throws {
        let date = try #require(AdminDataTime.date(local: text, offsetSeconds: -18_000))
        #expect(abs(date.timeIntervalSince(AdminDataTest.utc(expected))) < 0.0005)
    }

    @Test("Text that isn’t a time reads as nothing: catches a garbage date taken as 1970")
    func badTimes() {
        for text in ["", "yesterday", "2026-13-01", "2026-11-29X09:45:00", "2026-11-29T25:00:00", "29/11/2026"] {
            #expect(AdminDataTime.date(local: text, offsetSeconds: 0) == nil, "\(text)")
        }
    }

    @Test("A date goes back to the same local text it came from, milliseconds only when it has them: catches a STOPAT an offset away from the time chosen")
    func localTextRoundTrip() {
        let clock = AdminDataTest.newYorkClock
        for text in ["2026-11-29T09:45:00", "2026-03-08T02:30:00.250", "2026-01-01T00:00:00", "2024-02-29T23:59:59.999"] {
            #expect(clock.serverTime(clock.date(fromServerTime: text)!) == text)
        }
        #expect(AdminDataSQL.utcLiteral(AdminDataTest.utc("2026-11-29T14:45:00Z")) == "CONVERT(datetimeoffset(3), N'2026-11-29 14:45:00.000 +00:00')")
        #expect(clock.offsetText == "UTC−05:00" && AdminDataTest.utcClock.offsetText == "UTC")
        #expect(SQLServerServerClock(now: Date(), utcOffsetSeconds: 19_800).offsetText == "UTC+05:30")
        let parts = clock.parts(of: AdminDataTest.utc("2026-11-29T04:05:06Z"))
        #expect(parts == (2026, 11, 28, 23, 5, 6))
    }

    @Test("SQL Server Agent’s dates, times and durations decode, hours past 99 included: catches a 102-hour job shown as 2 hours")
    func agentNumbers() {
        #expect(AdminDataTime.agentDuration(1_023_000) == 102 * 3600 + 30 * 60)
        #expect(AdminDataTime.agentDuration(130) == 90 && AdminDataTime.agentDuration(0) == 0)
        #expect(AdminDataTime.agentDate(20_261_129, 20_000, offsetSeconds: 0) == AdminDataTest.utc("2026-11-29T02:00:00Z"))
        #expect(AdminDataTime.agentDate(0, 0, offsetSeconds: 0) == nil && AdminDataTime.agentDate(nil, nil, offsetSeconds: 0) == nil)
    }

    @Test("Civil dates and day counts agree across centuries and leap days: catches a calendar slip in the hand-written arithmetic")
    func civilDates() {
        for days in stride(from: -800_000, through: 800_000, by: 997) {
            let (y, m, d) = AdminDataTime.civil(fromDays: days)
            #expect(AdminDataTime.daysFromCivil(y, m, d) == days)
        }
        #expect(AdminDataTime.daysFromCivil(1970, 1, 1) == 0 && AdminDataTime.daysFromCivil(2000, 3, 1) == 11_017)
    }

    @Test("LSNs compare by value however long, and only decimal text is one: catches a log chain ordered as text, 9 after 10")
    func lsns() throws {
        let small = try #require(SQLServerLSN("9000000001200001"))
        let big = try #require(SQLServerLSN("42000000032800001"))
        let huge = try #require(SQLServerLSN("1234567890123456789012345"))
        #expect(small < big && big < huge && !(huge < big))
        #expect(SQLServerLSN("0042000000032800001.0") == big && SQLServerLSN("000")?.digits == "0")
        #expect(SQLServerLSN("") == nil && SQLServerLSN("12a") == nil && SQLServerLSN("1.5") == nil && SQLServerLSN("-3") == nil)
        #expect(try JSONDecoder().decode(SQLServerLSN.self, from: JSONEncoder().encode(huge)) == huge)
    }

    @Test("Names and text are quoted as T-SQL needs, and procedure calls name every argument: catches injection through a database name")
    func quoting() {
        #expect(AdminDataSQL.name("we]ird") == "[we]]ird]" && AdminDataSQL.literal("it's") == "N'it''s'" && AdminDataSQL.literal(nil as String?) == "NULL")
        #expect(AdminDataSQL.exec("msdb.dbo.sp_start_job", [("job_name", .text("Nightly")), ("step_name", .text(nil)), ("enabled", .flag(true)), ("n", .number(3))])
            == "EXEC msdb.dbo.sp_start_job @job_name = N'Nightly', @step_name = NULL, @enabled = 1, @n = 3;")
        #expect(AdminDataSQL.exec("msdb.dbo.sp_cycle_agent_errorlog", []) == "EXEC msdb.dbo.sp_cycle_agent_errorlog;")
    }

    @Test("Rows read by name without regard to case, with bits, decimals and GUIDs in every form: catches a column missed for its case")
    func rows() throws {
        let result = Scripted.result(["Position", "is_copy_only", "Flag", "size", "Guid"], [["2", "true", "0", "12.000", "{6b74a3c6-9945-42b2-9f3a-f045cf081ab8}"]])
        let row = try #require(AdminDataRows(result).all.first)
        #expect(row.int("position") == 2 && row.flag("IS_COPY_ONLY") && !row.flag("flag") && row.int64("size") == 12)
        #expect(row.uuid("guid") == AdminDataTest.family && row.text("missing") == nil && row.flag("missing", otherwise: true))
    }

    @Test("A permission refusal says what the login needs, and a missing object or unsupported statement says so: catches a raw error number shown")
    func refusals() {
        let denied = AdminDataFailure.sentence(for: Scripted.error("The SELECT permission was denied on the object 'sysjobs'.", number: 229),
                                               action: "read SQL Server Agent’s jobs", permission: "a sysadmin")
        #expect(denied.kind == .notPermitted && denied.message.hasPrefix("Your login isn’t allowed to read SQL Server Agent’s jobs. It needs to be a sysadmin."))
        #expect(AdminDataFailure.sentence(for: Scripted.error("Reference to database and/or server name is not supported.", number: 40515), action: "x").kind == .unavailable)
        #expect(AdminDataFailure.sentence(for: Scripted.error("Could not find stored procedure.", number: 2812), action: "x").kind == .notFound)
        let reason = AdminDataFailure.reason(of: [Scripted.error("Cannot open backup device '/x'. Operating system error 2.", number: 3201),
                                                  Scripted.error("BACKUP DATABASE is terminating abnormally.", number: 3013)])
        #expect(reason == "Cannot open backup device '/x'. Operating system error 2.")
    }

    @Test("The server’s clock reads its local time and offset, with the zone’s name only where the server has it: catches CURRENT_TIMEZONE sent to SQL Server 2017")
    func clockReading() async throws {
        let session = AdminDataTest.session()
        let clock = try await SQLServerServerClock.read(session: session)
        #expect(clock.now == AdminDataTest.utc("2026-11-29T14:45:00Z") && clock.utcOffsetSeconds == -18_000 && clock.timeZoneName?.contains("Eastern") == true)
        #expect(session.sentSQL[0].contains("CURRENT_TIMEZONE()"))
        let old = AdminDataTest.session(server: AdminDataTest.sql2017)
        _ = try await SQLServerServerClock.read(session: old)
        #expect(!old.sentSQL[0].contains("CURRENT_TIMEZONE()"))
        let azure = AdminDataTest.session(server: AdminDataTest.azure)
        _ = try await SQLServerServerClock.read(session: azure)
        #expect(azure.calls[0].database == "shop")
    }

    @Test("Numbers and lists read the way the sentences need them: catches “1 backups”")
    func text() {
        #expect(AdminDataText.number(1_234_567) == "1,234,567" && AdminDataText.number(-12) == "-12" && AdminDataText.count(1, "backup") == "1 backup")
        #expect(AdminDataText.count(3, "backup") == "3 backups" && AdminDataText.decimal(19.30) == "19.3" && AdminDataText.decimal(2.0) == "2")
        #expect(AdminDataText.list(["a", "b", "c"]) == "a, b and c" && AdminDataText.list(["a"]) == "a" && AdminDataText.list([]) == "")
    }
}

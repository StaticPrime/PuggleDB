import Foundation
import Testing
@testable import PuggleDBKit

private typealias Server = SnowflakeScriptedServer

@Suite("Snowflake results that make no sense, scripted", .serialized, .timeLimit(.minutes(1)))
struct SnowflakeResultIntegrityTests {
    private static let utc = TimeZone(identifier: "UTC")!

    @Test("A part of the result with fewer rows than Snowflake said ends the run with a sentence")
    func shortChunk() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let base = server.baseURL
        server.on(Server.queryPath) { _ in
            Server.rows([Server.column("N", "fixed", precision: 38, scale: 0)], [["1"]], extra: [
                "total": 4, "chunks": [["url": base + "/chunks/1", "rowCount": 3, "uncompressedSize": 11]], "chunkHeaders": ["x-test": "1"],
            ])
        }
        server.on("/chunks/1") { _ in TestHTTPServer.Response(status: 200, body: Data(#"["2"],["3"]"#.utf8)) }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")
        let error = await #expect(throws: SnowflakeError.self) {
            for try await _ in connection.run("SELECT N FROM T") {}
        }
        #expect(error?.serverMessage.message == "Part 1 of the result had 2 rows where Snowflake said 3. Run the statement again.")
        await connection.close()
        await session.disconnect()
    }

    @Test("Absurd numbers for dates, times and offsets come back as their text instead of stopping PuggleDB")
    func absurdValues() {
        func value(_ text: String, _ type: String) -> String {
            SnowflakeWireValues.canonical(text, type: SnowflakeRowType(name: "V", type: type), timeZone: Self.utc)
        }
        #expect(value("9223372036854775807", "date") == "9223372036854775807")
        #expect(value("-9223372036854775808", "date") == "-9223372036854775808")
        #expect(value("9223372036854775807.000000000", "timestamp_ntz") == "9223372036854775807")
        #expect(value("9223372036854775807.000000000", "timestamp_ltz") == "9223372036854775807.000000000")
        #expect(value("-9223372036854775807.5", "timestamp_ltz") == "-9223372036854775807.5")
        #expect(value("1704164645.000000000 -9223372036854775808", "timestamp_tz") == "1704164645.000000000 -9223372036854775808")
        #expect(value("9223372036854775807.000000000 1440", "timestamp_tz") == "9223372036854775807.000000000 1440")
        #expect(value("1704164645.000000000 1770", "timestamp_tz") == "2024-01-02 08:34:05 +05:30")
        #expect(value("19724", "date") == "2024-01-02")
        #expect(SnowflakeWireValues.offset(minutes: Int.min).hasPrefix("-"))
        _ = SnowflakeWireValues.civil(fromDays: .max)
        _ = SnowflakeWireValues.civil(fromDays: .min)
        #expect(SnowflakeWireValues.parseDate("99999999999-01-01") == nil)
        #expect(SnowflakeWireValues.parseDate("2024-02-29") == 19_782)
    }

    @Test("DECFLOAT, INTERVAL and IPADDRESS columns have their names and categories")
    func newerTypes() {
        let decfloat = SnowflakeRowType(name: "D", type: "decfloat")
        #expect(SnowflakeWireValues.typeName(decfloat) == "DECFLOAT")
        #expect(SnowflakeWireValues.category(decfloat) == .decimal)
        let yearMonth = SnowflakeRowType(name: "I", type: "interval_year_month")
        #expect(SnowflakeWireValues.typeName(yearMonth) == "INTERVAL YEAR TO MONTH")
        #expect(SnowflakeWireValues.category(yearMonth) == .interval)
        #expect(SnowflakeWireValues.category(SnowflakeRowType(name: "I", type: "interval_day_time")) == .interval)
        #expect(SnowflakeWireValues.category(SnowflakeRowType(name: "A", type: "ipaddress")) == .network)
        #expect(SnowflakeColumnTypes.category(of: "DECFLOAT") == .decimal)
        #expect(SnowflakeColumnTypes.category(of: "interval day to second") == .interval)
        #expect(SnowflakeColumnTypes.normalized("interval  day to second") == "INTERVAL DAY TO SECOND")
        #expect(SnowflakeColumnTypes.category(of: "IPADDRESS") == .network)
        #expect(SnowflakeColumnTypes.normalized("decfloat") == "DECFLOAT")
    }
}

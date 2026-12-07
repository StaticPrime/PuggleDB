import Foundation
import Testing
@testable import PuggleDBKit

private typealias Server = SnowflakeScriptedServer

@Suite("Snowflake database list, scripted", .serialized, .timeLimit(.minutes(1)))
struct SnowflakeDatabaseListTests {
    @Test("Databases are read a page of 10,000 at a time from the last name, and shared, app and account databases are system ones")
    func pagedDatabases() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let firstPage: [[String?]] = (0..<10_000).map { ["DB\(String(format: "%05d", $0))", "STANDARD", "", "SYSADMIN"] }
        let secondPage: [[String?]] = [
            ["DB09999", "STANDARD", "", "SYSADMIN"],
            ["SAMPLE_DATA", "IMPORTED DATABASE", "SFC.SAMPLES", ""],
            ["SNOWFLAKE", "APPLICATION", "", ""],
            ["SUPPORT_APP", "APPLICATION", "", "ACCOUNTADMIN"],
            ["ZOO", "STANDARD", nil, "SYSADMIN"],
        ]
        server.on(Server.queryPath) { request in
            let columns = ["name", "kind", "origin", "owner"].map { Server.column($0, "text") }
            return switch Server.json(request)["sqlText"] as? String {
            case "SHOW DATABASES LIMIT 10000": Server.rows(columns, firstPage, type: 0x4000)
            case "SHOW DATABASES LIMIT 10000 FROM 'DB09999'": Server.rows(columns, secondPage, type: 0x4000)
            default: Server.failure("002003", "SQL compilation error: unexpected statement.")
            }
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "secret"))
        let databases = try await session.databases()
        await session.disconnect()
        #expect(server.statements == ["SHOW DATABASES LIMIT 10000", "SHOW DATABASES LIMIT 10000 FROM 'DB09999'"])
        #expect(databases.count == 10_004)
        #expect(databases.filter(\.isSystem).map(\.name) == ["SAMPLE_DATA", "SNOWFLAKE", "SUPPORT_APP"])
        #expect(databases.first { $0.name == "ZOO" }?.owner == "SYSADMIN")
        #expect(databases.first { $0.name == "SAMPLE_DATA" }?.state == "IMPORTED DATABASE")
    }
}

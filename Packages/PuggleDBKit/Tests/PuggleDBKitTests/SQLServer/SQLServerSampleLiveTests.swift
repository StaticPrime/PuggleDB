import Foundation
import Testing
@testable import PuggleDBKit

/// The pug shop sample loaded the way the README says: `Tools/sqlserver-sample.sql` run on master through the script
/// runner that Run SQL File uses, a batch at each GO. The script makes pugshop and analytics again each time it runs, so
/// it leaves them as the live servers start with them.
@Suite("Live: SQL Server sample", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerSampleLiveTests {
    /// The repository’s `Tools/sqlserver-sample.sql`, found from this file’s place in the repository.
    static var sampleFile: URL {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { folder.deleteLastPathComponent() }
        return folder.appendingPathComponent("Tools/sqlserver-sample.sql")
    }

    @Test("The sample script runs on master through the script runner, GO batches and all, and makes pugshop and analytics with their rows: catches a sample the README’s way of loading can’t load")
    func sampleLoads() async throws {
        let file = Self.sampleFile
        #expect(FileManager.default.fileExists(atPath: file.path), "\(file.path)")
        for server in [SQLServerLive.Server.sql2022, .sql2025] where SQLServerLive.isAvailable(server) {
            let session = try await SQLServerLive.session(for: server, database: "master")
            var report = TransferReport()
            // Other suites make and drop databases at the same time, so a batch can be a deadlock’s victim; the script is
            // written to run again from the start.
            for attempt in 1...3 {
                let results = LockedValue<[RelationalScriptRunner.BatchResult]>([])
                report = try await RelationalScriptRunner(script: .file(file), database: "master").run(session: session) { result in
                    results.set(results.value + [result])
                }
                let deadlocked = results.value.contains { $0.messages.contains { $0.number == 1205 } }
                guard report.failed > 0, deadlocked, attempt < 3 else { break }
            }
            #expect(report.failed == 0 && report.issues.isEmpty, "\(server): \(report.issues)")
            let counts = try await session.query("""
                SELECT (SELECT COUNT(*) FROM pugshop.dbo.Customers) AS customers, (SELECT COUNT(*) FROM pugshop.dbo.Orders) AS orders,
                       DB_ID(N'analytics') AS analytics
                """, in: "master")
            let row = try #require(counts.rows.first, "\(server)")
            #expect(row[0] == "5" && row[1] == "5" && row[2] != nil, "\(server): \(row)")
            await session.disconnect()
        }
    }
}

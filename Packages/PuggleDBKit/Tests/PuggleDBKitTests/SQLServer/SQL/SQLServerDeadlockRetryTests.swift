import Foundation
import Testing
@testable import PuggleDBKit

/// Batches the server chose as a deadlock’s victim, run again when that can’t do anything twice: reads, single
/// statements, an administration change’s steps, and backup and restore steps.
@Suite("SQL Server deadlock retries", .timeLimit(.minutes(1)))
struct SQLServerDeadlockRetryTests {
    static let victim = Scripted.error("Transaction (Process ID 102) was deadlocked on lock resources with another process and has been chosen as the deadlock victim. Rerun the transaction.",
                                       number: 1205, level: 13)

    /// Counts the runs of each batch, for responders that fail a batch’s first runs.
    final class Runs: @unchecked Sendable {
        // Unchecked: `counts` is only touched under `lock`.
        private let lock = NSLock()
        private var counts: [String: Int] = [:]

        /// Counts a run of `sql` and returns which run it is, from 1.
        func next(_ sql: String) -> Int {
            lock.withLock {
                counts[sql, default: 0] += 1
                return counts[sql] ?? 0
            }
        }

        func count(_ sql: String) -> Int { lock.withLock { counts[sql] ?? 0 } }
    }

    @Test("Reads and single statements may run again after a deadlock; procedure calls, transactions and several changes may not: catches a batch whose first half would run twice")
    func whatRepeats() {
        for sql in ["SELECT name FROM sys.databases", "SELECT 1; SELECT 2;", "CREATE DATABASE [puggledb_t_x]", "ALTER DATABASE [shop] ADD FILEGROUP [ARCHIVE];",
                    "BACKUP DATABASE [shop] TO DISK = N'/tmp/shop.bak' WITH INIT;", "UPDATE dbo.t SET a = 1 WHERE id = 2", "WITH c AS (SELECT 1 AS a) INSERT dbo.t SELECT a FROM c",
                    "EXEC sp_who", "RESTORE VERIFYONLY FROM DISK = N'/tmp/shop.bak'"] {
            #expect(SQLServerDeadlockRetry.canRepeat(sql), "\(sql)")
        }
        for sql in ["EXEC dbo.usp_place 1", "INSERT dbo.t VALUES (1); INSERT dbo.t VALUES (2);", "BEGIN TRANSACTION; UPDATE dbo.t SET a = 1;", "UPDATE dbo.t SET a = 1; COMMIT",
                    "IF DB_ID(N'x') IS NOT NULL BEGIN ALTER DATABASE [x] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [x]; END", "dbo.usp_place 1"] {
            #expect(!SQLServerDeadlockRetry.canRepeat(sql), "\(sql)")
        }
        #expect(SQLServerDeadlockRetry.isVictim(RelationalStatementError(Self.victim)) && !SQLServerDeadlockRetry.isVictim(CancellationError()))
    }

    @Test("A deadlock victim runs again until it succeeds, and a batch that can’t repeat throws at once: catches a read failing on a busy server, or a write run twice")
    func retrying() async throws {
        let runs = Runs()
        let read = try await SQLServerDeadlockRetry.retrying("SELECT 1") { () -> Int in
            if runs.next("read") < 3 { throw RelationalStatementError(Self.victim) }
            return 42
        }
        #expect(read == 42 && runs.count("read") == 3)
        await #expect(throws: RelationalStatementError.self) {
            _ = try await SQLServerDeadlockRetry.retrying("INSERT dbo.t VALUES (1); INSERT dbo.t VALUES (2);") { () -> Int in
                _ = runs.next("write")
                throw RelationalStatementError(Self.victim)
            }
        }
        #expect(runs.count("write") == 1)
        await #expect(throws: RelationalStatementError.self) {
            _ = try await SQLServerDeadlockRetry.retrying("SELECT 1") { () -> Int in
                _ = runs.next("always")
                throw RelationalStatementError(Self.victim)
            }
        }
        #expect(runs.count("always") == SQLServerDeadlockRetry.attempts)
    }

    @Test("A change’s step chosen as a deadlock’s victim runs again on its connection, and its messages are the successful run’s: catches a filegroup left unmade on a busy server")
    func changes() async throws {
        let runs = Runs()
        let session = ServerAdminSession { sql, _ in
            if sql.hasPrefix("ALTER DATABASE"), runs.next(sql) == 1 { return [.message(Self.victim), .message(Scripted.error("ALTER DATABASE statement failed.", number: 5069))] }
            if sql.hasPrefix("INSERT"), runs.next(sql) == 1 { return [.message(Self.victim)] }
            return [.message(Scripted.info("done"))]
        }
        let change = SQLServerAdminChange(batches: ["ALTER DATABASE [shop] ADD FILEGROUP [ARCHIVE];", "SELECT 1;"], database: "shop")
        let messages = try await change.apply(session: session)
        #expect(messages.map(\.message) == ["done", "done"] && session.sentSQL.filter { $0.hasPrefix("ALTER DATABASE") }.count == 2)
        let twoWrites = SQLServerAdminChange(batches: ["INSERT dbo.t VALUES (1);\nINSERT dbo.t VALUES (2);"], database: "shop")
        await #expect(throws: SQLServerAdminChangeError.self) { try await twoWrites.apply(session: session) }
        #expect(runs.count("INSERT dbo.t VALUES (1);\nINSERT dbo.t VALUES (2);") == 1)
    }

    @Test("A restore step chosen as a deadlock’s victim runs again and the restore goes on: catches a restore stopped by another database being made")
    func restoreSteps() async throws {
        let runs = Runs()
        let connection = ScriptedRelationalConnection(database: "master") { sql, _, _ in
            guard sql.contains("RESTORE DATABASE"), runs.next(sql) == 1 else { return [.message(Scripted.info("100 percent processed.", number: 3211))] }
            return [.message(Self.victim), .message(Scripted.error("RESTORE DATABASE is terminating abnormally.", number: 3013))]
        }
        let restore = "IF DATABASEPROPERTYEX(N'shop', 'Status') = N'ONLINE'\n    ALTER DATABASE [shop] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;\nRESTORE DATABASE [shop] FROM DISK = N'/tmp/shop.bak';"
        var seen: [RelationalMessage] = []
        let errors = try await AdminDataRunning.run(restore, on: connection, repeatable: true) { seen.append($0) }
        #expect(errors.isEmpty && runs.count(restore) == 2 && seen.map(\.number) == [3211])
        let refused = try await AdminDataRunning.run("RESTORE DATABASE [x] FROM DISK = N'/tmp/x.bak'; SELECT 1;", on: connection) { _ in }
        #expect(refused.map(\.number) == [1205, 3013])
    }
}

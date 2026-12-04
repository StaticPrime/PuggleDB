import Foundation
import Testing
@testable import PuggleDBKit

/// Reads whose task is stopped (Stop, a closed tab, a page left) while the server answers: a run then ends without an
/// error, so each read checks once its stream ends, and throws rather than handing on what it has as the whole answer.
@Suite("SQL Server reads that are stopped", .timeLimit(.minutes(1)))
struct SQLServerStoppedReadsTests {
    @Test("A rollback’s progress read in a task that’s stopped throws: catches a stopped check read as nothing rolling back")
    func rollbackProgress() async {
        let session = ServerAdminSession { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        }
        let read = Task { try await SQLServerServerStatus.rollbackProgress(of: 53, session: session) }
        await #expect(throws: CancellationError.self) { _ = try await read.value }
    }

    @Test("Effective permissions read as someone else in a task that’s stopped throw, and their connection is closed: catches no permissions shown for a stopped read")
    func effectivePermissions() async {
        let session = ServerAdminSession { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        }
        let orders = SQLServerSecurable.object(RelationalObjectRef(database: "shop", schema: "dbo", name: "orders"))
        let read = Task { try await SQLServerSecurity.effectivePermissions(on: orders, for: .user("amy"), session: session) }
        await #expect(throws: CancellationError.self) { _ = try await read.value }
        #expect(!session.openedConnections.isEmpty && session.openedConnections.allSatisfy(\.isClosed))
    }

    @Test("An error log page read in a task that’s stopped while the server answers throws: catches an empty page shown for a stopped read")
    func errorLog() async {
        let pause = StoppedReadPause()
        let session = ServerAdminSession { _, _ in
            pause.hold()
            return ServerAdminTest.rows(["utc_offset_seconds"], [["0"]])
        }
        let outcome = await pause.stop { try await SQLServerErrorLog.entries(session: session) }
        #expect(throws: CancellationError.self) { try outcome.get() }
    }

    @Test("A search stopped while the server looks throws: catches a stopped search shown as finding nothing")
    func search() async {
        let pause = StoppedReadPause()
        let session = CatalogFake.session(rules: [
            .init("FROM sys.databases AS d", in: "master", CatalogFake.rows(SQLServerExplorerTreeTests.databaseColumns, [
                SQLServerExplorerTreeTests.database(5, "crm"), SQLServerExplorerTreeTests.database(7, "shop"),
            ]) + CatalogFake.empty(["name"]) + CatalogFake.empty(["name"])),
            .init("hits.*", in: "master") { _, _, _ in
                pause.hold()
                return CatalogFake.empty(SQLServerExplorerTreeTests.searchColumns)
            },
            .init("FROM sys.server_principals AS p", in: "master", CatalogFake.empty(["name", "type", "is_disabled", "match_rank"])),
        ])
        let tree = SQLServerExplorerTree(server: .sql2022, options: SQLServerExplorerOptions())
        let outcome = await pause.stop { try await tree.search("orders", session: session, limit: 10) }
        #expect(throws: CancellationError.self) { try outcome.get() }
    }
}

/// A made-up server’s answer held back until the read is stopped, so a read is always stopped while it waits, however
/// busy the Mac: the responder calls `hold()`, and `stop(_:)` cancels the read’s task once the read has reached it, then
/// lets the answer go. Reads that go through a session’s own stream run on a task of their own, which a responder can’t
/// cancel the reader from.
final class StoppedReadPause: @unchecked Sendable {
    // Unchecked: the semaphores are thread-safe.
    private let reached = DispatchSemaphore(value: 0)
    private let stopped = DispatchSemaphore(value: 0)

    /// Says the read is at the server, then holds its answer back until the read is stopped (ten seconds at most).
    func hold() {
        reached.signal()
        // Passed on, so that any answer after it goes at once.
        if stopped.wait(timeout: .now() + 10) == .success { stopped.signal() }
    }

    /// Runs `read` in a task of its own, cancels that task once the read is at the server, lets the server answer, and
    /// gives what the read came to.
    func stop<T: Sendable>(_ read: @escaping @Sendable () async throws -> T) async -> Result<T, any Error> {
        let task = Task { try await read() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = self.reached.wait(timeout: .now() + 10)
                continuation.resume()
            }
        }
        task.cancel()
        stopped.signal()
        return await task.result
    }
}

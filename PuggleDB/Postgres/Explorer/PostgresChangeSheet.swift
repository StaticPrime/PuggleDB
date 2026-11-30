import Foundation
import PuggleDBKit

extension RelationalChange {
    /// Runs the statements on a PostgreSQL session: together in a transaction on one pooled connection (rolled back
    /// when one fails), or each on its own. The review sheet (`PostgresChangeState`, the shared `RelationalChangeState`)
    /// runs PostgreSQL’s changes through it.
    nonisolated func run(on session: any PostgresSession) async throws {
        let statements = statements.map { $0 + ";" }
        let count = statements.count
        if mode == .eachOnItsOwn || count == 1 {
            for (index, statement) in statements.enumerated() {
                do {
                    _ = try await session.execute(statement, in: database)
                } catch {
                    throw Failure.of(error, at: index, count: count)
                }
            }
            return
        }
        try await session.withConnection(to: database) { connection in
            _ = try await connection.execute("BEGIN")
            for (index, statement) in statements.enumerated() {
                do {
                    _ = try await connection.execute(statement)
                } catch {
                    _ = try? await connection.execute("ROLLBACK")
                    throw Failure.of(error, at: index, count: count)
                }
            }
            _ = try await connection.execute("COMMIT")
        }
    }
}

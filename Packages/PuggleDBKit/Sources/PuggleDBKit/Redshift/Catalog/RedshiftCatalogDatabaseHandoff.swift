import Foundation
import os

/// SHOW DATABASES as a session's own database list (`RelationalSession.databases()`) just read it, handed once to the
/// catalog's database list (`RedshiftCatalogReader.databases`). Signing in lists the connection's databases and opens
/// the explorer's Databases folder by itself; with this, both come from one statement, as a Serverless workgroup bills
/// every statement, SHOW included.
///
/// What was read is handed to the first read of the list that asks within `freshness` of the statement starting,
/// which waits for it while it runs. After it's been handed once, or once it's older, the list is read again, so a
/// refresh and every later open read afresh; a new read of the session's list takes the place of one not handed.
/// Redshift's refusal of SHOW DATABASES is handed too, so the folder goes on to its next read without sending it again;
/// a cancel, a lost connection or anything else that isn't a refusal (`RedshiftCatalogQueries.isRefusal`) isn't, and
/// the folder reads for itself.
public final class RedshiftCatalogDatabaseHandoff: Sendable {
    /// How long what was read waits to be taken.
    public static let freshness = Duration.seconds(10)

    /// SHOW DATABASES' result set, and the warnings and notices that came with it.
    typealias Shown = (result: RelationalResult, notices: [RelationalMessage])

    private struct Waiting: Sendable {
        var read: Task<Shown, any Error>
        var started: ContinuousClock.Instant
    }

    private let freshness: Duration
    private let waiting = OSAllocatedUnfairLock<Waiting?>(initialState: nil)

    public init(freshness: Duration = RedshiftCatalogDatabaseHandoff.freshness) {
        self.freshness = freshness
    }

    /// Sends SHOW DATABASES on `connection` for the session's own list, and keeps what it gives to hand on: its result
    /// set, or Redshift's refusal, thrown.
    func show(on connection: any RelationalConnection) async throws -> RelationalResult {
        let read = Task { try await RedshiftCatalogQueries.result(RedshiftDatabaseList.showSQL, on: connection) }
        waiting.withLock { $0 = Waiting(read: read, started: .now) }
        return try await withTaskCancellationHandler {
            try await read.value.result
        } onCancel: {
            read.cancel()
        }
    }

    /// Keeps a list a session read without sending SHOW DATABASES (the app's made-up account) to hand on as SHOW
    /// DATABASES' answer: `result` has its columns (`database_name`, `database_owner`, `database_type`, …).
    public func hand(_ result: RelationalResult, notices: [RelationalMessage] = []) {
        let read = Task<Shown, any Error> { (result, notices) }
        waiting.withLock { $0 = Waiting(read: read, started: .now) }
    }

    /// What the session's list read, once, while it's fresh: SHOW DATABASES' answer, or Redshift's refusal of it. Nil
    /// when there's nothing to hand: nothing read, handed already, too old, or the read stopped for another reason.
    func take() async -> Result<RedshiftCatalogQueries.Answer, RelationalStatementError>? {
        let now = ContinuousClock.now
        let found = waiting.withLock { current -> Waiting? in
            defer { current = nil }
            guard let read = current, read.started.duration(to: now) <= freshness else { return nil }
            return read
        }
        guard let found else { return nil }
        do {
            let shown = try await found.read.value
            let columns = shown.result.columns.map { $0.name.lowercased() }
            return .success(RedshiftCatalogQueries.Answer(rows: shown.result.rows.map { RedshiftCatalogRow(columns: columns, row: $0) },
                                                          notices: shown.notices))
        } catch let refusal as RelationalStatementError where RedshiftCatalogQueries.isRefusal(refusal) {
            return .failure(refusal)
        } catch {
            return nil
        }
    }
}

/// A Redshift session that hands its database list's SHOW DATABASES to the catalog (`RedshiftCatalogDatabaseHandoff`):
/// the client's, and the app's made-up one.
public protocol RedshiftCatalogHandoffProviding: AnyObject, Sendable {
    /// What the session's own database list read last.
    var catalogDatabaseHandoff: RedshiftCatalogDatabaseHandoff { get }
}

extension RedshiftClientSession: RedshiftCatalogHandoffProviding {}

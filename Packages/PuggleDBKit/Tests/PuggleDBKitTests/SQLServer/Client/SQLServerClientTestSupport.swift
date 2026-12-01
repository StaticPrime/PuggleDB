import Foundation
@testable import PuggleDBKit

// Shared by the SQL Server client suites; add to it rather than writing another.

/// A run’s events, gathered.
enum ClientEvents {
    /// Every event of `stream`, in order.
    static func all(_ stream: AsyncThrowingStream<RelationalEvent, any Error>) async throws -> [RelationalEvent] {
        var events: [RelationalEvent] = []
        for try await event in stream { events.append(event) }
        return events
    }

    /// The events with each batch of rows merged into the result set’s rows, for comparing.
    static func flattened(_ events: [RelationalEvent]) -> [RelationalEvent] {
        var flattened: [RelationalEvent] = []
        for event in events {
            if case .rows(let batch) = event, case .rows(let previous)? = flattened.last {
                flattened[flattened.count - 1] = .rows(RelationalRowBatch(
                    rows: previous.rows + batch.rows,
                    truncatedCells: previous.truncatedCells.union(batch.truncatedCells.map { RelationalCellIndex(row: $0.row + previous.rows.count, column: $0.column) })
                ))
            } else {
                flattened.append(event)
            }
        }
        return flattened
    }

    /// The messages' texts, in order.
    static func messages(_ events: [RelationalEvent]) -> [String] {
        events.compactMap { if case .message(let message) = $0 { message.message } else { nil } }
    }

    /// Every row of every result set, in order.
    static func rows(_ events: [RelationalEvent]) -> [RelationalRow] {
        events.flatMap { event -> [RelationalRow] in
            if case .rows(let batch) = event { batch.rows } else { [] }
        }
    }

    /// The event kinds, in order, for checking the server’s order: "columns", "rows", "end", "affected", "message",
    /// "status", "output", "transaction", "database".
    static func kinds(_ events: [RelationalEvent]) -> [String] {
        flattened(events).map { event in
            switch event {
            case .columns: "columns"
            case .rows: "rows"
            case .resultEnded: "end"
            case .rowsAffected: "affected"
            case .message: "message"
            case .returnStatus: "status"
            case .outputParameters: "output"
            case .transactionStatus: "transaction"
            case .databaseChanged: "database"
            }
        }
    }
}

/// Steps reported by Test Connection, in order.
final class ClientStepLog: Sendable {
    private let steps = LockedValue<[ConnectionTestStep]>([])

    var all: [ConnectionTestStep] { steps.value }

    func record(_ step: ConnectionTestStep) {
        steps.withLock { $0.append(step) }
    }

    /// The last outcome reported for each kind of step.
    func outcome(_ kind: ConnectionTestStep.Kind) -> ConnectionTestStep? {
        all.last { $0.kind == kind }
    }
}

extension SQLServerLive {
    /// The live TLS servers' own certificate (signed by the test CA), beside the CA’s file.
    static var serverCertificatePEM: String? {
        guard let caPath else { return nil }
        let url = URL(fileURLWithPath: caPath).deletingLastPathComponent().appendingPathComponent("server.pem")
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// A connector whose read-only check refuses statements that start with a write verb, standing in for the syntax
    /// layer’s check.
    static func connector(readOnlyRefusal: (@Sendable (String) -> String?)? = nil) -> SQLServerConnector {
        var connector = SQLServerConnector(appVersion: "test")
        if let readOnlyRefusal { connector.readOnlyRefusal = readOnlyRefusal }
        return connector
    }

    /// A refusal for tests: UPDATE, INSERT, DELETE, DROP, CREATE, ALTER and EXEC are refused.
    static let simpleRefusal: @Sendable (String) -> String? = { sql in
        let verb = sql.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").first.map { $0.uppercased() } ?? ""
        return ["UPDATE", "INSERT", "DELETE", "DROP", "CREATE", "ALTER", "EXEC", "EXECUTE"].contains(verb)
            ? "This connection is read-only, so it can’t run \(verb)." : nil
    }
}

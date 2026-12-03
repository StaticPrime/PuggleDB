import Foundation
import PuggleDBKit

/// Runs changes on a SQL window’s connection for the shared review sheet (`RelationalChangeState`): on the session the
/// connection has when the change runs, with the dialect it had when the review opened (for coloring its SQL). A
/// failure that means the connection was lost marks it so (`RelationalOpenConnection.noteFailure`), and the tabs on it
/// offer to reconnect.
final class RelationalConnectionChangeRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    private let syntax: any RelationalSyntax

    /// Nil when the connection isn’t connected.
    init?(_ connection: RelationalOpenConnection) {
        guard let dialect = connection.dialect else { return nil }
        self.connection = connection
        syntax = dialect
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.session != nil }
    var changeSyntax: any RelationalSyntax { syntax }
    var stopsChanges: Bool { syntax is any RelationalChangeLocking }

    func runChange(_ change: RelationalChange) async throws {
        guard let session = connection.session else { throw DatabaseError.connection(message: "“\(name)” isn’t connected.") }
        do {
            try await change.run(on: session)
        } catch let failure as RelationalChange.Failure {
            if let cause = failure.cause { connection.noteFailure(cause) }
            throw failure.advised(by: syntax)
        } catch {
            connection.noteFailure(error)
            throw error
        }
    }
}

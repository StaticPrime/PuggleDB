import Foundation

/// An error from SQL Server, or a statement’s time limit running out, as PuggleDB’s SQL Server client throws it: a bulk
/// load the server refused, SET options it wouldn’t take, a run that ran out of time. Runs gathered by `execute` throw
/// the shared `RelationalStatementError` for a statement’s error, so catch `any RelationalServerError` for both.
public struct SQLServerError: RelationalServerError, Hashable {
    public var serverMessage: RelationalMessage
    public var isTimeout: Bool

    public init(_ message: RelationalMessage, isTimeout: Bool = false) {
        serverMessage = message
        self.isTimeout = isTimeout
    }

    /// SQL Server’s error number (208 for a missing object); 0 for PuggleDB’s own errors.
    public var number: Int { serverMessage.number ?? 0 }
    /// The state, which tells causes of one error number apart.
    public var state: Int { serverMessage.state ?? 0 }
    /// The severity, 0–25.
    public var level: Int { serverMessage.level ?? 0 }
    public var procedure: String? { serverMessage.procedure }
    public var line: Int? { serverMessage.line }

    /// The message as the server wrote it.
    public var errorDescription: String? { serverMessage.message }

    /// A run that ran out of `limit`, and was cancelled on the server.
    static func timeout(after limit: Duration) -> SQLServerError {
        SQLServerError(
            RelationalMessage(severity: .error, message: "The statement didn’t finish within \(limit.wholeSecondsText), so PuggleDB cancelled it."),
            isTimeout: true
        )
    }

    /// The first error the server sent, as one of these.
    init(_ message: TDSServerMessage) {
        self.init(message.relationalMessage)
    }
}

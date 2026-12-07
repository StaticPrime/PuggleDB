import Foundation
import PuggleDBKit

/// Snowflake's facts about a connection in a Snowflake window, for Snowflake's own areas.
extension RelationalOpenConnection {
    /// The signed-in account, as Snowflake's (its profile, its context and sessions of its own); nil until connected,
    /// and for other kinds.
    var snowflakeSession: (any SnowflakeSession)? { session as? any SnowflakeSession }

    /// The saved Snowflake settings it signed in with; nil for other kinds.
    var snowflakeProfile: SnowflakeProfile? { saved.snowflake }
}

/// What Snowflake's errors mean in a Snowflake window.
nonisolated enum SnowflakeWords {
    /// What a statement that needs a warehouse says when the session has none (Snowflake's error 000606), with what to do.
    static let noWarehouse = "No active warehouse: this needs a running warehouse, and the session has none. Choose one with the Warehouse picker in "
        + "the toolbar, or Connection ▸ Use Warehouse…. PuggleDB starts none on its own."

    /// Whether an error is Snowflake's "No active warehouse" (000606): thrown as it is, or a statement's error as the
    /// shared runs pass it on, whose detail names Snowflake's code (so another kind's error 606 is never taken for it).
    static func isNoWarehouse(_ error: any Error) -> Bool {
        if let error = error as? SnowflakeError { return error.reason == .noWarehouse }
        guard let message = (error as? any RelationalServerError)?.serverMessage else { return false }
        return message.number == 606 && message.detail?.contains("Snowflake error 000606") == true
    }

    /// Whether a console's message is Snowflake's "No active warehouse" (000606).
    static func isNoWarehouse(_ message: RelationalMessage) -> Bool {
        message.number == 606
    }
}

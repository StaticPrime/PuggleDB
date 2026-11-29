import Foundation
import PuggleDBKit

/// SQL Server's facts about a connection in a SQL Server window, for SQL Server's own areas.
extension RelationalOpenConnection {
    /// The session, as SQL Server's (with its server's facts and its own kind of connection); nil until connected, and
    /// for other kinds.
    var sqlServerSession: (any SQLServerSession)? { session as? any SQLServerSession }

    /// The saved SQL Server settings; nil for other kinds.
    var sqlServerProfile: SQLServerProfile? { saved.sqlServer }

    /// What the server said about itself once connected: its version, edition and engine.
    var sqlServerInfo: SQLServerServerInfo? { sqlServerSession?.server }

    /// Azure SQL Database: one database per connection (no `USE`), and no SQL Server Agent. Before connecting, what the
    /// saved connection says.
    var isAzureSQLDatabase: Bool { sqlServerInfo?.isAzureSQLDatabase ?? (kind == .azureSQL) }
}

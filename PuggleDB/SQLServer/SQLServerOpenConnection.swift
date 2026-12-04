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

    /// Whether two names are one database to the server, by its collation (`RelationalDatabaseNames.areSame`), never
    /// taking two it keeps apart for one: spaces at the end ignored, and capitals and small letters, kana and widths
    /// alike unless its flags or its family’s sort tell them apart (Czech’s “cH” and “ch”), accents too under `_AI` but
    /// only in Latin1_General’s family; under a binary one, only names written alike scalar by scalar.
    func isSameDatabase(_ one: String, _ other: String) -> Bool {
        RelationalDatabaseNames.areSame(one, other, kind: kind, dialect: dialect)
    }

    /// `names` with the database `chosen` among them, for a picker whose choices are told apart by their names' scalars
    /// (`ScalarName`), so that each has a tag: in the place of the one the server takes it for (`isSameDatabase`), so a
    /// name chosen in other capitals isn't listed twice, else first. Under a binary collation two names that differ only
    /// in how an accent is written are two databases, and stay two choices.
    func databaseChoices(_ names: [String], keeping chosen: String) -> [String] {
        guard !chosen.isEmpty, !names.containsByScalars(chosen) else { return names }
        var names = names
        if let index = names.firstIndex(where: { isSameDatabase($0, chosen) }) {
            names[index] = chosen
        } else {
            names.insert(chosen, at: 0)
        }
        return names
    }
}

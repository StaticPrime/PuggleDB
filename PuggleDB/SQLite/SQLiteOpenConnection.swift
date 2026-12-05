import Foundation
import PuggleDBKit

/// SQLite's facts about a connection in a SQLite window, for SQLite's own areas: the session as SQLite's, and the saved
/// settings.
extension RelationalOpenConnection {
    /// The session, as SQLite's (with its file, its attached databases and its own kind of connection); nil until
    /// connected, and for other kinds.
    var sqliteSession: (any SQLiteSession)? { session as? any SQLiteSession }

    /// The saved SQLite settings it opened with; nil for other kinds.
    var sqliteProfile: SQLiteProfile? { saved.sqlite }

    /// The settings as saved now: the library's, which Edit Connection or an attachment may have changed since it
    /// opened, else those it opened with.
    var currentSQLiteProfile: SQLiteProfile? { workspace?.app?.library[id]?.sqlite ?? sqliteProfile }

    /// The database file's name, for sentences: "shop.sqlite"; the connection's name when it has no file yet.
    var sqliteFileName: String {
        let name = sqliteSession?.fileURL.lastPathComponent ?? sqliteProfile?.fileName ?? ""
        return name.isEmpty ? self.name : name
    }
}

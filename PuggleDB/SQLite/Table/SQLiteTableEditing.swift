import Foundation
import PuggleDBKit

extension RelationalTableModel {
    /// What can be changed in a SQLite view: its rows change only through its INSTEAD OF triggers, each row found by
    /// every value it had when it was read (the Kit refuses a change no trigger makes, saying which).
    func sqliteViewEditing(_ details: RelationalTableDetails) -> RelationalTableEditing {
        let name = details.object.ref.name
        let events = Set(details.triggers.filter { $0.timing.uppercased() == "INSTEAD OF" }.flatMap(\.events).map { $0.uppercased() })
        let changes = events.contains { $0.hasPrefix("UPDATE") || $0.hasPrefix("DELETE") }
        let adds = events.contains { $0.hasPrefix("INSERT") }
        guard changes else {
            if adds {
                return .insertOnly("“\(name)” is a view whose INSTEAD OF triggers only add rows, so rows can be added here but not changed or deleted.")
            }
            return .none("“\(name)” is a view without INSTEAD OF triggers, so its rows are read-only here: change the tables it reads instead.")
        }
        if let shown = ranQuery?.columns, !shown.isEmpty {
            return .insertOnly("“\(name)” is a view, so a changed row is found by all its values, and the page shows only some of its columns: rows can "
                + "be added, but not changed or deleted. Show every column to change them.")
        }
        return .optimistic("“\(name)” is a view: its INSTEAD OF triggers make the changes, each row found by every value it had when it was read, so a "
            + "row someone changed since is left as it is.")
    }
}

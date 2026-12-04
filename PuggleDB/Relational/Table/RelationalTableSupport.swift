import AppKit
import PuggleDBKit

/// What a table tab lets change, and why not more.
enum RelationalTableEditing: Equatable {
    /// Rows can be changed, added and deleted, found by the table’s key.
    case full
    /// Rows can be changed, added and deleted, but the table has no key: a changed row is found by every value it had
    /// when it was read, and nothing is saved when it changed meanwhile. The text says so.
    case optimistic(String)
    /// Rows can only be added, and why.
    case insertOnly(String)
    /// Nothing can be changed, and why.
    case none(String)

    /// Whether anything can be changed: rows added, at least.
    var allowsChanges: Bool {
        if case .none = self { return false }
        return true
    }

    /// Whether rows read from the table can be changed and deleted.
    var changesExistingRows: Bool {
        switch self {
        case .full, .optimistic: true
        case .insertOnly, .none: false
        }
    }

    /// Why it isn’t `.full`; nil when it is.
    var reason: String? {
        switch self {
        case .full: nil
        case .optimistic(let reason), .insertOnly(let reason), .none(let reason): reason
        }
    }
}

/// What a kind knows about changing a table’s rows beyond its shared details: that rows can only be added, and the
/// columns PuggleDB can’t write.
nonisolated struct RelationalTableEditingFacts: Hashable, Sendable {
    /// Why rows can only be added (SQL Server’s append-only ledger tables); nil when they can be changed.
    var insertOnlyReason: String?
    /// The columns PuggleDB can’t write, each with why (SQL Server’s Always Encrypted columns).
    var readOnlyColumns = ColumnNotes()

    /// Notes on columns, by name scalar by scalar: of two columns whose names differ only in how an accent is written,
    /// which `String` takes for one, each has its own note, or none.
    struct ColumnNotes: Hashable, Sendable {
        private var notes: [ScalarName: String] = [:]

        subscript(name: String) -> String? {
            get { notes[ScalarName(name)] }
            set { notes[ScalarName(name)] = newValue }
        }
    }
}

/// A catalog that reads a table’s details together with what its kind knows about changing its rows, in one go
/// (SQL Server’s does). Table tabs use it when their catalog has it, and the shared `details(of:session:)` otherwise.
nonisolated protocol RelationalTableDetailsReading {
    /// The table’s details, and what limits changing its rows.
    func editingDetails(of object: RelationalObjectRef, session: any RelationalSession) async throws
        -> (details: RelationalTableDetails, facts: RelationalTableEditingFacts)
}

/// How a table tab shows its rows.
enum RelationalTableViewMode: Hashable {
    /// A grid, a row a line.
    case grid
    /// One row at a time, its fields listed down.
    case record
}

/// A short message about the last thing a table tab did (a submit’s result, a failure), shown above its rows.
struct RelationalTableNotice: Equatable {
    var text: String
    var isError: Bool
}

/// Something in the filter bar that keeps it from being sent, and where it is in its text.
struct RelationalTableFilterProblem: Equatable {
    var message: String
    var range: NSRange
}

/// One statement of a submit: the row (its index in the grid) it changes, and how.
nonisolated struct RelationalTableRowStatement: Sendable {
    enum Kind: Sendable {
        case delete, update, insert
    }

    var row: Int
    var kind: Kind
    var sql: String
    var parameters: [RelationalParameter]
}

/// A dialect some of whose tables keep each change as it’s made, whatever transaction it’s made in (MySQL’s storage
/// engines without transactions). Optional: in other kinds a rollback undoes every change.
nonisolated protocol RelationalChangeKeeping: Sendable {
    /// Why a rollback leaves the changes to a table’s rows, for a sentence (“MyISAM has no transactions”); nil when it
    /// undoes them.
    func keepsChanges(in table: RelationalTableDetails) -> String?
}

/// Why a submit was rolled back: the statement (its position) the server refused, or one that didn’t touch exactly one
/// row.
nonisolated struct RelationalTableSubmitFailure: Error {
    enum Reason: Sendable {
        case server(String)
        case rowCount(Int, RelationalTableRowStatement.Kind)
    }

    var position: Int
    var reason: Reason
    /// What the statements before it returned: a table that keeps each change as it’s made has those.
    var done: [[RelationalResult]] = []

    /// An error’s sentence.
    static func text(of error: any Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        return error.localizedDescription
    }

    /// The notice for the failure, for the row it was about (“Row 12”, “New row 2”).
    func message(rowNumber: String) -> String {
        switch reason {
        case .server(let text):
            // The server’s own sentence may say it already (a row that wasn’t found).
            return text.contains("Nothing was saved") ? "\(rowNumber): \(text)" : "Nothing was saved. \(rowNumber): \(text)"
        case .rowCount(let count, let kind):
            let verb = kind == .delete ? "deleted" : "changed"
            if count == 0 {
                return "Nothing was saved. \(rowNumber) wasn’t found: it may have been changed or deleted since the page was read. Refresh, then try again."
            }
            return "Nothing was saved. \(rowNumber) would have \(verb) \(count) rows rather than one, so the changes were rolled back."
        }
    }

    /// Whether a table that keeps each change as it’s made has any of the submit’s: those of the statements before this
    /// one, or the several rows this one touched.
    var keptSomething: Bool {
        if case .rowCount(let count, _) = reason, count > 1 { return true }
        return !done.isEmpty
    }

    /// The notice for the failure in a table that keeps each change as it’s made, and why it does: what the statements
    /// before it saved (`saved`, in words; nil for nothing), and what it did itself.
    func message(rowNumber: String, keeping why: String, saved: String?) -> String {
        let stays = saved.map { " What was sent before it stays, as \(why): " + $0 } ?? ""
        switch reason {
        case .server(let text):
            return "\(rowNumber) wasn’t saved: \(text)\(text.hasSuffix(".") ? "" : ".")\(stays)"
        case .rowCount(0, _):
            return "\(rowNumber) wasn’t found: it may have been changed or deleted since the page was read. Refresh, then try again.\(stays)"
        case .rowCount(let count, let kind):
            return "\(rowNumber) \(kind == .delete ? "deleted" : "changed") \(count) rows rather than one, and that stays, as \(why).\(stays)"
        }
    }
}

/// A menu item that runs a closure: for the items a table tab adds to its grid’s context menus.
@MainActor
final class RelationalTableMenuAction: NSObject {
    private let action: () -> Void

    private init(_ action: @escaping () -> Void) {
        self.action = action
    }

    @objc private func perform(_ sender: Any?) { action() }

    static func item(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> NSMenuItem {
        let target = RelationalTableMenuAction(action)
        let item = NSMenuItem(title: title, action: enabled ? #selector(perform(_:)) : nil, keyEquivalent: "")
        item.target = target
        item.representedObject = target
        item.isEnabled = enabled
        return item
    }
}

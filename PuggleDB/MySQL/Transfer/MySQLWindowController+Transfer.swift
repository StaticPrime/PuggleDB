import AppKit
import PuggleDBKit

/// What MySQL adds to the shared transfers (Transfer area). Import…, Export…, Run SQL File…, Generate Scripts…, Copy
/// Table and Paste Tables… are the shared sheets and commands, reaching MySQL through its dialect and its transfer
/// choices (`RelationalTransferChoices.mySQL`): an import says whether its rows go in with LOAD DATA LOCAL INFILE or as
/// INSERT statements (`MySQLTableImportSupport`) and, when it ends, which ran and why (its report's notes, which a task's
/// run keeps too); Run SQL File… runs through MySQL's restore and ends with its summary (`MySQLScriptFileRunner`); a
/// paste says what a MySQL copy leaves out. Dump to SQL File… opens MySQL's own sheet (`MySQLDatabaseDumpSheet`). Each can
/// be saved as a task, which the Tasks window runs and edits.
extension MySQLWindowController {
    /// Whether one of MySQL's own transfer commands can run now; nil for a command that isn't the area's. The area's
    /// commands are the shared ones, so none.
    func canPerformMySQLTransferCommand(_ action: Selector) -> Bool? { nil }

    /// Sets one of the area's items' titles just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLTransferItem(_ menuItem: NSMenuItem) {}

    /// The shared transfer commands a MySQL window has no use for, hidden from its menu bar. None.
    static var mySQLTransferUnusedCommands: Set<Selector> { [] }

    /// The inspector panes and drawer panels the area adds to a MySQL window.
    var mySQLTransferPanels: [RelationalPanel] { [] }

    /// Menu items the area adds beyond the menu bar's own (at the end of their menus).
    static var mySQLTransferMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the area adds (Import and Export are the shared area's).
    var mySQLTransferToolbarButtons: [RelationalToolbarButton] { [] }

    /// File ▸ Dump to SQL File…: MySQL's dump sheet, on what the shared command would dump (the tables selected, a Tables
    /// or Views folder's, a database, the connection's or the front tab's database).
    override func dumpToSQLFile(_ sender: Any?) {
        guard let place = dumpPlace else { return }
        let connection = place.connection
        switch place.items {
        case .objects(let refs):
            MySQLDatabaseDumpSheet.show(scope: .objects(refs), connection: connection, over: window)
        case .schema(let database, _), .database(let database):
            MySQLDatabaseDumpSheet.show(scope: .database(database), connection: connection, over: window)
        case .folder(let database, _, _):
            if let listed = place.items.listed(for: place.node, on: connection), !listed.isEmpty {
                MySQLDatabaseDumpSheet.show(scope: .objects(listed), connection: connection, over: window)
                return
            }
            guard let session = connection.session else { return }
            Task {
                do {
                    let refs = try await place.items.objects(on: session)
                    guard !refs.isEmpty else {
                        tell("There’s nothing to dump.", "\(Self.describe(place.items)) has nothing in it. To dump all of \(database), select the database.", over: window)
                        return
                    }
                    MySQLDatabaseDumpSheet.show(scope: .objects(refs), connection: connection, over: window)
                } catch {
                    if connection.noteFailure(error) { return }
                    tell("The tables couldn’t be listed.", OpenConnection.message(error), over: window)
                }
            }
        }
    }
}

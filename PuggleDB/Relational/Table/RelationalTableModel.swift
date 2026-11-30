import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A table's or a view's rows, a page at a time, filtered, sorted and edited (Table area). The window opens it
/// (`RelationalWorkspaceModel.openTable`) and sends it the commands tables answer (`RelationalWindowController+Table`).
/// Until the Table area builds it, it shows which object it's for.
@Observable
final class RelationalTableModel: RelationalDatabaseTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The table or view.
    let object: RelationalObjectRef
    /// The filter bar's WHERE, without the word.
    var whereClause: String

    init(connection: RelationalOpenConnection, object: RelationalObjectRef, whereClause: String = "") {
        self.connection = connection
        self.object = object
        self.whereClause = whereClause
    }

    /// What a table tab shows, so opening the same object again brings it forward.
    static func identity(for object: RelationalObjectRef) -> String {
        "table:\(object.database).\(object.schema).\(object.name)"
    }

    var database: String { object.database }

    var tabArea: RelationalTabArea { .table }

    var tabTitle: String { object.name }

    var tabSymbol: String { "tablecells" }

    var tabIdentity: String? { whereClause.isEmpty ? Self.identity(for: object) : nil }

    /// Whether it has changes that haven't been submitted: closing the tab, disconnecting and quitting ask about them.
    var hasChanges: Bool { false }

    func close() {}

    func makeView(app: AppModel) -> AnyView {
        AnyView(EmptyStateView(symbol: "tablecells", title: object.displayName, message: "\(object.database) on \(connection.name)"))
    }
}

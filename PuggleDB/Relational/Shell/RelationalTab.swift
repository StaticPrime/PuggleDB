import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The part of a SQL window a tab belongs to. The commands several kinds of tab share (Run, Stop, Explain, Save
/// Query…) go to the selected tab's area (`RelationalWindowController.performSharedCommand`).
enum RelationalTabArea: Hashable {
    /// A SQL console (Console area).
    case console
    /// A table's or a view's rows (Table area).
    case table
    /// A table's structure, an object's definition, a diagram (Structure area).
    case structure
    /// A plan on its own: one opened from a file, or two compared (Plans area).
    case plans
    /// One of the kind's own tools: SQL Server's Server Status, Agent, Query Store… (the kind's window answers its
    /// commands, see `RelationalWindowController.canPerformToolCommand`).
    case tool
}

/// What every tab's model in a SQL window has, whatever kind of tab it is: the connection it works on, the window for
/// its sheets and alerts, what the tab strip shows, and a way to refresh it, to ask before it closes and to stop as it
/// closes. Each area makes its own tabs' models; the workspace keeps them (`RelationalWorkspaceModel.open…`).
protocol RelationalTabModel: AnyObject {
    /// The connection it works on. Its session (`connection.session`) changes when the connection is lost and Retry
    /// connects again, so read it each time rather than keeping it.
    var connection: RelationalOpenConnection { get }
    /// The window, for sheets and alerts. Set by the workspace as the tab opens.
    var hostWindow: NSWindow? { get set }
    /// The area whose commands it answers.
    var tabArea: RelationalTabArea { get }
    /// The tab's name: "Console", "Orders", "Server Status".
    var tabTitle: String { get }
    /// An SF Symbol's name for the tab.
    var tabSymbol: String { get }
    /// What it shows, so asking for the same thing again brings it forward rather than opening another tab:
    /// `table:"pugshop"."dbo"."Orders"` (`RelationalTabIdentity`). Nil for a tab that opens anew every time (a console).
    var tabIdentity: String? { get }
    /// Refresh (⌘R) while the tab is in front: reads what it shows again.
    func refresh()
    /// Asked before the tab closes (its close button, ⌘W): a tab with something to lose asks first, in `window`, and
    /// calls `close` once it may go; the rest call it at once.
    func askBeforeClosing(over window: NSWindow?, then close: @escaping () -> Void)
    /// Stops what the tab is doing as it closes: its runs, its polling, and the connections of its own, which it closes.
    func close()
    /// The tab's content.
    func makeView(app: AppModel) -> AnyView
}

extension RelationalTabModel {
    var tabIdentity: String? { nil }

    func refresh() {}

    func askBeforeClosing(over window: NSWindow?, then close: @escaping () -> Void) { close() }
}

/// A tab that works in one database: a console, a table, a structure.
protocol RelationalDatabaseTabModel: RelationalTabModel {
    /// The database it works in.
    var database: String { get }
    /// Whether it can move to another database (a console can: `USE`, or a new connection on Azure SQL Database).
    var switchesDatabases: Bool { get }
    /// Moves the tab to another database, when `switchesDatabases`.
    func switchDatabase(to database: String)
}

extension RelationalDatabaseTabModel {
    var switchesDatabases: Bool { false }

    func switchDatabase(to database: String) {}
}

/// A tab of one of the kind's own tools (`RelationalTabArea.tool`) that answers some of the shared commands (Run,
/// Stop, Save Query…; Refresh is the window's for every tab): the window asks the tab's model about them.
protocol RelationalToolTabModel: RelationalTabModel {
    /// Whether a shared command (`RelationalWindowController.sharedCommands`) can run in the tool now; nil when the
    /// tool doesn't answer it.
    func canPerformSharedCommand(_ action: Selector) -> Bool?
    /// Runs a shared command the tool answers.
    func performSharedCommand(_ action: Selector, sender: Any?)
    /// Sets a shared command's item's title (and checkmark) as the tool has it.
    func updateSharedItem(_ menuItem: NSMenuItem)
}

extension RelationalToolTabModel {
    func updateSharedItem(_ menuItem: NSMenuItem) {}
}

/// One tab in a SQL window: a model of any kind (`RelationalTabModel`), shown by the view the model makes. The tab
/// strip shows its title, what it's in and its connection's color.
@Observable
final class RelationalTab: Identifiable, TabStripTab {
    let id = UUID()
    let model: any RelationalTabModel
    /// The saved query it was opened from, if any.
    var savedQueryID: UUID?

    init(model: any RelationalTabModel) {
        self.model = model
    }

    var connection: RelationalOpenConnection { model.connection }

    var area: RelationalTabArea { model.tabArea }

    /// The database it works in; nil for a tool about the whole server.
    var database: String? { (model as? any RelationalDatabaseTabModel)?.database }

    var title: String { model.tabTitle }

    /// What it's in: "pugshop · Pug Shop (SQL Server)", or the connection alone for a tool about the whole server.
    var subtitle: String {
        database.map { "\($0) · \(connection.name)" } ?? connection.name
    }

    /// Where it is, for the window's subtitle: "pugshop · Orders", "Server Status".
    var location: String {
        database.map { "\($0) · \(title)" } ?? title
    }

    var symbol: String { model.tabSymbol }

    var identity: String? { model.tabIdentity }

    var console: RelationalConsoleModel? { model as? RelationalConsoleModel }

    var table: RelationalTableModel? { model as? RelationalTableModel }

    var structure: RelationalStructureModel? { model as? RelationalStructureModel }

    var ddl: RelationalDDLModel? { model as? RelationalDDLModel }

    /// Stops what the tab is doing, as it closes.
    func close() {
        model.close()
    }
}

/// The identity of a tab that shows what several names name (`RelationalTab.tabIdentity`): its kind, then each name as
/// Swift writes a string literal (in quotes, its own quotes and backslashes escaped), so names that hold a dot never make
/// another tab's: the schema “a.b” with the table “c” isn't the schema “a” with the table “b.c”. A missing name is `*`.
enum RelationalTabIdentity {
    static func make(_ kind: String, _ names: String?...) -> String {
        kind + ":" + names.map { $0?.debugDescription ?? "*" }.joined(separator: ".")
    }
}

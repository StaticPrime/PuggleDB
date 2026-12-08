import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// What every tab's model in a DynamoDB window has, whatever kind of tab it is: the connection it works on, the window
/// for its sheets and alerts, what the tab strip shows, and a way to refresh it, to answer the commands tabs share, to
/// ask before it closes and to stop as it closes. Each area makes its own tabs' models (a table's items, a PartiQL
/// console, a table's settings, backups, metrics…) and opens them with `DynamoDBWorkspaceModel.open(identity:in:make:)`;
/// there is no list of tab kinds to add to.
///
/// The commands several kinds of tab answer (Run, Stop, Save Query, the pages, the views…) are the window's
/// (`DynamoDBWindowController.sharedCommands`): it sends them to the selected tab's model, which says whether it can run
/// them (`canPerformSharedCommand`), runs them (`performSharedCommand`) and titles their menu items
/// (`updateSharedItem`). A tab that answers none of them leaves those three as they are.
protocol DynamoDBTabModel: AnyObject {
    /// The connection it works on. Its session (`connection.session`) changes when the connection is lost or its
    /// credentials expire and it connects again, so read it each time rather than keeping it.
    var connection: DynamoDBOpenConnection { get }
    /// The window, for sheets and alerts. Set by the workspace as the tab opens.
    var hostWindow: NSWindow? { get set }
    /// The tab's name: "orders", "PartiQL", "Backups".
    var tabTitle: String { get }
    /// An SF Symbol's name for the tab.
    var tabSymbol: String { get }
    /// The table it works on, when it works on one: the tab strip and the window's subtitle name it.
    var tableName: String? { get }
    /// Refresh (⌘R) while the tab is in front: reads what it shows again.
    func refresh()
    /// What the tab would lose if it closed now, in a few words ("3 unsubmitted changes to orders"); nil when nothing.
    /// Closing the tab, disconnecting its connection and closing the window ask about it first.
    var pendingWork: String? { get }
    /// Lets go of the pending work: the person chose to close (or disconnect) anyway.
    func discardPendingWork()
    /// Asked before the tab closes (its close button, ⌘W): a tab with something to lose asks first, in `window`, and calls
    /// `close` once it may go. By default it asks about `pendingWork`, when there is some.
    func askBeforeClosing(over window: NSWindow?, then close: @escaping () -> Void)
    /// Stops what the tab is doing as it closes: its runs, its polling, its pager.
    func close()
    /// The tab's content.
    func makeView(app: AppModel) -> AnyView
    /// Whether one of the window's shared commands (`DynamoDBWindowController.sharedCommands`) can run in the tab now; nil
    /// when the tab doesn't answer it (it's disabled then).
    func canPerformSharedCommand(_ action: Selector) -> Bool?
    /// Runs a shared command the tab answers.
    func performSharedCommand(_ action: Selector, sender: Any?)
    /// Sets a shared command's menu item's title (and checkmark) as the tab has it ("Run Query", "Run Statement").
    func updateSharedItem(_ menuItem: NSMenuItem)
}

extension DynamoDBTabModel {
    var tableName: String? { nil }

    func refresh() {}

    var pendingWork: String? { nil }

    func discardPendingWork() {}

    func askBeforeClosing(over window: NSWindow?, then close: @escaping () -> Void) {
        guard let work = pendingWork else { return close() }
        let alert = NSAlert()
        alert.messageText = "Close “\(tabTitle)” anyway?"
        alert.informativeText = "It has \(work). They’re lost when the tab closes."
        alert.addButton(withTitle: "Close Tab").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.discardPendingWork()
            close()
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    func canPerformSharedCommand(_ action: Selector) -> Bool? { nil }

    func performSharedCommand(_ action: Selector, sender: Any?) {}

    func updateSharedItem(_ menuItem: NSMenuItem) {}
}

/// One tab in a DynamoDB window: a model of any kind (`DynamoDBTabModel`), shown by the view the model makes. The tab
/// strip shows its title, what it's in and its connection's color.
@Observable
final class DynamoDBTab: Identifiable, TabStripTab {
    let id = UUID()
    let model: any DynamoDBTabModel
    /// The saved query it was opened from, if any.
    var savedQueryID: UUID?

    /// What it shows, as `DynamoDBWorkspaceModel.open(identity:in:make:)` was told, so asking for the same thing again
    /// on the same connection brings it forward rather than opening another tab; nil for a tab that opens anew every time
    /// (a console).
    let identity: String?

    init(model: any DynamoDBTabModel, identity: String?) {
        self.model = model
        self.identity = identity
    }

    var connection: DynamoDBOpenConnection { model.connection }

    var title: String { model.tabTitle }

    /// What it's in: the connection, and where it reaches ("Pug Shop · us-west-2").
    var subtitle: String {
        connection.name + " · " + connection.place
    }

    /// Where it is, for the window's subtitle: "orders · Items", or the tab's title alone when it works on no table or
    /// is named for it.
    var location: String {
        guard let table = model.tableName, table != title else { return title }
        return table + " · " + title
    }

    var symbol: String { model.tabSymbol }

    /// Stops what the tab is doing, as it closes.
    func close() {
        model.close()
    }
}

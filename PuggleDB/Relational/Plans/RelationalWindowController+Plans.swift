import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for query plans (Plans area): Include Actual Plan, Include Live Query Statistics, Compare
/// Plans…, Open Plan File… and Save Plan As…. Show Estimated Plan (⇧⌘E) and Show Actual Plan (⌥⇧⌘E) are shared
/// commands: with a console in front they go to the Console area, which shows the plans the Plans area makes; with a
/// plan tab in front they come here through `performPlansCommand`. Until the Plans area builds them, they're
/// disabled.
extension RelationalWindowController {
    /// Whether a plans command can run now; nil for a command that isn't the area's. The shared commands are asked only
    /// while a plan tab is the selected tab.
    func canPerformPlansCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(explainQuery(_:)), #selector(explainAnalyze(_:)):
            return false
        case #selector(toggleActualPlan(_:)), #selector(toggleLiveQueryStatistics(_:)), #selector(comparePlans(_:)), #selector(openPlanFile(_:)),
             #selector(savePlanFile(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets a plans command's item's title and checkmark just before it shows (Include Actual Plan's checkmark). The
    /// title starts as the menu bar's (`MenuBuilder.followedTitle`).
    func updatePlansItem(_ menuItem: NSMenuItem) {}

    /// A shared command (`RelationalWindowController.sharedCommands`) for the selected plan tab.
    func performPlansCommand(_ action: Selector, sender: Any?) {}

    /// Query ▸ Include Actual Plan: every run of the console in front shows its actual plan too.
    @objc func toggleActualPlan(_ sender: Any?) {}

    /// Query ▸ Include Live Query Statistics: a run's plan shows each operator's progress while it runs.
    @objc func toggleLiveQueryStatistics(_ sender: Any?) {}

    /// Query ▸ Compare Plans…: two plans side by side, their matching parts lined up.
    @objc func comparePlans(_ sender: Any?) {}

    /// File ▸ Open Plan File…: a saved plan (.sqlplan) in a tab of its own (`RelationalWorkspaceModel.openPlan`).
    @objc func openPlanFile(_ sender: Any?) {}

    /// File ▸ Save Plan As…: the plan in front as a .sqlplan file.
    @objc func savePlanFile(_ sender: Any?) {}

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the plans area offers (a plan operator's properties, say).
    var plansPanels: [RelationalPanel] { [] }

    /// Menu items the plans area adds beyond the menu bar's own (they go at the end of their menus).
    static var plansMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the plans area adds.
    var plansToolbarButtons: [RelationalToolbarButton] { [] }
}

/// A plan in a tab of its own: one opened from a file, or a comparison of two (Plans area). The window opens it
/// (`RelationalWorkspaceModel.openPlan`). Until the Plans area builds it, it shows how many statements the plan has.
@Observable
final class RelationalPlanTabModel: RelationalTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    let plan: RelationalPlan
    /// The tab's name: the file's, or what's compared.
    let title: String

    init(connection: RelationalOpenConnection, plan: RelationalPlan, title: String) {
        self.connection = connection
        self.plan = plan
        self.title = title
    }

    var tabArea: RelationalTabArea { .plans }

    var tabTitle: String { title }

    var tabSymbol: String { "point.topleft.down.to.point.bottomright.curvepath" }

    func close() {}

    func makeView(app: AppModel) -> AnyView {
        let count = plan.statements.count
        return AnyView(EmptyStateView(symbol: tabSymbol, title: title, message: count == 1 ? "1 statement" : "\(count) statements"))
    }
}

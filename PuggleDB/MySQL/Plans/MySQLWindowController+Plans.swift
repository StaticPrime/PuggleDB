import AppKit
import PuggleDBKit

/// What MySQL adds to the shared plans (Plans area): a console's Explain (⇧⌘E) and Explain Analyze (⌥⇧⌘E) show plans
/// the dialect makes (`EXPLAIN FORMAT=JSON`, `EXPLAIN ANALYZE`) in the shared plan views, and plan tabs are the shared
/// `RelationalPlanTabModel`. The commands MySQL alone needs go here, checked by `canPerformMySQLPlansCommand`; the
/// shared ones MySQL has no use for are listed in `mySQLPlansUnusedCommands`.
extension MySQLWindowController {
    /// Whether one of MySQL's own plan commands can run now; nil for a command that isn't the area's.
    func canPerformMySQLPlansCommand(_ action: Selector) -> Bool? { nil }

    /// Sets one of the area's items' titles just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLPlansItem(_ menuItem: NSMenuItem) {}

    /// The shared plan commands a MySQL window has no use for, hidden from its menu bar: SQL Server's plans for each run
    /// (Include Actual Plan) and its live query statistics. The Plans area changes this list as it brings MySQL's own.
    static var mySQLPlansUnusedCommands: Set<Selector> {
        [#selector(toggleActualPlan(_:)), #selector(toggleLiveQueryStatistics(_:))]
    }

    /// The inspector panes and drawer panels the area adds to a MySQL window.
    var mySQLPlansPanels: [RelationalPanel] { [] }

    /// Menu items the area adds beyond the menu bar's own (at the end of their menus).
    static var mySQLPlansMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the area adds.
    var mySQLPlansToolbarButtons: [RelationalToolbarButton] { [] }
}

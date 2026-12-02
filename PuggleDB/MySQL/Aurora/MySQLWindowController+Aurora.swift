import AppKit
import PuggleDBKit

/// The MySQL window's commands for Amazon Aurora's own parts (Aurora area), offered only when the selected connection's
/// server is Aurora (`RelationalOpenConnection.isAurora`):
/// - Connection ▸ Aurora Cluster: the cluster view (`MySQLToolKind.auroraCluster`), with its writer and readers, their
///   lag and CPU, its endpoints, serverless capacity and instances, from the server's topology and from AWS (the RDS
///   API, with the connection's AWS keys, only when the person asks);
/// - Connection ▸ Fail Over…: a failover to a reader, confirmed by typing on any connection;
/// - Connection ▸ Reboot Instance…: an instance's reboot, confirmed by typing.
///
/// The toolbar's Aurora badge (see `+Toolbar`) opens the cluster view. Until the area builds them, they're disabled.
extension MySQLWindowController {
    /// Whether an Aurora command can run now; nil for a command that isn't the area's.
    func canPerformMySQLAuroraCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showAuroraCluster(_:)), #selector(failOverAuroraCluster(_:)), #selector(rebootAuroraInstance(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets an Aurora command's item's title just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLAuroraItem(_ menuItem: NSMenuItem) {}

    /// Connection ▸ Aurora Cluster, and the toolbar's Aurora badge: the cluster view of the selected connection's
    /// cluster.
    @objc func showAuroraCluster(_ sender: Any?) {}

    /// Connection ▸ Fail Over…: the cluster's writer handed to a reader (Aurora picks one by promotion tier unless one is
    /// chosen), confirmed by typing; the window's connections to the writer follow it once it's done.
    @objc func failOverAuroraCluster(_ sender: Any?) {}

    /// Connection ▸ Reboot Instance…: one of the cluster's instances rebooted, confirmed by typing.
    @objc func rebootAuroraInstance(_ sender: Any?) {}

    // MARK: Closing

    /// The Aurora tools' questions before the window closes (a failover being followed): true to go on closing. Nothing
    /// to ask yet.
    func mySQLAuroraAllowsClose(_ sender: NSWindow) -> Bool { true }

    /// The Aurora tools' questions before a connection disconnects; `disconnect` goes ahead once answered.
    func mySQLAuroraAllowsDisconnecting(_ connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        disconnect()
    }

    /// The Aurora tools' question before PuggleDB quits (see `MySQLWindowController.confirmQuitting`): nil when there's
    /// nothing to ask, `.terminateCancel` to stay open.
    static func confirmMySQLAuroraQuitting(_ app: AppModel) -> NSApplication.TerminateReply? { nil }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the Aurora area offers.
    var mySQLAuroraPanels: [RelationalPanel] { [] }

    /// Menu items the Aurora area adds beyond the menu bar's own (at the end of their menus).
    static var mySQLAuroraMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the Aurora area adds (the badge is the window's own).
    var mySQLAuroraToolbarButtons: [RelationalToolbarButton] { [] }
}

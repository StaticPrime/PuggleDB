import AppKit
import PuggleDBKit

/// The Cluster area of a Redshift window: the provisioned cluster's or the Serverless workgroup's tab
/// (`RedshiftClusterModel`), with Pause, Resume, Resize, Cancel Resize and Reboot, the workgroup's capacity, and
/// snapshots, asked of AWS with the connection's AWS settings (`redshiftAWSControl(for:)`).
///
/// Its commands are in Connection ▸ Cluster and Connection ▸ Workgroup (a window may hold connections of both kinds;
/// the other kind's are off), on the explorer's Cluster or Workgroup row (double-click opens the tab), and in the tab's
/// own header. A command for a change opens the tab, which reads the status first when it hasn't, says why AWS
/// wouldn't take the change now, or shows what it does before anything is sent. A read-only connection offers no
/// changes.
extension RedshiftWindowController {
    /// What the area adds to the menu bar.
    static var redshiftClusterMenuItems: [MenuBuilder.Extra] {
        typealias A = RedshiftWindowController
        let cluster = NSMenu(title: "Cluster")
        [MenuBuilder.item("Show Cluster", #selector(A.showRedshiftCluster(_:)), symbol: "server.rack"),
         .separator(),
         MenuBuilder.item("Pause Cluster…", #selector(A.pauseRedshiftCluster(_:)), symbol: "pause.circle"),
         MenuBuilder.item("Resume Cluster…", #selector(A.resumeRedshiftCluster(_:)), symbol: "play.circle"),
         MenuBuilder.item("Resize Cluster…", #selector(A.resizeRedshiftCluster(_:)), symbol: "arrow.up.left.and.arrow.down.right"),
         MenuBuilder.item("Cancel Resize…", #selector(A.cancelRedshiftClusterResize(_:)), symbol: "xmark.circle"),
         MenuBuilder.item("Reboot Cluster…", #selector(A.rebootRedshiftCluster(_:)), symbol: "arrow.counterclockwise.circle"),
         .separator(),
         MenuBuilder.item("Show Snapshots", #selector(A.showRedshiftClusterSnapshots(_:)), symbol: "camera"),
         MenuBuilder.item("Create Snapshot…", #selector(A.createRedshiftClusterSnapshot(_:)), symbol: "plus")].forEach(cluster.addItem)
        let clusterItem = MenuBuilder.item("Cluster", nil, symbol: "server.rack")
        clusterItem.submenu = cluster
        let workgroup = NSMenu(title: "Workgroup")
        [MenuBuilder.item("Show Workgroup", #selector(A.showRedshiftWorkgroup(_:)), symbol: "cloud"),
         .separator(),
         MenuBuilder.item("Change Capacity…", #selector(A.changeRedshiftWorkgroupCapacity(_:)), symbol: "slider.horizontal.3"),
         .separator(),
         MenuBuilder.item("Show Snapshots", #selector(A.showRedshiftWorkgroupSnapshots(_:)), symbol: "camera"),
         MenuBuilder.item("Create Snapshot…", #selector(A.createRedshiftWorkgroupSnapshot(_:)), symbol: "plus")].forEach(workgroup.addItem)
        let workgroupItem = MenuBuilder.item("Workgroup", nil, symbol: "cloud")
        workgroupItem.submenu = workgroup
        return [
            MenuBuilder.Extra(menu: .connection, item: .separator()),
            MenuBuilder.Extra(menu: .connection, item: clusterItem),
            MenuBuilder.Extra(menu: .connection, item: workgroupItem),
        ]
    }

    /// The cluster's commands and the actions they start.
    private static let clusterActions: [Selector: RedshiftClusterAction] = [
        #selector(RedshiftWindowController.pauseRedshiftCluster(_:)): .pause,
        #selector(RedshiftWindowController.resumeRedshiftCluster(_:)): .resume,
        #selector(RedshiftWindowController.resizeRedshiftCluster(_:)): .resize,
        #selector(RedshiftWindowController.cancelRedshiftClusterResize(_:)): .cancelResize,
        #selector(RedshiftWindowController.rebootRedshiftCluster(_:)): .reboot,
        #selector(RedshiftWindowController.createRedshiftClusterSnapshot(_:)): .createSnapshot,
    ]

    /// The workgroup's commands and the actions they start.
    private static let workgroupActions: [Selector: RedshiftWorkgroupAction] = [
        #selector(RedshiftWindowController.changeRedshiftWorkgroupCapacity(_:)): .changeCapacity,
        #selector(RedshiftWindowController.createRedshiftWorkgroupSnapshot(_:)): .createSnapshot,
    ]

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's. A change is on until the
    /// tab knows AWS wouldn't take it: before the status is read, AWS decides.
    func canPerformRedshiftClusterCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showRedshiftCluster(_:)), #selector(showRedshiftClusterSnapshots(_:)):
            return redshiftClusterConnection(serverless: false) != nil
        case #selector(showRedshiftWorkgroup(_:)), #selector(showRedshiftWorkgroupSnapshots(_:)):
            return redshiftClusterConnection(serverless: true) != nil
        default:
            break
        }
        if let clusterAction = Self.clusterActions[action] {
            guard let connection = redshiftClusterConnection(serverless: false), !connection.isReadOnly else { return false }
            return redshiftClusterModel(on: connection)?.refusal(of: clusterAction) == nil
        }
        if let workgroupAction = Self.workgroupActions[action] {
            guard let connection = redshiftClusterConnection(serverless: true), !connection.isReadOnly else { return false }
            return redshiftClusterModel(on: connection)?.refusal(of: workgroupAction) == nil
        }
        return nil
    }

    /// Opens the explorer's Cluster or Workgroup row in its tab (the explorer's double-click or Return); true when it did.
    func openRedshiftClusterNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool {
        guard node.kind == RedshiftExplorerKind.cluster.rawValue || node.kind == RedshiftExplorerKind.workgroup.rawValue,
              connection.redshiftProfile != nil else { return false }
        openRedshiftCluster(on: connection)
        return true
    }

    /// The Cluster or Workgroup row's context menu: its tab, its changes (none on a read-only connection) and its
    /// snapshots.
    func addRedshiftClusterItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        let readOnly = connection.isReadOnly
        switch node.kind {
        case RedshiftExplorerKind.cluster.rawValue:
            menu.command("Show Cluster", #selector(showRedshiftCluster(_:)), symbol: "server.rack", in: .open)
            if !readOnly {
                let status = redshiftClusterModel(on: connection)?.cluster
                if status?.isPaused == true {
                    menu.command("Resume Cluster…", #selector(resumeRedshiftCluster(_:)), symbol: "play.circle", in: .manage)
                } else {
                    menu.command("Pause Cluster…", #selector(pauseRedshiftCluster(_:)), symbol: "pause.circle", in: .manage)
                }
                menu.command("Resize Cluster…", #selector(resizeRedshiftCluster(_:)), symbol: "arrow.up.left.and.arrow.down.right", in: .manage)
                if status?.isResizing == true {
                    menu.command("Cancel Resize…", #selector(cancelRedshiftClusterResize(_:)), symbol: "xmark.circle", in: .manage)
                }
                menu.command("Reboot Cluster…", #selector(rebootRedshiftCluster(_:)), symbol: "arrow.counterclockwise.circle", in: .manage)
                menu.command("Create Snapshot…", #selector(createRedshiftClusterSnapshot(_:)), symbol: "plus", in: .manage)
            }
            menu.command("Show Snapshots", #selector(showRedshiftClusterSnapshots(_:)), symbol: "camera", in: .inspect)
        case RedshiftExplorerKind.workgroup.rawValue:
            menu.command("Show Workgroup", #selector(showRedshiftWorkgroup(_:)), symbol: "cloud", in: .open)
            if !readOnly {
                menu.command("Change Capacity…", #selector(changeRedshiftWorkgroupCapacity(_:)), symbol: "slider.horizontal.3", in: .manage)
                menu.command("Create Snapshot…", #selector(createRedshiftWorkgroupSnapshot(_:)), symbol: "plus", in: .manage)
            }
            menu.command("Show Snapshots", #selector(showRedshiftWorkgroupSnapshots(_:)), symbol: "camera", in: .inspect)
        default:
            break
        }
    }

    // MARK: Which connection

    /// The Redshift connection the area's commands act on, when it's of the kind asked for (a Serverless workgroup's, or
    /// a provisioned cluster's): the explorer's selection's, else the selected tab's, else the window's only one. It
    /// needn't be connected: AWS answers about a paused cluster, whose sessions are gone.
    func redshiftClusterConnection(serverless: Bool) -> RelationalOpenConnection? {
        guard let connection = selectedConnection, let profile = connection.redshiftProfile else { return nil }
        return (profile.deployment == .serverless) == serverless ? connection : nil
    }

    /// The connection's Cluster or Workgroup tab, when it's open.
    func redshiftClusterModel(on connection: RelationalOpenConnection) -> RedshiftClusterModel? {
        workspace.tab(RedshiftClusterModel.identity, in: connection)?.model as? RedshiftClusterModel
    }

    /// Opens (or brings forward) the connection's Cluster or Workgroup tab.
    @discardableResult
    func openRedshiftCluster(on connection: RelationalOpenConnection) -> RedshiftClusterModel {
        workspace.openTool(RedshiftClusterModel.identity, in: connection) { RedshiftClusterModel(connection: connection, window: self) }
    }

    // MARK: Commands

    @objc func showRedshiftCluster(_ sender: Any?) {
        guard let connection = redshiftClusterConnection(serverless: false) else { return }
        openRedshiftCluster(on: connection)
    }

    @objc func showRedshiftWorkgroup(_ sender: Any?) {
        guard let connection = redshiftClusterConnection(serverless: true) else { return }
        openRedshiftCluster(on: connection)
    }

    @objc func showRedshiftClusterSnapshots(_ sender: Any?) {
        guard let connection = redshiftClusterConnection(serverless: false) else { return }
        openRedshiftCluster(on: connection).showSnapshots()
    }

    @objc func showRedshiftWorkgroupSnapshots(_ sender: Any?) {
        guard let connection = redshiftClusterConnection(serverless: true) else { return }
        openRedshiftCluster(on: connection).showSnapshots()
    }

    @objc func pauseRedshiftCluster(_ sender: Any?) { performRedshiftCluster(#selector(pauseRedshiftCluster(_:))) }
    @objc func resumeRedshiftCluster(_ sender: Any?) { performRedshiftCluster(#selector(resumeRedshiftCluster(_:))) }
    @objc func resizeRedshiftCluster(_ sender: Any?) { performRedshiftCluster(#selector(resizeRedshiftCluster(_:))) }
    @objc func cancelRedshiftClusterResize(_ sender: Any?) { performRedshiftCluster(#selector(cancelRedshiftClusterResize(_:))) }
    @objc func rebootRedshiftCluster(_ sender: Any?) { performRedshiftCluster(#selector(rebootRedshiftCluster(_:))) }
    @objc func createRedshiftClusterSnapshot(_ sender: Any?) { performRedshiftCluster(#selector(createRedshiftClusterSnapshot(_:))) }
    @objc func changeRedshiftWorkgroupCapacity(_ sender: Any?) { performRedshiftWorkgroup(#selector(changeRedshiftWorkgroupCapacity(_:))) }
    @objc func createRedshiftWorkgroupSnapshot(_ sender: Any?) { performRedshiftWorkgroup(#selector(createRedshiftWorkgroupSnapshot(_:))) }

    /// Opens the cluster's tab and starts the command's change there.
    private func performRedshiftCluster(_ command: Selector) {
        guard let action = Self.clusterActions[command], let connection = redshiftClusterConnection(serverless: false), !connection.isReadOnly else { return }
        let model = openRedshiftCluster(on: connection)
        Task { await model.perform(action) }
    }

    /// Opens the workgroup's tab and starts the command's change there.
    private func performRedshiftWorkgroup(_ command: Selector) {
        guard let action = Self.workgroupActions[command], let connection = redshiftClusterConnection(serverless: true), !connection.isReadOnly else {
            return
        }
        let model = openRedshiftCluster(on: connection)
        Task { await model.perform(action) }
    }
}

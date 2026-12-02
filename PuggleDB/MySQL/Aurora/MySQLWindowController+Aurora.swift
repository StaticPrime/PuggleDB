import AppKit
import PuggleDBKit

/// The MySQL window's commands for Amazon Aurora's own parts (Aurora area), offered only when the selected connection's
/// server is Aurora (`RelationalOpenConnection.isAurora`):
/// - Connection ▸ Aurora Cluster (and a click on the toolbar's Aurora badge): the cluster view (`AuroraClusterModel`),
///   with what the server says (its instance, the topology with lag and CPU) and what Amazon RDS says (status,
///   capacity, endpoints, instances);
/// - Connection ▸ Fail Over…: a failover to a chosen reader (or the one Aurora picks), confirmed by typing the cluster's
///   identifier; the window reconnects to the new writer by itself (`AuroraFailoverFollower`);
/// - Connection ▸ Reboot Instance…: an instance's reboot, failing over first for the writer when asked, confirmed by
///   typing the instance's identifier;
/// - Connection ▸ Set Up IAM Sign-In…: the SQL for a database user that signs in with IAM, the IAM policy to copy, and
///   whether the cluster has IAM sign-in on (`AuroraIAMSetupModel`).
extension MySQLWindowController {
    /// Whether an Aurora command can run now; nil for a command that isn't the area's.
    func canPerformMySQLAuroraCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showAuroraCluster(_:)), #selector(setUpAuroraIAMSignIn(_:)):
            return auroraConnection != nil
        case #selector(failOverAuroraCluster(_:)), #selector(rebootAuroraInstance(_:)):
            guard let connection = auroraConnection, !connection.isReadOnly else { return false }
            return auroraClusterModel(of: connection)?.action == nil
        default:
            return nil
        }
    }

    /// Sets an Aurora command's item's title just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`); the tooltip says why a failover or reboot can't start now.
    func updateMySQLAuroraItem(_ menuItem: NSMenuItem) {
        guard let action = menuItem.action else { return }
        switch action {
        case #selector(failOverAuroraCluster(_:)), #selector(rebootAuroraInstance(_:)):
            menuItem.toolTip = auroraConnection.flatMap { connection in
                connection.isReadOnly ? "“\(connection.name)” is read-only, so PuggleDB doesn’t fail over or reboot the cluster through it."
                    : auroraClusterModel(of: connection)?.actionUnavailableReason
            }
        default:
            break
        }
    }

    /// The connected Aurora connection the commands act on: the explorer's selection's, else the selected tab's, else
    /// the window's only one.
    var auroraConnection: RelationalOpenConnection? {
        guard let connection = selectedConnection, connection.mySQLSession != nil, connection.isAurora else { return nil }
        return connection
    }

    /// The cluster view open on a connection, if any.
    func auroraClusterModel(of connection: RelationalOpenConnection) -> AuroraClusterModel? {
        mySQL.toolTab(.auroraCluster, in: connection)?.model as? AuroraClusterModel
    }

    // MARK: The cluster view

    /// Connection ▸ Aurora Cluster, and the toolbar's Aurora badge: the cluster view of the selected connection's
    /// cluster.
    @objc func showAuroraCluster(_ sender: Any?) { openAuroraCluster() }

    @discardableResult
    func openAuroraCluster() -> AuroraClusterModel? {
        guard let connection = auroraConnection else { return nil }
        return mySQL.openTool(.auroraCluster, in: connection) { AuroraClusterModel(connection: connection, window: self) }
    }

    // MARK: Failover and reboot

    /// Connection ▸ Fail Over…: the cluster's writer handed to a reader (Aurora picks one by promotion tier unless one is
    /// chosen), confirmed by typing; the window's connections to the writer follow it once it's done.
    @objc func failOverAuroraCluster(_ sender: Any?) {
        guard let model = openAuroraCluster() else { return }
        Task { await presentAuroraAction(.failover, model: model) }
    }

    /// Connection ▸ Reboot Instance…: one of the cluster's instances rebooted (the writer failing over first when
    /// asked), confirmed by typing.
    @objc func rebootAuroraInstance(_ sender: Any?) {
        guard let model = openAuroraCluster() else { return }
        Task { await presentAuroraAction(.reboot, model: model) }
    }

    /// Shows the Fail Over… or Reboot Instance… sheet, once Amazon RDS has described the cluster (its readers and their
    /// promotion tiers); or says why it can't start.
    func presentAuroraAction(_ kind: AuroraActionRequest.Kind, model: AuroraClusterModel) async {
        if model.cluster == nil, model.missingKeys == nil { await model.readAWSAndWait() }
        let what = kind == .failover ? "fail over" : "reboot an instance"
        if let reason = model.actionUnavailableReason {
            if model.missingKeys != nil {
                askToAddAWSKeys(model: model, for: what)
            } else {
                alert("PuggleDB can’t \(what) now.", reason, style: .informational)
            }
            return
        }
        guard let clusterID = model.clusterID else { return }
        let choices = kind == .failover ? model.failoverTargets : model.rebootTargets
        guard !choices.isEmpty else {
            alert("PuggleDB can’t \(what) now.", kind == .failover
                  ? "“\(clusterID)” has no reader to fail over to. Add a reader to the cluster in Amazon RDS first."
                  : "Amazon RDS lists no instances in “\(clusterID)”.", style: .informational)
            return
        }
        let region = model.connection.awsSettings?.region ?? MySQLAWSSettings.defaultRegion
        let request = AuroraActionRequest(kind: kind, clusterID: clusterID, region: region, choices: choices)
        request.proceed = { [weak self, weak model] request in
            guard let self, let model else { return }
            // The sheet has just closed: the question goes over the window once it's gone.
            DispatchQueue.main.async { self.confirmAuroraAction(request, model: model) }
        }
        AuroraActionRequest.shown = request
        RelationalSheet.present(request.title, over: presentingWindow) { closer in
            request.close = { [weak request] in
                closer.close()
                if AuroraActionRequest.shown === request { AuroraActionRequest.shown = nil }
            }
            return AuroraActionSheet(request: request)
        }
    }

    /// Asks to type the cluster's (or instance's) identifier, then starts the failover or the reboot.
    private func confirmAuroraAction(_ request: AuroraActionRequest, model: AuroraClusterModel) {
        let name = request.nameToType
        switch request.kind {
        case .failover:
            let target = request.target
            confirmByTyping(title: "Fail over “\(request.clusterID)”?",
                            message: (target.map { "\($0) becomes the writer." } ?? "The reader Aurora picks becomes the writer.")
                                + " Connections to the writer drop for up to a minute, and their open transactions are rolled back."
                                + " To go ahead, type the cluster’s identifier, “\(name)”.",
                            name: name, action: "Fail Over") {
                Task { await model.startFailover(to: target) }
            }
        case .reboot:
            let withFailover = request.forcesFailover
            confirmByTyping(title: "Reboot “\(name)”?",
                            message: request.consequences + " To go ahead, type the instance’s identifier, “\(name)”.",
                            name: name, action: "Reboot") {
                Task { await model.startReboot(of: name, withFailover: withFailover) }
            }
        }
    }

    /// Without AWS keys: says that the action goes through Amazon RDS, and offers to add them in Edit Connection.
    private func askToAddAWSKeys(model: AuroraClusterModel, for what: String) {
        let alert = NSAlert()
        alert.messageText = "To \(what), PuggleDB needs the connection’s AWS keys."
        alert.informativeText = "Failovers and reboots go through Amazon RDS, which needs AWS keys allowed to make them. "
            + (model.missingKeys ?? "")
        alert.addButton(withTitle: "Add AWS Keys…")
        alert.addButton(withTitle: "Cancel")
        guard let window = presentingWindow else { return }
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { model.editAWSKeys(problem: nil) }
        }
    }

    // MARK: IAM sign-in

    /// Connection ▸ Set Up IAM Sign-In…: the SQL for a database user that signs in with IAM (to copy, or apply here),
    /// the IAM policy that lets AWS keys sign in as it, and whether the cluster has IAM sign-in on.
    @objc func setUpAuroraIAMSignIn(_ sender: Any?) {
        guard let connection = auroraConnection else { return }
        presentAuroraIAMSetup(AuroraIAMSetupModel(connection: connection))
    }

    func presentAuroraIAMSetup(_ model: AuroraIAMSetupModel) {
        AuroraIAMSetupModel.shown = model
        RelationalSheet.present("Set Up IAM Sign-In", over: presentingWindow) { closer in
            model.close = { [weak model] in
                closer.close()
                if AuroraIAMSetupModel.shown === model { AuroraIAMSetupModel.shown = nil }
            }
            return AuroraIAMSetupSheet(model: model)
        }
    }

    // MARK: Closing

    /// The Aurora tools' questions before the window closes: none (a failover or reboot under way carries on in Amazon
    /// RDS without the window).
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

    /// Menu items the Aurora area adds beyond the menu bar's own (at the end of their menus): Connection ▸ Set Up IAM
    /// Sign-In….
    static var mySQLAuroraMenuItems: [MenuBuilder.Extra] {
        [MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Set Up IAM Sign-In…", #selector(setUpAuroraIAMSignIn(_:))))]
    }

    /// Toolbar buttons the Aurora area adds (the badge is the window's own).
    var mySQLAuroraToolbarButtons: [RelationalToolbarButton] { [] }
}
